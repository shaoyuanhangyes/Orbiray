use axum::{
    Router,
    body::{Body, to_bytes},
    http::Request,
};
use serde_json::{Value, json};
use tower::ServiceExt;
use uuid::Uuid;

async fn request(
    app: &Router,
    method: &str,
    path: &str,
    token: &str,
    body: Value,
    status: u16,
) -> Value {
    let mut req = Request::builder()
        .method(method)
        .uri(format!("/api/v1/{path}"))
        .header("content-type", "application/json");
    if !token.is_empty() {
        req = req.header("authorization", format!("Bearer {token}"))
    }
    let res = app
        .clone()
        .oneshot(req.body(Body::from(body.to_string())).unwrap())
        .await
        .unwrap();
    assert_eq!(res.status(), status, "{method} {path}");
    let bytes = to_bytes(res.into_body(), 65536).await.unwrap();
    if bytes.is_empty() || status == 422 {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap()
    }
}
async fn app() -> Router {
    media_server::app("sqlite::memory:", &[42; 32])
        .await
        .unwrap()
}
fn credentials(name: &str) -> Value {
    json!({"username":name,"password":Uuid::new_v4()})
}
async fn signup(app: &Router, name: &str) -> Value {
    request(app, "POST", "auth/register", "", credentials(name), 200).await
}

#[tokio::test]
async fn auth_lifecycle() {
    let app = app().await;
    let user = credentials("viewer");
    request(&app, "POST", "auth/register", "", user.clone(), 200).await;
    request(&app, "POST", "auth/register", "", user.clone(), 409).await;
    request(&app, "POST", "auth/login", "", credentials("viewer"), 401).await;
    let session = request(&app, "POST", "auth/login", "", user, 200).await;
    let old = json!({"refresh_token":session["refresh_token"]});
    let rotated = request(&app, "POST", "auth/refresh", "", old.clone(), 200).await;
    request(&app, "POST", "auth/refresh", "", old, 401).await;
    let current = json!({"refresh_token":rotated["refresh_token"]});
    request(&app, "POST", "auth/logout", "", current.clone(), 204).await;
    request(&app, "POST", "auth/refresh", "", current, 401).await;
    request(&app, "GET", "sources", "", Value::Null, 401).await;
    request(&app, "GET", "sources", "invalid", Value::Null, 401).await;
}
#[tokio::test]
async fn source_ownership_and_resume() {
    let app = app().await;
    let owner = signup(&app, "owner").await;
    let stranger = signup(&app, "other").await;
    let a = owner["access_token"].as_str().unwrap();
    let b = stranger["access_token"].as_str().unwrap();
    let mut input =
        json!({"name":"NAS","host":"nas.local","protocol":"smb","root_path":"/movies","port":445});
    let mut bad = input.clone();
    bad["password"] = json!("reject");
    request(&app, "POST", "sources", a, bad, 422).await;
    let source = request(&app, "POST", "sources", a, input.clone(), 200).await;
    let path = format!("sources/{}", source["id"].as_str().unwrap());
    assert_eq!(
        request(&app, "GET", "sources", b, Value::Null, 200).await,
        json!([])
    );
    for method in ["GET", "PUT", "DELETE"] {
        request(&app, method, &path, b, input.clone(), 404).await;
    }
    input["name"] = json!("Films");
    assert_eq!(
        request(&app, "PUT", &path, a, input, 200).await["name"],
        "Films"
    );
    let files = format!("{path}/files");
    for bad in ["../x", "/x", "a/../b", "a//b", "a\\b"] {
        request(&app, "POST", &files, a, json!({"relative_path":bad}), 400).await;
    }
    let file = json!({"relative_path":"剧集/S01E02.mkv"});
    request(&app, "POST", &files, b, file.clone(), 404).await;
    let item = request(&app, "POST", &files, a, file.clone(), 200).await;
    assert_eq!(request(&app, "POST", &files, a, file, 200).await, item);
    let progress = format!("progress/{}", item["id"].as_str().unwrap());
    let mut event = json!({"position_sec":900.5,"duration_sec":3600,"is_watched":false,"selected_audio_track":2,"selected_sub_track":null,"base_revision":0,"event_id":Uuid::new_v4()});
    request(&app, "GET", &progress, a, Value::Null, 404).await;
    request(&app, "PUT", &progress, b, event.clone(), 404).await;
    let first = request(&app, "PUT", &progress, a, event.clone(), 200).await;
    assert_eq!(first["revision"], 1);
    assert_eq!(first["position_sec"], 900.5);
    request(&app, "GET", &progress, b, Value::Null, 404).await;
    let replay = event.clone();
    event["event_id"] = json!(Uuid::new_v4());
    request(&app, "PUT", &progress, a, event.clone(), 409).await;
    event["base_revision"] = json!(1);
    event["position_sec"] = json!(4000);
    request(&app, "PUT", &progress, a, event.clone(), 400).await;
    event["position_sec"] = json!(300);
    let second = request(&app, "PUT", &progress, a, event, 200).await;
    assert_eq!(second["revision"], 2);
    assert_eq!(
        request(&app, "PUT", &progress, a, replay, 200).await,
        second
    );
    assert_eq!(
        request(&app, "GET", &progress, a, Value::Null, 200).await,
        second
    );
    request(&app, "DELETE", &path, a, Value::Null, 204).await;
    request(&app, "GET", &progress, a, Value::Null, 404).await;
}

