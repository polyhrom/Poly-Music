use rusqlite::Connection;

pub const ID: &str = "005_favorites_thumbnail";

pub fn up(db: &Connection) -> rusqlite::Result<()> {
    // NULL for favorites added before this migration — the UI just shows no cover for
    // those rather than re-fetching anything (favorites don't get re-searched).
    db.execute_batch("ALTER TABLE favorites ADD COLUMN thumbnail_url TEXT;")
}
