-- Keep M1 file IDs and their progress when a file first joins the library.
ALTER TABLE media_files ADD COLUMN lookup_key TEXT;
ALTER TABLE media_files ADD COLUMN scan_hash BLOB;
ALTER TABLE media_files ADD COLUMN poster_path TEXT;
ALTER TABLE media_files ADD COLUMN scanned_at INTEGER;
ALTER TABLE media_files ADD COLUMN metadata_source TEXT;
ALTER TABLE media_items ADD COLUMN library_key TEXT;
ALTER TABLE media_items ADD COLUMN added_at INTEGER;
CREATE UNIQUE INDEX library_identity ON media_items(source_id, library_key);
CREATE INDEX movie_files ON media_files(movie_id);
CREATE INDEX episode_files ON media_files(episode_id);

CREATE TABLE tmdb_cache (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    query TEXT NOT NULL,
    payload TEXT NOT NULL,
    fetched_at INTEGER NOT NULL DEFAULT (unixepoch()),
    PRIMARY KEY(user_id, query)
);

-- Whole-second timestamps are part of the public API. Use a monotonic tie-breaker
-- for two devices writing different items during the same second.
ALTER TABLE playback_progress ADD COLUMN change_order INTEGER NOT NULL DEFAULT 0;
CREATE INDEX user_change_order ON playback_progress(user_id, change_order DESC);
CREATE TRIGGER order_new_progress AFTER INSERT ON playback_progress BEGIN
  UPDATE playback_progress SET change_order = (
    SELECT coalesce(max(change_order),0)+1 FROM playback_progress WHERE user_id=NEW.user_id
  ) WHERE user_id=NEW.user_id AND item_id=NEW.item_id;
END;
CREATE TRIGGER order_updated_progress AFTER UPDATE OF revision ON playback_progress BEGIN
  UPDATE playback_progress SET change_order = (
    SELECT coalesce(max(change_order),0)+1 FROM playback_progress WHERE user_id=NEW.user_id
  ) WHERE user_id=NEW.user_id AND item_id=NEW.item_id;
END;

CREATE VIEW library_files AS
SELECT s.user_id, i.id, f.id AS file_id, f.source_id, f.relative_path,
       i.media_type, i.title, i.original_title, i.release_year, i.overview, i.tmdb_id,
       i.poster_url, f.poster_path, i.rowid AS added_order, i.added_at, i.updated_at,
       f.resolution, f.hdr_type, f.video_codec, f.audio_codec, f.metadata_source,
       e.season_number, e.episode_number, e.title AS episode_title, e.overview AS episode_overview,
       p.position_sec, p.duration_sec, p.is_watched, p.selected_audio_track, p.selected_sub_track,
       p.revision, p.updated_at AS progress_at, p.change_order AS progress_order
FROM media_files f
JOIN media_sources s ON s.id = f.source_id
LEFT JOIN tv_episodes e ON e.id = f.episode_id
JOIN media_items i ON i.id = coalesce(f.movie_id,e.show_id) AND i.source_id = s.id
LEFT JOIN playback_progress p ON p.item_id = f.id AND p.user_id = s.user_id;


