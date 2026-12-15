use super::{Api, App, INVALID, MISSING, auth::User, progress::Progress};
use axum::{
    Json,
    extract::{Path, Query, State},
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Serialize)]
struct Card {
    id: String,
    source_id: String,
    file_id: String,
    relative_path: String,
    media_type: String,
    title: String,
    original_title: Option<String>,
    overview: Option<String>,
    release_year: Option<i64>,
    tmdb_id: Option<i64>,
    poster_url: Option<String>,
    poster_path: Option<String>,
    resolution: Option<String>,
    hdr_type: Option<String>,
    video_codec: Option<String>,
    audio_codec: Option<String>,
    season_number: Option<i64>,
    episode_number: Option<i64>,
    episode_title: Option<String>,
    episode_overview: Option<String>,
    metadata_source: Option<String>,
    updated_at: i64,
    progress: Option<Progress>,
}

struct Ranked {
    card: Card,
    choice: i64,
    category: i64,
    recent: i64,
    resume: Option<i64>,
}

#[derive(Serialize)]
pub struct Home {
    continue_watching: Vec<Card>,
    recently_added: Vec<Card>,
    movies: Vec<Card>,
    tv_shows: Vec<Card>,
}
#[derive(Serialize)]
pub struct Detail {
    #[serde(flatten)]
    card: Card,
    files: Vec<Card>,
}

async fn query(
    app: &App,
    uid: &str,
    item: Option<&str>,
    first: i64,
    last: i64,
) -> Api<Vec<Ranked>> {
    let rows = sqlx::query_file!("src/library.sql", uid, item, first, last)
        .fetch_all(&app.db)
        .await?;
    Ok(rows
        .into_iter()
        .map(|r| {
            let progress = r.revision.map(|revision| Progress {
                item_id: r.file_id.clone(),
                revision,
                position_sec: r.position_sec.unwrap_or_default(),
                duration_sec: r.duration_sec.unwrap_or_default(),
                is_watched: r.is_watched.unwrap_or_default(),
                selected_audio_track: r.selected_audio_track,
                selected_sub_track: r.selected_sub_track,
                updated_at: r.progress_at.unwrap_or_default(),
            });
            Ranked {
                choice: r.choice,
                category: r.category_rank,
                resume: r.resume_rank,
                recent: r.recent_rank,
                card: Card {
                    id: r.id,
                    source_id: r.source_id,
                    file_id: r.file_id,
                    relative_path: r.relative_path,
                    media_type: r.media_type,
                    title: r.title,
                    original_title: r.original_title,
                    overview: r.overview,
                    release_year: r.release_year,
                    tmdb_id: r.tmdb_id,
                    poster_path: r.poster_path,
                    poster_url: r.poster_url,
                    resolution: r.resolution,
                    hdr_type: r.hdr_type,
                    video_codec: r.video_codec,
                    audio_codec: r.audio_codec,
                    season_number: r.season_number,
                    episode_number: r.episode_number,
                    episode_title: r.episode_title,
                    episode_overview: r.episode_overview,
                    metadata_source: r.metadata_source,
                    updated_at: r.updated_at,
                    progress,
                },
            }
        })
        .collect())
}

#[derive(Deserialize)]
pub struct Page {
    offset: Option<i64>,
    limit: Option<i64>,
}

pub async fn home(
    State(app): State<App>,
    User(uid): User,
    Query(page): Query<Page>,
) -> Api<Json<Home>> {
    let offset = page.offset.unwrap_or(0);
    let limit = page.limit.unwrap_or(60);
    if !(1..=200).contains(&limit) || offset < 0 || offset.checked_add(limit).is_none() {
        return Err(INVALID);
    }
    let range = offset + 1..=offset + limit;
    let rows = query(&app, &uid, None, *range.start(), *range.end()).await?;
    let section = |rank: fn(&Ranked) -> Option<i64>| {
        let mut entries: Vec<_> = rows
            .iter()
            .filter_map(|row| {
                let value = rank(row)?;
                range.contains(&value).then_some((value, &row.card))
            })
            .collect();
        entries.sort_by_key(|e| e.0);
        entries.into_iter().map(|(_, card)| card.clone()).collect()
    };
    Ok(Json(Home {
        continue_watching: section(|r| r.resume),
        recently_added: section(|r| Some(r.recent)),
        movies: section(|r| (r.card.media_type == "movie").then_some(r.category)),
        tv_shows: section(|r| (r.card.media_type == "tv_show").then_some(r.category)),
    }))
}

pub async fn detail(
    State(app): State<App>,
    User(uid): User,
    Path(id): Path<String>,
) -> Api<Json<Detail>> {
    let rows = query(&app, &uid, Some(&id), 1, 1).await?;
    let card = rows
        .iter()
        .find(|r| r.choice == 1)
        .ok_or(MISSING)?
        .card
        .clone();
    Ok(Json(Detail {
        card,
        files: rows.into_iter().map(|r| r.card).collect(),
    }))
}