#[tokio::test]
async fn revision_survives_restart_and_only_one_concurrent_writer_wins() {
    let temp = tempfile::tempdir().unwrap();
    let url = format!("sqlite://{}", temp.path().join("test.sqlite").display());
    let app = media_server::app(&url, &[7; 32]).await.unwrap();
    let owner = signup(&app, "viewer").await;
    let token = owner["access_token"].as_str().unwrap();
    let source = request(
        &app,
        "POST",
        "sources",
        token,
        json!({"name":"Local","protocol":"local","host":"","root_path":"/"}),
        200,
    )
    .await;
    let files = format!("sources/{}/files", source["id"].as_str().unwrap());
    let file = request(
        &app,
        "POST",
        &files,
        token,
        json!({"relative_path":"movie.mp4"}),
        200,
    )
    .await;
    let path = format!("/api/v1/progress/{}", file["id"].as_str().unwrap());
    let send = |position: u32| {
        let body = json!({"event_id":Uuid::new_v4(),"base_revision":0,"position_sec":position,"duration_sec":3600,"is_watched":false});
        let req = Request::put(&path)
            .header("authorization", format!("Bearer {token}"))
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        app.clone().oneshot(req)
    };
    let (a, b) = tokio::join!(send(900), send(1200));
    let mut codes = [a.unwrap().status().as_u16(), b.unwrap().status().as_u16()];
    codes.sort();
    assert_eq!(codes, [200, 409]);
    drop(app);
    let restarted = media_server::app(&url, &[7; 32]).await.unwrap();
    let saved = request(
        &restarted,
        "GET",
        path.trim_start_matches("/api/v1/"),
        token,
        Value::Null,
        200,
    )
    .await;
    assert_eq!(saved["revision"], 1);
    assert!([900.0, 1200.0].contains(&saved["position_sec"].as_f64().unwrap()));
}

async fn library_fixture(app: &Router) -> (String, String) {
    let auth = signup(app, "library").await;
    let token = auth["access_token"].as_str().unwrap();
    let source = request(
        app,
        "POST",
        "sources",
        token,
        json!({"name":"test","protocol":"smb","host":"nas.invalid","root_path":"/"}),
        200,
    )
    .await;
    (
        token.to_owned(),
        format!("sources/{}", source["id"].as_str().unwrap()),
    )
}

