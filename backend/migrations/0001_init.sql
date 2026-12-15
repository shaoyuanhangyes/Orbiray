CREATE TABLE users (
    id TEXT PRIMARY KEY NOT NULL,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE refresh_tokens (
    token_hash BLOB PRIMARY KEY NOT NULL,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL
);
CREATE INDEX refresh_expiry ON refresh_tokens(expires_at);

-- Clients keep credentials and local bookmarks in their own secure store.
CREATE TABLE media_sources (
    id TEXT PRIMARY KEY NOT NULL,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    protocol TEXT NOT NULL CHECK(protocol IN ('local','smb','webdav','emby','jellyfin','plex')),
    host TEXT NOT NULL,
    port INTEGER CHECK(port BETWEEN 1 AND 65535),
    root_path TEXT NOT NULL,
    created_at INTEGER NOT NULL DEFAULT (unixepoch())
);
CREATE INDEX user_sources ON media_sources(user_id, created_at);

CREATE TABLE media_items (
    id TEXT PRIMARY KEY NOT NULL,
    source_id TEXT NOT NULL REFERENCES media_sources(id) ON DELETE CASCADE,
    media_type TEXT NOT NULL CHECK(media_type IN ('movie','tv_show')),
    tmdb_id INTEGER,
    title TEXT NOT NULL,
    original_title TEXT,
    overview TEXT,
    release_year INTEGER,
    poster_url TEXT,
    backdrop_url TEXT,
    rating REAL,
    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);
CREATE INDEX source_items ON media_items(source_id, updated_at DESC);

CREATE TABLE tv_episodes (
    id TEXT PRIMARY KEY NOT NULL,
    show_id TEXT NOT NULL REFERENCES media_items(id) ON DELETE CASCADE,
    season_number INTEGER NOT NULL,
    episode_number INTEGER NOT NULL,
    title TEXT,
    overview TEXT,
    still_url TEXT,
    UNIQUE(show_id, season_number, episode_number)
);

-- Files have stable playback IDs before any match with a movie or episode.
CREATE TABLE media_files (
    id TEXT PRIMARY KEY NOT NULL,
    source_id TEXT NOT NULL REFERENCES media_sources(id) ON DELETE CASCADE,
    relative_path TEXT NOT NULL,
    movie_id TEXT REFERENCES media_items(id) ON DELETE SET NULL,
    episode_id TEXT REFERENCES tv_episodes(id) ON DELETE SET NULL,
    video_codec TEXT,
    audio_codec TEXT,
    hdr_type TEXT,
    resolution TEXT,
    duration_sec REAL,
    CHECK(movie_id IS NULL OR episode_id IS NULL),
    UNIQUE(source_id, relative_path)
);

CREATE TABLE playback_progress (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    item_id TEXT NOT NULL REFERENCES media_files(id) ON DELETE CASCADE,
    position_sec REAL NOT NULL CHECK(position_sec >= 0),
    duration_sec REAL NOT NULL CHECK(duration_sec >= position_sec),
    is_watched BOOLEAN NOT NULL,
    selected_audio_track INTEGER,
    selected_sub_track INTEGER,
    revision INTEGER NOT NULL CHECK(revision > 0),
    updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
    PRIMARY KEY(user_id, item_id)
);
CREATE INDEX recently_played ON playback_progress(user_id, updated_at DESC);

CREATE TABLE progress_events (
    user_id TEXT NOT NULL,
    item_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    PRIMARY KEY(user_id, item_id, event_id),
    FOREIGN KEY(user_id, item_id) REFERENCES playback_progress(user_id, item_id) ON DELETE CASCADE
);
