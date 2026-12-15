use super::{Api, App, INVALID, MISSING, auth::User, sources::valid_path, tmdb};
use axum::{
    Json,
    extract::{Path, State},
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use sqlx::SqliteConnection;
use std::collections::HashSet;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Batch {
    files: Vec<Entry>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    relative_path: String,
    size_bytes: Option<i64>,
    modified_at: Option<i64>,
    nfo_xml: Option<String>,
    poster_path: Option<String>,
}
#[derive(Default, Serialize)]
pub struct Report {
    added: u32,
    updated: u32,
    unchanged: u32,
    skipped: u32,
    warnings: u32,
}

fn extension(path: &str) -> String {
    path.rsplit_once('.')
        .map(|(_, ext)| ext.to_ascii_lowercase())
        .unwrap_or_default()
}
fn uuid() -> String {
    Uuid::new_v4().to_string()
}

pub async fn scan(
    State(app): State<App>,
    User(uid): User,
    Path(source): Path<String>,
    Json(batch): Json<Batch>,
) -> Api<Json<Report>> {
    if batch.files.len() > 200 {
        return Err(INVALID);
    }
    let mut tx = app.db.begin_with("BEGIN IMMEDIATE").await?;
    sqlx::query!(
        "SELECT id FROM media_sources WHERE id=? AND user_id=?",
        source,
        uid
    )
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(MISSING)?;
    let mut paths = HashSet::new();
    let mut report = Report::default();
    for mut entry in batch.files {
        let path = &entry.relative_path;
        if !valid_path(path)
            || entry.size_bytes.is_some_and(|v| v < 0)
            || !media_core::is_video(path)
            || !paths.insert(path.clone())
        {
            report.skipped += 1;
            continue;
        }
        if entry.poster_path.as_deref().is_some_and(|p| {
            !valid_path(p)
                || !matches!(
                    extension(p).as_str(),
                    "png" | "jpg" | "jpeg" | "webp" | "heic"
                )
        }) {
            entry.poster_path = None;
            report.warnings += 1;
        }
        ingest(&mut tx, &uid, &source, entry, &mut report).await?;
    }
    let changed = report.added + report.updated > 0;
    if changed {
        super::sync::record(&mut tx, &uid, super::sync::Change::Library(&source)).await?;
    }
    tx.commit().await?;
    if changed {
        let _ = app.wake.send(uid);
    }
    Ok(Json(report))
}

async fn ingest(
    conn: &mut SqliteConnection,
    uid: &str,
    source: &str,
    entry: Entry,
    report: &mut Report,
) -> Api<()> {
    let path = &entry.relative_path;
    let old = sqlx::query!(
        "SELECT scan_hash,lookup_key,scanned_at,metadata_source
        FROM media_files WHERE source_id=? AND relative_path=?",
        source,
        path
    )
    .fetch_optional(&mut *conn)
    .await?;
    let scanned = old.as_ref().is_some_and(|f| f.scanned_at.is_some());
    let old_key = old.as_ref().and_then(|f| f.lookup_key.as_deref());
    let mut cache = if let Some(k) = old_key {
        tmdb::cache(conn, uid, k).await?
    } else {
        None
    };
    let raw = serde_json::to_vec(&entry).map_err(|_| INVALID)?;
    let fingerprint = |payload: Option<&str>| {
        Sha256::new()
            .chain_update(&raw)
            .chain_update(payload.unwrap_or_default().as_bytes())
            .finalize()
            .to_vec()
    };
    if let Some(previous) = old.as_ref().and_then(|f| f.scan_hash.as_ref())
        && *previous == fingerprint(cache.as_deref())
    {
        report.unchanged += 1;
        return Ok(());
    }

    let parsed = media_core::parse_media_filename(path);
    let nfo = entry
        .nfo_xml
        .as_deref()
        .and_then(|s| match media_core::parse_nfo_xml(s) {
            Ok(n) => Some(n),
            Err(_) => {
                report.warnings += 1;
                None
            }
        });
    // A partial/offline scan cannot erase a previously successful local scrape.
    if nfo.is_none() && old.as_ref().and_then(|f| f.metadata_source.as_deref()) == Some("nfo") {
        if let Some(poster) = entry.poster_path {
            let changed = sqlx::query!(
                "UPDATE media_files SET poster_path=?,scan_hash=NULL
                WHERE source_id=? AND relative_path=? AND poster_path IS NOT ?",
                poster,
                source,
                path,
                poster
            )
            .execute(&mut *conn)
            .await?
            .rows_affected();
            if changed > 0 {
                report.updated += 1;
                return Ok(());
            }
        }
        report.unchanged += 1;
        return Ok(());
    }
    let season = nfo.as_ref().and_then(|n| n.season).or(parsed.season);
    let episode = nfo.as_ref().and_then(|n| n.episode).or(parsed.episode);
    let numbers = season.zip(episode);
    let series = numbers.is_some();
    let kind = if series { "tv_show" } else { "movie" };
    let show_nfo = nfo.as_ref().filter(|n| !n.is_episode);
    let title = if series {
        nfo.as_ref()
            .and_then(|n| n.show_title.clone())
            .or_else(|| show_nfo.map(|n| n.title.clone()))
    } else {
        nfo.as_ref().map(|n| n.title.clone())
    }
    .unwrap_or(parsed.title);
    let key = title.to_lowercase();
    if Some(key.as_str()) != old_key {
        cache = tmdb::cache(conn, uid, &key).await?
    }
    let hash = fingerprint(cache.as_deref());
    let year = show_nfo.and_then(|n| n.year).or(parsed.year).map(i64::from);
    let tmdb_id = show_nfo
        .and_then(|n| n.tmdb_id)
        .and_then(|v| i64::try_from(v).ok())
        .filter(|v| *v > 0);
    let matched = cache
        .as_deref()
        .and_then(|payload| tmdb::select(payload, &key, kind, year, tmdb_id));
    let metadata_source = if nfo.is_some() {
        "nfo"
    } else if matched.is_some() {
        "tmdb_cache"
    } else {
        "filename"
    };
    let hit = matched.as_ref();
    let original = show_nfo
        .and_then(|n| n.original_title.as_deref())
        .or_else(|| hit.and_then(|h| h.original_title.as_deref()));
    let overview = show_nfo
        .and_then(|n| n.overview.as_deref())
        .or_else(|| hit.and_then(|h| h.overview.as_deref()));
    let poster_url = hit.and_then(|h| h.poster_url.as_deref());
    let release = year.or_else(|| hit.and_then(|h| h.release_year));
    let external_id = tmdb_id.or_else(|| hit.map(|h| h.tmdb_id));

    // One identity per movie file. Show identity excludes episode titles and season directories.
    let identity = if series {
        format!("show:{key}:{}", year.unwrap_or_default())
    } else {
        format!("movie:{path}")
    };
    let candidate = uuid();
    let item = sqlx::query_scalar!(
        "INSERT INTO media_items(id,source_id,library_key,media_type,title,original_title,release_year,overview,tmdb_id,poster_url,added_at)
         VALUES(?,?,?,?,?,?,?,?,?,?,unixepoch())
         ON CONFLICT(source_id,library_key) DO UPDATE SET title=excluded.title,
           original_title=coalesce(excluded.original_title,media_items.original_title),
           release_year=coalesce(excluded.release_year,media_items.release_year),
           overview=coalesce(excluded.overview,media_items.overview),
           tmdb_id=coalesce(excluded.tmdb_id,media_items.tmdb_id),
           poster_url=coalesce(excluded.poster_url,media_items.poster_url),updated_at=unixepoch()
         RETURNING id",
        candidate,
        source,
        identity,
        kind,
        title,
        original,
        release,
        overview,
        external_id,
        poster_url
    )
    .fetch_one(&mut *conn)
    .await?;
    let episode_id = if let Some((sn, en)) = numbers {
        let eid = uuid();
        let ep = nfo.as_ref().filter(|n| n.is_episode);
        let name = ep.map(|n| n.title.as_str());
        let plot = ep.and_then(|n| n.overview.as_deref());
        let episode = sqlx::query_scalar!(
            "INSERT INTO tv_episodes(id,show_id,season_number,episode_number,title,overview)
             VALUES(?,?,?,?,?,?) ON CONFLICT(show_id,season_number,episode_number) DO UPDATE SET
             title=coalesce(excluded.title,tv_episodes.title),overview=coalesce(excluded.overview,tv_episodes.overview)
             RETURNING id",
            eid,
            item,
            sn,
            en,
            name,
            plot
        )
        .fetch_one(&mut *conn)
        .await?;
        Some(episode)
    } else {
        None
    };
    let movie_id = (!series).then_some(item);
    let file = uuid();
    sqlx::query!(
        "INSERT INTO media_files(id,source_id,relative_path,movie_id,episode_id,resolution,hdr_type,poster_path,metadata_source,scan_hash,lookup_key,scanned_at)
         VALUES(?,?,?,?,?,?,?,?,?,?,?,unixepoch()) ON CONFLICT(source_id,relative_path) DO UPDATE SET
         movie_id=excluded.movie_id,episode_id=excluded.episode_id,resolution=excluded.resolution,
         hdr_type=excluded.hdr_type,poster_path=coalesce(excluded.poster_path,media_files.poster_path),
         metadata_source=excluded.metadata_source,scan_hash=excluded.scan_hash,
         lookup_key=excluded.lookup_key,scanned_at=unixepoch()",
        file,
        source,
        path,
        movie_id,
        episode_id,
        parsed.resolution,
        parsed.hdr,
        entry.poster_path,
        metadata_source,
        hash,
        key
    )
    .execute(&mut *conn)
    .await?;
    if scanned {
        report.updated += 1
    } else {
        report.added += 1
    }
    Ok(())
}