#[tokio::test]
async fn incremental_scan_preserves_progress_and_groups_episodes() {
    let app = app().await;
    let (token, source) = library_fixture(&app).await;
    let files = format!("{source}/files");
    let scan = format!("{source}/scan");
    let episode = "Fiction.S01E02.2160p.DV.mkv";
    let original = request(
        &app,
        "POST",
        &files,
        &token,
        json!({"relative_path":episode}),
        200,
    )
    .await;
    let progress = format!("progress/{}", original["id"].as_str().unwrap());
    let mut event = json!({"event_id":Uuid::new_v4(),"base_revision":0,"position_sec":900.25,"duration_sec":2700,"is_watched":false,"selected_sub_track":4});
    let saved = request(&app, "PUT", &progress, &token, event.clone(), 200).await;
    let mut batch = json!({"files":[
        {"relative_path":episode,"nfo_xml":"<episodedetails><title>Pilot</title><showtitle>Fiction</showtitle><season>1</season><episode>2</episode></episodedetails>"},
        {"relative_path":"Fiction.S01E01.mkv","poster_path":"shows/poster.jpg"},
        {"relative_path":"Fiction.S02E01.mkv"},
        {"relative_path":"Fiction.S02E01.mkv"},
        {"relative_path":"Feature.2020.1080p.mp4","modified_at":12,"size_bytes":105,"nfo_xml":"<movie><title>原片</title><plot>简介</plot><year>2021</year></movie>"}
    ]});
    let first = request(&app, "POST", &scan, &token, batch.clone(), 200).await;
    assert_eq!(
        first,
        json!({"added":4,"unchanged":0,"skipped":1,"warnings":0,"updated":0})
    );
    let repeated = request(&app, "POST", &scan, &token, batch.clone(), 200).await;
    assert_eq!(repeated["unchanged"], 4);
    let home = request(&app, "GET", "library/home", &token, Value::Null, 200).await;
    assert_eq!(home["recently_added"].as_array().unwrap().len(), 2);
    assert_eq!(home["tv_shows"].as_array().unwrap().len(), 1);
    let show = &home["continue_watching"][0];
    assert_eq!(show["file_id"], original["id"]);
    assert_eq!(show["progress"], saved);
    assert_eq!(show["poster_path"], "shows/poster.jpg");
    assert_eq!(show["hdr_type"], "dolby_vision");
    assert_eq!(show["episode_title"], "Pilot");
    let detail = format!("library/items/{}", show["id"].as_str().unwrap());
    let detail = request(&app, "GET", &detail, &token, Value::Null, 200).await;
    assert_eq!(detail["files"].as_array().unwrap().len(), 3);
    assert_eq!(detail["files"][0]["episode_number"], 1);
    assert_eq!(detail["files"][1], *show);
    assert_eq!(detail["files"][2]["season_number"], 2);
    assert_eq!(home["movies"][0]["release_year"], 2021);
    batch["files"][4]["nfo_xml"] = json!("<movie><title>新版</title></movie>");
    let delta = request(&app, "POST", &scan, &token, batch, 200).await;
    assert_eq!(delta["updated"], 1);
    assert_eq!(delta["unchanged"], 3);
    event["base_revision"] = json!(1);
    event["event_id"] = json!(Uuid::new_v4());
    event["is_watched"] = json!(true);
    request(&app, "PUT", &progress, &token, event, 200).await;
    let new_home = request(&app, "GET", "library/home", &token, Value::Null, 200).await;
    assert_eq!(new_home["continue_watching"], json!([]));
    assert_eq!(new_home["movies"][0]["title"], "新版");
    assert_eq!(
        new_home["movies"][0]["file_id"],
        home["movies"][0]["file_id"]
    );
}

#[tokio::test]
async fn malformed_nfo_and_offline_scans_do_not_destroy_good_metadata() {
    let app = app().await;
    let (token, source) = library_fixture(&app).await;
    let scan = format!("{source}/scan");
    let batch = json!({"files":[
        {"relative_path":"bad.2023.MKV","nfo_xml":"<movie>","poster_path":"https://example.invalid/image.jpg"},
        {"relative_path":"../../private.mkv"},{"relative_path":"/other.mp4"},
        {"relative_path":"junk.txt"},{"relative_path":"clip.mkv","size_bytes":-1},
        {"relative_path":"ok.mp4","nfo_xml":"<movie><title>Local</title></movie>","poster_path":"poster.jpg"}
    ]});
    let result = request(&app, "POST", &scan, &token, batch, 200).await;
    assert_eq!(result["warnings"], 2);
    assert_eq!(result["added"], 2);
    assert_eq!(result["skipped"], 4);
    for files in [
        json!([]),
        json!([{"relative_path":"ok.mp4"}]),
        json!([{"relative_path":"ok.mp4","nfo_xml":"<movie>"}]),
    ] {
        request(&app, "POST", &scan, &token, json!({"files":files}), 200).await;
    }
    let home = request(&app, "GET", "library/home", &token, Value::Null, 200).await;
    assert_eq!(home["movies"].as_array().unwrap().len(), 2);
    let movies = home["movies"].as_array().unwrap();
    let local = movies.iter().find(|v| v["title"] == "Local").unwrap();
    assert_eq!(local["poster_path"], "poster.jpg");
    let fallback = movies.iter().find(|v| v["title"] == "bad").unwrap();
    assert_eq!(fallback["metadata_source"], "filename");
    assert!(fallback["poster_path"].is_null());
    let page = request(
        &app,
        "GET",
        "library/home?offset=1&limit=1",
        &token,
        Value::Null,
        200,
    )
    .await;
    assert_eq!(page["movies"][0], movies[1]);
    request(
        &app,
        "GET",
        "library/home?limit=0",
        &token,
        Value::Null,
        400,
    )
    .await;
}

