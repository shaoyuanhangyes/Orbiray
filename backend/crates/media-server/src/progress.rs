use super::{Api, App, INVALID, MISSING, auth::User};
use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
};
use serde::{Deserialize, Serialize};
use sqlx::SqliteConnection;
use uuid::Uuid;

#[derive(Deserialize)]
pub struct Change {
    position_sec: f64,
    duration_sec: f64,
    is_watched: bool,
    selected_audio_track: Option<i64>,
    selected_sub_track: Option<i64>,
    base_revision: i64,
    event_id: Uuid,
}

#[derive(Clone, Serialize)]
pub struct Progress {
    pub(super) item_id: String,
    pub(super) position_sec: f64,
    pub(super) duration_sec: f64,
    pub(super) is_watched: bool,
    pub(super) selected_audio_track: Option<i64>,
    pub(super) selected_sub_track: Option<i64>,
    pub(super) revision: i64,
    pub(super) updated_at: i64,
}

async fn read(conn: &mut SqliteConnection, uid: &str, id: &str) -> Api<Json<Progress>> {
    Ok(Json(
        sqlx::query_as!(
            Progress,
            "SELECT item_id,position_sec,duration_sec,is_watched,
                    selected_audio_track,selected_sub_track,revision,updated_at
             FROM playback_progress
             WHERE user_id=? AND item_id=?",
            uid,
            id
        )
        .fetch_one(conn)
        .await?,
    ))
}

pub async fn get(
    State(app): State<App>,
    User(uid): User,
    Path(id): Path<String>,
) -> Api<Json<Progress>> {
    let mut conn = app.db.acquire().await?;
    read(&mut conn, &uid, &id).await
}

pub async fn put(
    State(app): State<App>,
    User(uid): User,
    Path(id): Path<String>,
    Json(p): Json<Change>,
) -> Api<(StatusCode, Json<Progress>)> {
    if p.position_sec < 0.0 || p.duration_sec < p.position_sec || p.base_revision < 0 {
        return Err(INVALID);
    }
    // Acquire the SQLite writer lock before checking ownership, replay and revision.
    let mut tx = app.db.begin_with("BEGIN IMMEDIATE").await?;
    sqlx::query!(
        "SELECT f.id
             FROM media_files f
             JOIN media_sources s ON s.id=f.source_id
             WHERE f.id=? AND s.user_id=?",
        id,
        uid
    )
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(MISSING)?;
    let event = p.event_id.to_string();
    let replay = sqlx::query_scalar!(
        "SELECT revision
             FROM progress_events
             WHERE user_id=? AND item_id=? AND event_id=?",
        uid,
        id,
        event
    )
    .fetch_optional(&mut *tx)
    .await?;
    if replay.is_none() {
        let current = sqlx::query_scalar!(
            "SELECT revision FROM playback_progress WHERE user_id=? AND item_id=?",
            uid,
            id
        )
        .fetch_optional(&mut *tx)
        .await?
        .unwrap_or(0);
        if p.base_revision != current {
            if current == 0 {
                return Err(INVALID);
            }
            let latest = read(&mut tx, &uid, &id).await?;
            tx.commit().await?;
            return Ok((StatusCode::CONFLICT, latest));
        }
        let next = current + 1;
        sqlx::query!(
            "INSERT INTO playback_progress
                (user_id,item_id,position_sec,duration_sec,is_watched,
                 selected_audio_track,selected_sub_track,revision)
             VALUES (?,?,?,?,?,?,?,?)
             ON CONFLICT(user_id,item_id) DO UPDATE SET
                position_sec=excluded.position_sec, duration_sec=excluded.duration_sec,
                is_watched=excluded.is_watched, selected_audio_track=excluded.selected_audio_track,
                selected_sub_track=excluded.selected_sub_track, revision=excluded.revision,
                updated_at=unixepoch()",
            uid,
            id,
            p.position_sec,
            p.duration_sec,
            p.is_watched,
            p.selected_audio_track,
            p.selected_sub_track,
            next
        )
        .execute(&mut *tx)
        .await?;
        sqlx::query!(
            "INSERT INTO progress_events(user_id,item_id,event_id,revision) VALUES(?,?,?,?)",
            uid,
            id,
            event,
            next
        )
        .execute(&mut *tx)
        .await?;
        super::sync::record(&mut tx, &uid, super::sync::Change::Progress(&id, next)).await?;
    }
    let value = read(&mut tx, &uid, &id).await?;
    tx.commit().await?;
    if replay.is_none() {
        let _ = app.wake.send(uid);
    }
    Ok((StatusCode::OK, value))
}
