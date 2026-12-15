//! Only explicit searches can leave the machine. Scans read this user's cache.
use super::{Api, ApiError, App, INTERNAL, INVALID, auth::User};
use axum::{
    Json,
    extract::{Query, State},
    http::StatusCode,
};
use serde::{Deserialize, Serialize};
use sqlx::SqliteConnection;
use std::{sync::Arc, time::Duration};

#[derive(Clone)]
pub(super) struct Provider {
    token: Option<Arc<str>>,
    client: reqwest::Client,
}
impl Provider {
    pub fn new(token: Option<String>) -> Result<Self, reqwest::Error> {
        let token = token.filter(|s| !s.trim().is_empty()).map(Into::into);
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(5))
            .https_only(true)
            .build()?;
        Ok(Self { token, client })
    }
    async fn lookup(&self, q: &str) -> Option<Vec<Hit>> {
        let token = self.token.as_ref()?;
        let response = self
            .client
            .get("https://api.themoviedb.org/3/search/multi")
            .query(&[
                ("query", q),
                ("language", "zh-CN"),
                ("include_adult", "false"),
            ])
            .bearer_auth(token)
            .send()
            .await
            .ok()?;
        if !response.status().is_success() {
            return None;
        }
        let page = response.json::<Page>().await.ok()?;
        Some(
            page.results
                .into_iter()
                .filter_map(parse_hit)
                .take(20)
                .collect(),
        )
    }
}

#[derive(Deserialize)]
struct Page {
    results: Vec<serde_json::Value>,
}

#[derive(Serialize, Deserialize)]
pub struct Hit {
    pub tmdb_id: i64,
    pub title: String,
    pub original_title: Option<String>,
    pub media_type: String,
    pub release_year: Option<i64>,
    pub overview: Option<String>,
    pub poster_url: Option<String>,
}
fn parse_hit(value: serde_json::Value) -> Option<Hit> {
    let string = |k: &str| {
        value
            .get(k)?
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
    };
    let (media_type, title, original, date) = match value.get("media_type")?.as_str()? {
        "movie" => ("movie", "title", "original_title", "release_date"),
        "tv" => ("tv_show", "name", "original_name", "first_air_date"),
        _ => return None,
    };
    let poster_url = string("poster_path")
        .filter(|p| {
            p.starts_with('/')
                && p.len() > 1
                && !p.contains("..")
                && p[1..]
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        })
        .map(|p| format!("https://image.tmdb.org/t/p/w500{p}"));
    Some(Hit {
        tmdb_id: value.get("id")?.as_i64().filter(|id| *id > 0)?,
        title: string(title)?,
        original_title: string(original),
        media_type: media_type.into(),
        release_year: string(date).and_then(|s| s.get(..4)?.parse().ok()),
        overview: string("overview"),
        poster_url,
    })
}

#[derive(Deserialize)]
pub struct Search {
    q: String,
}
#[derive(Serialize)]
pub struct Response {
    results: Vec<Hit>,
    cached: bool,
    stale: bool,
}

pub async fn search(
    State(app): State<App>,
    User(uid): User,
    Query(params): Query<Search>,
) -> Api<Json<Response>> {
    let q = params.q.trim();
    if q.is_empty() || q.len() > 256 || q.contains(char::is_control) || q.contains(['/', '\\']) {
        return Err(INVALID);
    }
    let key = q.to_lowercase();
    let cached = sqlx::query!(
        "SELECT payload, fetched_at FROM tmdb_cache WHERE user_id=? AND query=?",
        uid,
        key
    )
    .fetch_optional(&app.db)
    .await?
    .and_then(|r| {
        let results = serde_json::from_str(&r.payload).ok()?;
        Some(Response {
            results,
            cached: true,
            stale: r.fetched_at + 86400 <= jsonwebtoken::get_current_timestamp() as i64,
        })
    });
    let cached = match cached {
        Some(hit) if !hit.stale => return Ok(Json(hit)),
        other => other,
    };
    let Some(results) = app.tmdb.lookup(q).await else {
        return cached.map(Json).ok_or(ApiError(
            StatusCode::SERVICE_UNAVAILABLE,
            "metadata_unavailable",
        ));
    };
    let payload = serde_json::to_string(&results).map_err(|_| INTERNAL)?;
    sqlx::query!(
        "INSERT INTO tmdb_cache(user_id,query,payload) VALUES(?,?,?)
        ON CONFLICT(user_id,query) DO UPDATE SET payload=excluded.payload,fetched_at=unixepoch()",
        uid,
        key,
        payload
    )
    .execute(&app.db)
    .await?;
    Ok(Json(Response {
        results,
        cached: false,
        stale: false,
    }))
}