#[tokio::test]
async fn library_isolation_limits_and_source_deletion() {
    let app = app().await;
    let (owner, source) = library_fixture(&app).await;
    let second = signup(&app, "second").await;
    let stranger = second["access_token"].as_str().unwrap();
    let scan = format!("{source}/scan");
    let batch = json!({"files":[{"relative_path":"sample.mp4","nfo_xml":format!("<movie><title>Sample</title><!--{}--></movie>","x".repeat(20000))}]});
    request(&app, "POST", &scan, "", batch.clone(), 401).await;
    request(&app, "POST", &scan, stranger, batch.clone(), 404).await;
    request(
        &app,
        "POST",
        &scan,
        &owner,
        json!({"files":vec![json!({"relative_path":"a.mp4"});201]}),
        400,
    )
    .await;
    request(&app, "POST", &scan, &owner, batch, 200).await;
    let home = request(&app, "GET", "library/home", &owner, Value::Null, 200).await;
    let detail = format!(
        "library/items/{}",
        home["movies"][0]["id"].as_str().unwrap()
    );
    for path in ["library/home", &detail, "proxy/tmdb/search?q=Example"] {
        request(&app, "GET", path, "", Value::Null, 401).await;
    }
    request(&app, "GET", &detail, stranger, Value::Null, 404).await;
    let hidden = request(&app, "GET", "library/home", stranger, Value::Null, 200).await;
    assert_eq!(hidden["movies"], json!([]));
    request(&app, "DELETE", &source, &owner, Value::Null, 204).await;
    request(&app, "GET", &detail, &owner, Value::Null, 404).await;
}

