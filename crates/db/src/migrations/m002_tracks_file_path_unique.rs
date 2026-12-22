use rusqlite::Connection;

pub const ID: &str = "002_tracks_file_path_unique";

pub fn up(db: &Connection) -> rusqlite::Result<()> {
    // SQLite treats NULL as distinct in a UNIQUE index, so rows with no file_path
    // (e.g. future provider-only tracks) are unaffected — only real paths dedupe.
    db.execute_batch("CREATE UNIQUE INDEX tracks_file_path_unique ON tracks(file_path);")
}
