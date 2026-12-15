mod auth;
mod library;
mod progress;
mod scan;
mod sources;
mod sync;
mod tmdb;

use axum::{
    Json, Router,
    extract::DefaultBodyLimit,
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::{get, post},
};
use serde::Serialize;
use sqlx::{
    SqlitePool,
    sqlite::{SqliteConnectOptions, SqliteJournalMode, SqlitePoolOptions},
};
use std::{str::FromStr, sync::Arc, time::Duration};

#[derive(Clone)]
struct App {
    db: SqlitePool,
    wake: tokio::sync::broadcast::Sender<String>,
    secret: Arc<[u8]>,
    tmdb: tmdb::Provider,
    hashes: Arc<tokio::sync::Semaphore>,
}

#[derive(Serialize)]
struct Health {
    status: &'static str,
}

pub async fn app(url: &str, secret: &[u8]) -> Result<Router, Box<dyn std::error::Error>> {
    build_app(
        SqliteConnectOptions::from_str(url)?,
        if url.contains(":memory:") { 1 } else { 5 },
        secret,
        std::env::var("ORBIRAY_TMDB_TOKEN").ok(),
    )
    .await
}

/// Local app helper. Never inherit standalone database or provider configuration.
pub async fn preview_app(
    path: &std::path::Path,
    secret: &[u8],
) -> Result<Router, Box<dyn std::error::Error>> {
    build_app(SqliteConnectOptions::new().filename(path), 5, secret, None).await
}

async fn build_app(
    options: SqliteConnectOptions,
    max_connections: u32,
    secret: &[u8],
    tmdb_token: Option<String>,
) -> Result<Router, Box<dyn std::error::Error>> {
    if secret.len() < 32 {
        return Err("JWT secret must be at least 32 bytes".into());
    }
    let options = options
        .create_if_missing(true)
        .foreign_keys(true)
        .journal_mode(SqliteJournalMode::Wal)
        .busy_timeout(Duration::from_secs(5));
    let db = SqlitePoolOptions::new()
        .max_connections(max_connections)
        .connect_with(options)
        .await?;
    sqlx::migrate!("../../migrations").run(&db).await?;
    let api = Router::new()
        .route("/ws/sync", get(sync::subscribe))
        .route(
            "/sources/{id}/scan",
            post(scan::scan).layer(DefaultBodyLimit::max(4 * 1024 * 1024)),
        )
        .route("/library/home", get(library::home))
        .route("/library/items/{id}", get(library::detail))
        .route("/proxy/tmdb/search", get(tmdb::search))
        .route("/auth/register", post(auth::register))
        .route("/auth/login", post(auth::login))
        .route("/auth/refresh", post(auth::refresh))
        .route("/auth/logout", post(auth::logout))
        .route("/sources", get(sources::list).post(sources::create))
        .route(
            "/sources/{id}",
            get(sources::one)
                .put(sources::update)
                .delete(sources::remove),
        )
        .route("/sources/{id}/files", post(sources::file))
        .route("/progress/{item_id}", get(progress::get).put(progress::put));
    Ok(Router::new()
        .route("/healthz", get(|| async { Json(Health { status: "ok" }) }))
        .nest("/api/v1", api)
        .layer(DefaultBodyLimit::max(16384))
        .with_state(App {
            db,
            wake: tokio::sync::broadcast::channel(64).0,
            tmdb: tmdb::Provider::new(tmdb_token)?,
            secret: secret.into(),
            hashes: Arc::new(tokio::sync::Semaphore::new(4)),
        }))
}

#[derive(Debug)]
struct ApiError(StatusCode, &'static str);
type Api<T> = Result<T, ApiError>;
const INVALID: ApiError = ApiError(StatusCode::BAD_REQUEST, "invalid_input");
const MISSING: ApiError = ApiError(StatusCode::NOT_FOUND, "not_found");
const INTERNAL: ApiError = ApiError(StatusCode::INTERNAL_SERVER_ERROR, "internal_error");
impl From<sqlx::Error> for ApiError {
    fn from(e: sqlx::Error) -> Self {
        match e {
            sqlx::Error::RowNotFound => MISSING,
            sqlx::Error::Database(db) if db.is_unique_violation() => {
                ApiError(StatusCode::CONFLICT, "already_exists")
            }
            _ => {
                eprintln!("database operation failed: {e}");
                INTERNAL
            }
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        #[derive(Serialize)]
        struct Failure {
            error: &'static str,
        }
        (self.0, Json(Failure { error: self.1 })).into_response()
    }
}
