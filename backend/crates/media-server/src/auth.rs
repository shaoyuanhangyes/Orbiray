use super::{Api, ApiError, App, INTERNAL, INVALID};
use argon2::{
    Argon2, PasswordHash, PasswordHasher, PasswordVerifier,
    password_hash::{SaltString, rand_core::OsRng},
};
use axum::{
    Json,
    extract::{FromRequestParts, State},
    http::{StatusCode, header, request::Parts},
};
use jsonwebtoken::{
    Algorithm, DecodingKey, EncodingKey, Header, Validation, decode, encode, get_current_timestamp,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use sqlx::SqliteConnection;
use uuid::Uuid;

const DENIED: ApiError = ApiError(StatusCode::UNAUTHORIZED, "unauthorized");
const TTL: u64 = 900;
#[derive(Deserialize)]
pub struct Credentials {
    username: String,
    password: String,
}

#[derive(Deserialize)]
pub struct Refresh {
    refresh_token: String,
}

#[derive(Serialize)]
pub struct Tokens {
    access_token: String,
    refresh_token: String,
    user_id: String,
    expires_in: u64,
}

#[derive(Serialize, Deserialize)]
pub(super) struct Claims {
    pub(super) sub: String,
    pub(super) exp: u64,
    iss: String,
}

pub struct User(pub String);

impl FromRequestParts<App> for User {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, state: &App) -> Api<Self> {
        Ok(User(Claims::from_request_parts(parts, state).await?.sub))
    }
}

impl FromRequestParts<App> for Claims {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, state: &App) -> Api<Self> {
        let (scheme, token) = parts
            .headers
            .get(header::AUTHORIZATION)
            .and_then(|h| h.to_str().ok())
            .and_then(|h| h.split_once(' '))
            .ok_or(DENIED)?;
        if !scheme.eq_ignore_ascii_case("bearer") {
            return Err(DENIED);
        }
        let mut validation = Validation::new(Algorithm::HS256);
        validation.set_issuer(&["orbiray"]);
        validation.leeway = 0;
        let data = decode::<Claims>(token, &DecodingKey::from_secret(&state.secret), &validation)
            .map_err(|_| DENIED)?;
        Ok(data.claims)
    }
}

// Bound concurrent memory-hard hashes and keep them off Tokio's I/O threads.
async fn password(app: &App, plain: String, existing: Option<String>) -> Api<String> {
    if !(8..=1024).contains(&plain.len()) {
        return Err(INVALID);
    }
    let permit = app
        .hashes
        .clone()
        .try_acquire_owned()
        .map_err(|_| ApiError(StatusCode::TOO_MANY_REQUESTS, "busy"))?;
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        let argon = Argon2::default();
        if let Some(hash) = existing {
            let parsed = PasswordHash::new(&hash).map_err(|_| INTERNAL)?;
            argon
                .verify_password(plain.as_bytes(), &parsed)
                .map_err(|_| DENIED)?;
            Ok(hash)
        } else {
            argon
                .hash_password(plain.as_bytes(), &SaltString::generate(&mut OsRng))
                .map(|v| v.to_string())
                .map_err(|_| INTERNAL)
        }
    })
    .await
    .map_err(|_| INTERNAL)?
}

async fn issue(db: &mut SqliteConnection, app: &App, user_id: String) -> Api<Json<Tokens>> {
    let now = get_current_timestamp();
    let claims = Claims {
        sub: user_id.clone(),
        exp: now + TTL,
        iss: "orbiray".into(),
    };
    let access_token = encode(
        &Header::default(),
        &claims,
        &EncodingKey::from_secret(&app.secret),
    )
    .map_err(|_| INTERNAL)?;
    let refresh_token = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    let hash = Sha256::digest(refresh_token.as_bytes()).to_vec();
    let expiry = now as i64 + 30 * 86400;
    sqlx::query!("DELETE FROM refresh_tokens WHERE expires_at <= unixepoch()")
        .execute(&mut *db)
        .await?;
    sqlx::query!(
        "INSERT INTO refresh_tokens(token_hash,user_id,expires_at) VALUES(?,?,?)",
        hash,
        user_id,
        expiry
    )
    .execute(db)
    .await?;
    Ok(Json(Tokens {
        access_token,
        refresh_token,
        user_id,
        expires_in: TTL,
    }))
}

pub async fn register(State(app): State<App>, Json(input): Json<Credentials>) -> Api<Json<Tokens>> {
    let username = input.username.trim();
    if username.is_empty() || username.len() > 128 || username.contains(char::is_control) {
        return Err(INVALID);
    }
    let hash = password(&app, input.password, None).await?;
    let id = Uuid::new_v4().to_string();
    let mut tx = app.db.begin().await?;
    sqlx::query!(
        "INSERT INTO users(id,username,password_hash) VALUES (?,?,?)",
        id,
        username,
        hash
    )
    .execute(&mut *tx)
    .await?;
    let tokens = issue(&mut tx, &app, id).await?;
    tx.commit().await?;
    Ok(tokens)
}

pub async fn login(State(app): State<App>, Json(input): Json<Credentials>) -> Api<Json<Tokens>> {
    let name = input.username.trim();
    let user = sqlx::query!("SELECT id,password_hash FROM users WHERE username=?", name)
        .fetch_optional(&app.db)
        .await?;
    let (id, hash) = user
        .map(|u| (Some(u.id), Some(u.password_hash)))
        .unwrap_or_default();
    password(&app, input.password, hash).await?;
    let mut conn = app.db.acquire().await?;
    issue(&mut conn, &app, id.ok_or(DENIED)?).await
}

pub async fn refresh(State(app): State<App>, Json(input): Json<Refresh>) -> Api<Json<Tokens>> {
    let hash = Sha256::digest(input.refresh_token.as_bytes()).to_vec();
    let mut tx = app.db.begin().await?;
    let id = sqlx::query_scalar!(
        "DELETE
             FROM refresh_tokens
             WHERE token_hash=? AND expires_at>unixepoch()
             RETURNING user_id",
        hash
    )
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(DENIED)?;
    let tokens = issue(&mut tx, &app, id).await?;
    tx.commit().await?;
    Ok(tokens)
}

pub async fn logout(State(app): State<App>, Json(input): Json<Refresh>) -> Api<StatusCode> {
    let hash = Sha256::digest(input.refresh_token.as_bytes()).to_vec();
    sqlx::query!("DELETE FROM refresh_tokens WHERE token_hash=?", hash)
        .execute(&app.db)
        .await?;
    Ok(StatusCode::NO_CONTENT)
}