#[tokio::test]
async fn upgrades_m1_database_and_enriches_only_the_owners_files_from_cache() {
    use sqlx::{SqlitePool, migrate::Migrator};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let url = format!("sqlite://{}?mode=rwc", path.display());
    let legacy = dir.path().join("legacy");
    std::fs::create_dir(&legacy).unwrap();
    std::fs::write(
        legacy.join("0001_init.sql"),
        include_str!("../../../migrations/0001_init.sql"),
    )
    .unwrap();
    let db = SqlitePool::connect(&url).await.unwrap();
    Migrator::new(legacy.as_path())
        .await
        .unwrap()
        .run(&db)
        .await
        .unwrap();
    let password = Uuid::new_v4().to_string();
    use argon2::{
        Argon2, PasswordHasher,
        password_hash::{SaltString, rand_core::OsRng},
    };
    let hash = Argon2::default()
        .hash_password(password.as_bytes(), &SaltString::generate(&mut OsRng))
        .unwrap()
        .to_string();
    sqlx::query("INSERT INTO users(id,username,password_hash) VALUES ('owner','legacy',?)")
        .bind(hash)
        .execute(&db)
        .await
        .unwrap();
    sqlx::raw_sql("INSERT INTO media_sources(id,user_id,name,protocol,host,root_path) VALUES ('src','owner','local','local','','/');
        INSERT INTO media_files(id,source_id,relative_path) VALUES ('existing','src','Example.2022.mp4');
        INSERT INTO playback_progress(user_id,item_id,position_sec,duration_sec,is_watched,revision)
        VALUES ('owner','existing',900,2700,0,7);").execute(&db).await.unwrap();
    db.close().await;

    let app = media_server::app(&url, &[4; 32]).await.unwrap();
    let auth = request(
        &app,
        "POST",
        "auth/login",
        "",
        json!({"username":"legacy","password":password}),
        200,
    )
    .await;
    let token = auth["access_token"].as_str().unwrap();
    let payload = json!({"files":[{"relative_path":"Example.2022.mp4"}]});
    request(
        &app,
        "POST",
        "sources/src/scan",
        token,
        payload.clone(),
        200,
    )
    .await;
    let home = request(&app, "GET", "library/home", token, Value::Null, 200).await;
    let movie = &home["continue_watching"][0];
    assert_eq!(movie["progress"]["revision"], 7);
    assert_eq!(movie["file_id"], "existing");
    assert_eq!(movie["metadata_source"], "filename");
    let db = SqlitePool::connect(&url).await.unwrap();
    let cache = json!([{"tmdb_id":77,"title":"Example","media_type":"movie","release_year":2022,"overview":"synopsis","poster_url":"https://image.tmdb.org/t/p/w500/art.jpg"}]);
    sqlx::query("INSERT INTO tmdb_cache(user_id,query,payload) VALUES ('owner','example',?)")
        .bind(cache.to_string())
        .execute(&db)
        .await
        .unwrap();
    let response = request(
        &app,
        "GET",
        "proxy/tmdb/search?q=Example",
        token,
        Value::Null,
        200,
    )
    .await;
    assert_eq!(response["cached"], true);
    assert_eq!(response["results"][0]["tmdb_id"], 77);
    let update = request(
        &app,
        "POST",
        "sources/src/scan",
        token,
        payload.clone(),
        200,
    )
    .await;
    assert_eq!(update["updated"], 1);
    let enriched = request(&app, "GET", "library/home", token, Value::Null, 200).await;
    let refreshed = &enriched["movies"][0];
    assert_eq!(refreshed["metadata_source"], "tmdb_cache");
    assert_eq!(refreshed["overview"], "synopsis");
    assert_eq!(refreshed["progress"], movie["progress"]);
    assert_eq!(refreshed["id"], movie["id"]);
    let (second, other_source) = library_fixture(&app).await;
    request(
        &app,
        "POST",
        &format!("{other_source}/scan"),
        &second,
        payload,
        200,
    )
    .await;
    let foreign = request(&app, "GET", "library/home", &second, Value::Null, 200).await;
    assert!(foreign["movies"][0]["poster_url"].is_null());
    assert!(
        sqlx::query("PRAGMA foreign_key_check")
            .fetch_all(&db)
            .await
            .unwrap()
            .is_empty()
    );
}

#[tokio::test]
async fn multiple_batches_and_latest_episode_after_replay() {
    let app = app().await;
    let (owner, source) = library_fixture(&app).await;
    let scan = format!("{source}/scan");
    let files: Vec<_> = (1..=200)
        .map(|n| json!({"relative_path":format!("Series.S01E{n:03}.mkv")}))
        .collect();
    let batch = json!({"files":files});
    let (a, b) = tokio::join!(
        request(&app, "POST", &scan, &owner, batch.clone(), 200),
        request(&app, "POST", &scan, &owner, batch, 200)
    );
    assert_eq!(
        a["added"].as_u64().unwrap() + b["added"].as_u64().unwrap(),
        200
    );
    assert_eq!(
        a["unchanged"].as_u64().unwrap() + b["unchanged"].as_u64().unwrap(),
        200
    );
    let mut writes = Vec::new();
    for n in [2, 3] {
        let path = format!("Series.S01E{n:03}.mkv");
        let entry = request(
            &app,
            "POST",
            &format!("{source}/files"),
            &owner,
            json!({"relative_path":path}),
            200,
        )
        .await;
        let url = format!("progress/{}", entry["id"].as_str().unwrap());
        let input = json!({"event_id":Uuid::new_v4(),"base_revision":0,"position_sec":100,"duration_sec":1200,"is_watched":false});
        request(&app, "PUT", &url, &owner, input.clone(), 200).await;
        writes.push((url, input));
    }
    let (url, mut event) = writes.remove(0);
    request(&app, "PUT", &url, &owner, event.clone(), 200).await;
    let home = request(&app, "GET", "library/home", &owner, Value::Null, 200).await;
    assert_eq!(home["tv_shows"].as_array().unwrap().len(), 1);
    assert_eq!(home["continue_watching"][0]["episode_number"], 3);
    event["event_id"] = json!(Uuid::new_v4());
    event["base_revision"] = json!(1);
    request(&app, "PUT", &url, &owner, event, 200).await;
    let home = request(&app, "GET", "library/home", &owner, Value::Null, 200).await;
    assert_eq!(home["continue_watching"][0]["episode_number"], 2);
}

#[tokio::test]
async fn websocket_requires_header_auth_before_upgrade() {
    let app = app().await;
    for path in ["ws/sync", "ws/sync?access_token=invalid"] {
        request(&app, "GET", path, "", Value::Null, 401).await;
    }
}
