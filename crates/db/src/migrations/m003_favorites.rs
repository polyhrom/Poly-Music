use rusqlite::Connection;

pub const ID: &str = "003_favorites";

pub fn up(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        r#"
        CREATE TABLE favorites (
            id           TEXT PRIMARY KEY,
            provider_id  TEXT NOT NULL,
            external_id  TEXT NOT NULL,
            title        TEXT NOT NULL,
            artist       TEXT,
            duration_sec REAL,
            added_at     TEXT NOT NULL,
            UNIQUE(provider_id, external_id)
        );
        "#,
    )
}