// Never guess between remakes, or between a film and a TV series.
pub(super) fn select(
    payload: &str,
    key: &str,
    kind: &str,
    year: Option<i64>,
    id: Option<i64>,
) -> Option<Hit> {
    let hits: Vec<Hit> = serde_json::from_str(payload).ok()?;
    let mut matches = hits.into_iter().filter(|h| {
        h.media_type == kind
            && if let Some(id) = id {
                h.tmdb_id == id
            } else {
                (h.title.to_lowercase() == key
                    || h.original_title
                        .as_ref()
                        .is_some_and(|t| t.to_lowercase() == key))
                    && (year.is_none() || year == h.release_year)
            }
    });
    let hit = matches.next()?;
    matches.next().is_none().then_some(hit)
}
pub(super) async fn cache(
    conn: &mut SqliteConnection,
    uid: &str,
    key: &str,
) -> Api<Option<String>> {
    Ok(sqlx::query_scalar!(
        "SELECT payload FROM tmdb_cache WHERE user_id=? AND query=?",
        uid,
        key
    )
    .fetch_optional(conn)
    .await?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[tokio::test]
    async fn offline_search_serves_stale_data_without_an_api_key() {
        let db = sqlx::SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::migrate!("../../migrations").run(&db).await.unwrap();
        sqlx::raw_sql(
            "INSERT INTO users(id, username, password_hash) VALUES ('u','sample','test');
          INSERT INTO tmdb_cache(user_id,query,payload,fetched_at) VALUES ('u','previous','[]',0);",
        )
        .execute(&db)
        .await
        .unwrap();
        let app = App {
            wake: tokio::sync::broadcast::channel(64).0,
            db,
            secret: Arc::from([0; 32]),
            hashes: Arc::new(tokio::sync::Semaphore::new(1)),
            tmdb: Provider {
                token: None,
                client: reqwest::Client::new(),
            },
        };
        let result = search(
            State(app.clone()),
            User("u".into()),
            Query(Search {
                q: "previous".into(),
            }),
        )
        .await
        .unwrap();
        assert!(result.stale && result.cached);
        let miss = search(
            State(app),
            User("u".into()),
            Query(Search {
                q: "uncached".into(),
            }),
        )
        .await;
        assert!(matches!(
            miss,
            Err(ApiError(StatusCode::SERVICE_UNAVAILABLE, _))
        ));
    }

    #[test]
    fn rejects_ambiguous_matches_and_untrusted_images() {
        let items = [
            json!({"id":10,"media_type":"movie","title":"One","release_date":"2000-01-01","poster_path":"//host/file"}),
            json!({"id":11,"media_type":"movie","title":"One","release_date":"2020-01-01","poster_path":"/safe.jpg"}),
            json!({"media_type":"person"}),
        ];
        let hits: Vec<_> = items.into_iter().filter_map(parse_hit).collect();
        assert_eq!(hits.len(), 2);
        assert!(hits[0].poster_url.is_none());
        let payload = serde_json::to_string(&hits).unwrap();
        assert!(select(&payload, "one", "movie", None, None).is_none());
        let found = select(&payload, "one", "movie", Some(2020), None).unwrap();
        assert_eq!(
            found.poster_url.as_deref(),
            Some("https://image.tmdb.org/t/p/w500/safe.jpg")
        );
    }
}
