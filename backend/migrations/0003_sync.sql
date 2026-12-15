-- Per-account sequence numbers survive process restarts and reveal no activity
-- from other accounts. Keep identifiers only, never paths or media metadata.
CREATE TABLE sync_changes (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    cursor INTEGER NOT NULL CHECK(cursor > 0),
    kind TEXT NOT NULL CHECK(kind IN ('progress_changed','library_changed','source_deleted')),
    resource_id TEXT NOT NULL,
    revision INTEGER,
    PRIMARY KEY(user_id, cursor)
) WITHOUT ROWID;

CREATE TRIGGER trim_sync_changes AFTER INSERT ON sync_changes
BEGIN
    DELETE FROM sync_changes WHERE user_id = NEW.user_id AND cursor <= NEW.cursor - 256;
END;
