use rusqlite::Connection;

pub const ID: &str = "004_track_gain";

pub fn up(db: &Connection) -> rusqlite::Result<()> {
    // NULL = not analyzed yet (v1 normalization is opt-in per track, see
    // Engine::analyze_track_gain — no auto-run on download/scan to keep those fast).
    db.execute_batch("ALTER TABLE tracks ADD COLUMN gain_db REAL;")
}
