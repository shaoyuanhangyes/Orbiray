use super::{Api, App, INVALID, MISSING, auth::User};
use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SourceInput {
    name: String,
    protocol: String,
    host: String,
    port: Option<u16>,
    root_path: String,
}

impl SourceInput {
    fn validate(&self) -> Api<()> {
        let bad_host = self.host.contains(['@', '/', '\\', '?', '#'])
            || self.host.contains(char::is_whitespace);
        if !matches!(
            self.protocol.as_str(),
            "local" | "smb" | "webdav" | "emby" | "jellyfin" | "plex"
        ) || self.name.trim().is_empty()
            || self.name.len() > 256
            || self.root_path.trim().is_empty()
            || self.root_path.len() > 4096
            || self.port == Some(0)
            || self.host.len() > 255
            || bad_host
            || (self.protocol != "local" && self.host.is_empty())
            || [&self.name, &self.host, &self.root_path]
                .iter()
                .any(|v| v.contains(char::is_control))
        {
            return Err(INVALID);
        }
        Ok(())
    }
}

#[derive(Serialize)]
pub struct Source {
    id: String,
    name: String,
    protocol: String,
    host: String,
    port: Option<i64>,
    root_path: String,
    created_at: i64,
}

pub async fn create(
    State(app): State<App>,
    User(uid): User,
    Json(s): Json<SourceInput>,
) -> Api<Json<Source>> {
    s.validate()?;
    let id = Uuid::new_v4().to_string();
    Ok(Json(
        sqlx::query_as!(
            Source,
            "INSERT INTO media_sources(id,user_id,name,protocol,host,port,root_path)
             VALUES (?,?,?,?,?,?,?)
             RETURNING id,name,protocol,host,port,root_path,created_at",
            id,
            uid,
            s.name,
            s.protocol,
            s.host,
            s.port,
            s.root_path
        )
        .fetch_one(&app.db)
        .await?,
    ))
}

pub async fn update(
    State(app): State<App>,
    User(uid): User,
    Path(id): Path<String>,
    Json(s): Json<SourceInput>,
) -> Api<Json<Source>> {
    s.validate()?;
    Ok(Json(
        sqlx::query_as!(
            Source,
            "UPDATE media_sources
             SET name=?,protocol=?,host=?,port=?,root_path=?
             WHERE id=? AND user_id=?
             RETURNING id,name,protocol,host,port,root_path,created_at",
            s.name,
            s.protocol,
            s.host,
            s.port,
            s.root_path,
            id,
            uid
        )
        .fetch_one(&app.db)
        .await?,
    ))
}

pub async fn one(
    State(app): State<App>,
    User(uid): User,
    Path(id): Path<String>,
) -> Api<Json<Source>> {
    Ok(Json(
        sqlx::query_as!(
            Source,
            "SELECT id,name,protocol,host,port,root_path,created_at
             FROM media_sources
             WHERE id=? AND user_id=?",
            id,
            uid
        )
        .fetch_one(&app.db)
        .await?,
    ))
}

pub async fn list(State(app): State<App>, User(uid): User) -> Api<Json<Vec<Source>>> {
    Ok(Json(
        sqlx::query_as!(
            Source,
            "SELECT id,name,protocol,host,port,root_path,created_at
             FROM media_sources
             WHERE user_id=?
             ORDER BY created_at,id",
            uid
        )
        .fetch_all(&app.db)
        .await?,
    ))
}

pub async fn remove(
    State(app): State<App>,
    User(uid): User,
    Path(id): Path<String>,
) -> Api<StatusCode> {
    let mut tx = app.db.begin().await?;
    let rows = sqlx::query!(
        "DELETE FROM media_sources WHERE id=? AND user_id=?",
        id,
        uid
    )
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if rows == 0 {
        return Err(MISSING);
    }
    super::sync::record(&mut tx, &uid, super::sync::Change::Delete(&id)).await?;
    tx.commit().await?;
    let _ = app.wake.send(uid);
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FileInput {
    relative_path: String,
}

#[derive(Serialize)]
pub struct MediaFile {
    id: String,
    source_id: String,
    relative_path: String,
}

pub async fn file(
    State(app): State<App>,
    User(uid): User,
    Path(source): Path<String>,
    Json(input): Json<FileInput>,
) -> Api<Json<MediaFile>> {
    let path = input.relative_path;
    if !valid_path(&path) {
        return Err(INVALID);
    }
    let id = Uuid::new_v4().to_string();
    Ok(Json(
        sqlx::query_as!(
            MediaFile,
            "INSERT INTO media_files(id,source_id,relative_path)
             SELECT ?,id,?
             FROM media_sources
             WHERE id=? AND user_id=? ON CONFLICT(source_id,relative_path) DO UPDATE
             SET relative_path=excluded.relative_path
             RETURNING id,source_id,relative_path",
            id,
            path,
            source,
            uid
        )
        .fetch_one(&app.db)
        .await?,
    ))
}

pub(super) fn valid_path(path: &str) -> bool {
    path.len() <= 4096
        && !path.contains(char::is_control)
        && !path.contains('\\')
        && !path.contains("://")
        && !path.split('/').any(|part| matches!(part, "" | "." | ".."))
}
