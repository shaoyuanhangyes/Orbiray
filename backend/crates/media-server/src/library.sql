-- Pick one playable file per title for the home screen. A partial watch wins
-- over the first episode. Return every version and episode for the detail view.
WITH eligible AS (
    SELECT *, CASE WHEN NOT is_watched AND position_sec > 0 AND position_sec < duration_sec
                   THEN progress_at END AS resume_at
    FROM library_files
    WHERE user_id = ?1 AND (?2 IS NULL OR id = ?2)
), ranked AS (
    SELECT *, row_number() OVER (
        PARTITION BY id
        ORDER BY resume_at DESC, CASE WHEN resume_at IS NOT NULL THEN progress_order END DESC,
                 season_number, episode_number, relative_path
    ) AS choice, max(poster_path) OVER (PARTITION BY id) AS default_poster
    FROM eligible
), cards AS (
    SELECT *,
           row_number() OVER (ORDER BY resume_at DESC, progress_order DESC, id) AS resume_rank,
           row_number() OVER (ORDER BY added_at DESC, added_order DESC) AS recent_rank,
           row_number() OVER (PARTITION BY media_type ORDER BY title COLLATE NOCASE, id) AS category_rank
    FROM ranked
    WHERE choice = 1 OR ?2 IS NOT NULL
)
SELECT id AS "id!: String", file_id AS "file_id!: String", source_id AS "source_id!: String",
       relative_path AS "relative_path!: String", media_type AS "media_type!: String",
       title AS "title!: String", overview AS "overview?: String", release_year AS "release_year?: i64",
       original_title AS "original_title?: String", tmdb_id AS "tmdb_id?: i64",
       coalesce(poster_path, default_poster) AS "poster_path?: String", poster_url AS "poster_url?: String",
       updated_at AS "updated_at!: i64", resolution AS "resolution?: String", hdr_type AS "hdr_type?: String",
       video_codec AS "video_codec?: String", audio_codec AS "audio_codec?: String",
       metadata_source AS "metadata_source?: String", season_number AS "season_number?: i64",
       episode_number AS "episode_number?: i64", episode_title AS "episode_title?: String",
       episode_overview AS "episode_overview?: String", position_sec AS "position_sec?: f64",
       duration_sec AS "duration_sec?: f64", is_watched AS "is_watched?: bool",
       selected_audio_track AS "selected_audio_track?: i64", selected_sub_track AS "selected_sub_track?: i64",
       revision AS "revision?: i64", progress_at AS "progress_at?: i64",
       CASE WHEN resume_at IS NOT NULL THEN resume_rank END AS "resume_rank?: i64",
       recent_rank AS "recent_rank!: i64",category_rank AS "category_rank!: i64", choice AS "choice!: i64"
FROM cards
WHERE ?2 IS NOT NULL OR (resume_at IS NOT NULL AND resume_rank BETWEEN ?3 AND ?4)
   OR recent_rank BETWEEN ?3 AND ?4 OR category_rank BETWEEN ?3 AND ?4
ORDER BY season_number, episode_number, relative_path
