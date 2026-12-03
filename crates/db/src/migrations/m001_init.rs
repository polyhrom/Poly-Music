use rusqlite::Connection;

pub const ID: &str = "001_init";

pub fn up(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        r#"
        CREATE TABLE tracks (
            id            TEXT PRIMARY KEY,
            title         TEXT NOT NULL,
            artist        TEXT NOT NULL,
            album         TEXT,
            year          INTEGER,
            track_no      INTEGER,
            duration_sec  REAL NOT NULL,
            file_path     TEXT,
            file_hash     TEXT,
            codec         TEXT,
            bitrate_kbps  INTEGER,
            cover_path    TEXT,
            added_at      TEXT NOT NULL,
            provider_id   TEXT,
            external_id   TEXT,
            source_url    TEXT
        );

        CREATE TABLE tags (
            id      TEXT PRIMARY KEY,
            name    TEXT NOT NULL UNIQUE,
            color   TEXT,
            pinned  INTEGER NOT NULL DEFAULT 0,
            is_auto INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE track_tags (
            track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
            tag_id   TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
            is_auto  INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (track_id, tag_id)
        );

        CREATE TABLE playlists (
            id           TEXT PRIMARY KEY,
            name         TEXT NOT NULL,
            is_favorites INTEGER NOT NULL DEFAULT 0,
            is_smart     INTEGER NOT NULL DEFAULT 0,
            smart_query  TEXT,
            created_at   TEXT NOT NULL
        );

        CREATE TABLE playlist_tracks (
            playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
            track_id    TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
            position    INTEGER NOT NULL,
            PRIMARY KEY (playlist_id, track_id)
        );

        CREATE TABLE play_events (
            id           INTEGER PRIMARY KEY AUTOINCREMENT,
            type         TEXT NOT NULL,
            track_id     TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
            position_sec REAL,
            at_iso       TEXT NOT NULL,
            session_id   TEXT NOT NULL,
            device_id    TEXT NOT NULL
        );

        CREATE TABLE settings (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE VIRTUAL TABLE tracks_fts USING fts5(
            title, artist, album, content='tracks', content_rowid='rowid'
        );

        CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
            INSERT INTO tracks_fts(rowid, title, artist, album)
            VALUES (new.rowid, new.title, new.artist, new.album);
        END;

        CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
            INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album)
            VALUES ('delete', old.rowid, old.title, old.artist, old.album);
        END;

        CREATE TRIGGER tracks_au AFTER UPDATE ON tracks BEGIN
            INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album)
            VALUES ('delete', old.rowid, old.title, old.artist, old.album);
            INSERT INTO tracks_fts(rowid, title, artist, album)
            VALUES (new.rowid, new.title, new.artist, new.album);
        END;
        "#,
    )
}
