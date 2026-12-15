//! SQLite is the replay log. Broadcast only wakes connected sessions after commit.
use crate::{Api, App, INVALID, auth::Claims};
use axum::{
    extract::{
        Query, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    response::Response,
};
use serde::{Deserialize, Serialize};
use sqlx::{SqliteConnection, SqlitePool};
use tokio::{
    sync::broadcast,
    time::{Duration, timeout},
};

#[derive(Deserialize)]
pub struct Subscribe {
    since: Option<i64>,
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Notice {
    Ready {
        cursor: i64,
    },
    Reset {
        cursor: i64,
    },
    ProgressChanged {
        cursor: i64,
        item_id: String,
        revision: i64,
    },
    LibraryChanged {
        cursor: i64,
        source_id: String,
    },
    SourceDeleted {
        cursor: i64,
        source_id: String,
    },
}

pub(super) enum Change<'a> {
    Progress(&'a str, i64),
    Library(&'a str),
    Delete(&'a str),
}

// Call within the same write transaction as the change that this notice describes.
pub(super) async fn record(conn: &mut SqliteConnection, uid: &str, change: Change<'_>) -> Api<()> {
    let (kind, resource, revision) = match change {
        Change::Progress(item, revision) => ("progress_changed", item, Some(revision)),
        Change::Library(source) => ("library_changed", source, None),
        Change::Delete(source) => ("source_deleted", source, None),
    };
    sqlx::query!(
        "INSERT INTO sync_changes(user_id,cursor,kind,resource_id,revision)
         SELECT ?, coalesce(max(cursor),0)+1, ?, ?, ? FROM sync_changes WHERE user_id=?",
        uid,
        kind,
        resource,
        revision,
        uid
    )
    .execute(conn)
    .await?;
    Ok(())
}

// Take one consistent snapshot. Dropped wakeups and reconnects use the same
// path, so cursor advancement never depends on delivery order in broadcast.
async fn changes(db: &SqlitePool, uid: &str, since: Option<i64>) -> Api<(i64, Vec<Notice>)> {
    let mut tx = db.begin().await?;
    let tip = sqlx::query_scalar!(
        r#"SELECT coalesce(max(cursor),0) AS "tip!: i64" FROM sync_changes WHERE user_id=?"#,
        uid
    )
    .fetch_one(&mut *tx)
    .await?;
    let mut events = vec![];
    if let Some(last) = since {
        if last > tip || tip - last > 256 {
            events.push(Notice::Reset { cursor: tip });
        } else if last < tip {
            let rows = sqlx::query!(
                "SELECT cursor,kind,resource_id,revision FROM sync_changes
                 WHERE user_id=? AND cursor>? ORDER BY cursor",
                uid,
                last
            )
            .fetch_all(&mut *tx)
            .await?;
            for row in rows {
                let cursor = row.cursor;
                let id = row.resource_id;
                events.push(match row.kind.as_str() {
                    "progress_changed" => Notice::ProgressChanged {
                        cursor,
                        item_id: id,
                        revision: row.revision.ok_or(crate::INTERNAL)?,
                    },
                    "library_changed" => Notice::LibraryChanged {
                        cursor,
                        source_id: id,
                    },
                    "source_deleted" => Notice::SourceDeleted {
                        cursor,
                        source_id: id,
                    },
                    _ => return Err(crate::INTERNAL),
                });
            }
        }
    }
    tx.commit().await?;
    Ok((tip, events))
}

pub async fn subscribe(
    State(app): State<App>,
    claims: Claims,
    Query(input): Query<Subscribe>,
    ws: WebSocketUpgrade,
) -> Api<Response> {
    if input.since.is_some_and(|n| n < 0) {
        return Err(INVALID);
    }
    let wake = app.wake.subscribe();
    let ttl = claims
        .exp
        .saturating_sub(jsonwebtoken::get_current_timestamp());
    Ok(ws
        .max_message_size(4096)
        .max_frame_size(4096)
        .on_upgrade(move |mut socket| async move {
            let session = serve(&mut socket, app.db, &claims.sub, input.since, wake);
            let _ = timeout(Duration::from_secs(ttl), session).await;
            let _ = timeout(Duration::from_secs(1), socket.send(Message::Close(None))).await;
        }))
}

async fn send(socket: &mut WebSocket, event: Notice) -> Result<(), ()> {
    let text = serde_json::to_string(&event).map_err(|_| ())?;
    timeout(
        Duration::from_secs(5),
        socket.send(Message::Text(text.into())),
    )
    .await
    .map_err(|_| ())?
    .map_err(|_| ())
}

async fn serve(
    socket: &mut WebSocket,
    db: SqlitePool,
    uid: &str,
    mut since: Option<i64>,
    mut wake: broadcast::Receiver<String>,
) -> Result<(), ()> {
    let mut opening = true;
    loop {
        let (tip, events) = changes(&db, uid, since).await.map_err(|_| ())?;
        for event in events {
            send(socket, event).await?
        }
        if opening {
            send(socket, Notice::Ready { cursor: tip }).await?;
            opening = false;
        }
        since = Some(tip);
        // Ignore unrelated broadcasts without extending the recovery deadline.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        loop {
            tokio::select! {
                msg = socket.recv() => match msg {
                    Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                    _ => return Ok(())
                },
                change = wake.recv() => match change {
                    Ok(account) if account != uid => continue,
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                    _ => break
                },
                // Recover a commit whose HTTP task was cancelled just before notification.
                _ = tokio::time::sleep_until(deadline) => break,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn cursor_scope_retention_and_rollback() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::migrate!("../../migrations").run(&db).await.unwrap();
        sqlx::raw_sql(
            "INSERT INTO users(id,username,password_hash) VALUES ('a','a','x'),('b','b','x')",
        )
        .execute(&db)
        .await
        .unwrap();

        let mut tx = db.begin().await.unwrap();
        record(&mut tx, "a", Change::Delete("cancelled"))
            .await
            .unwrap();
        tx.rollback().await.unwrap();
        assert_eq!(changes(&db, "a", Some(0)).await.unwrap(), (0, vec![]));

        let mut tx = db.begin().await.unwrap();
        record(&mut tx, "b", Change::Library("other"))
            .await
            .unwrap();
        for rev in 1..=257 {
            record(&mut tx, "a", Change::Progress("file", rev))
                .await
                .unwrap();
        }
        tx.commit().await.unwrap();
        let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM sync_changes WHERE user_id='a'")
            .fetch_one(&db)
            .await
            .unwrap();
        assert_eq!(count, 256);
        assert_eq!(
            changes(&db, "b", Some(0)).await.unwrap(),
            (
                1,
                vec![Notice::LibraryChanged {
                    cursor: 1,
                    source_id: "other".into()
                }]
            )
        );
        assert_eq!(changes(&db, "a", None).await.unwrap(), (257, vec![]));
        for cursor in [0, 258] {
            assert_eq!(
                changes(&db, "a", Some(cursor)).await.unwrap(),
                (257, vec![Notice::Reset { cursor: 257 }])
            );
        }
        let (tip, items) = changes(&db, "a", Some(1)).await.unwrap();
        assert_eq!(tip, 257);
        assert_eq!(items.len(), 256);
        assert_eq!(
            items[0],
            Notice::ProgressChanged {
                cursor: 2,
                item_id: "file".into(),
                revision: 2
            }
        );
        assert_eq!(
            items[255],
            Notice::ProgressChanged {
                cursor: 257,
                item_id: "file".into(),
                revision: 257
            }
        );
    }
}
