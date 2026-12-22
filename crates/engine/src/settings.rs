use polyhrome_db::rusqlite::{Connection, OptionalExtension};

use crate::EngineError;

pub fn get_setting(db: &Connection, key: &str) -> Result<Option<String>, EngineError> {
    let value = db
        .query_row("SELECT value FROM settings WHERE key = ?1", [key], |row| {
            row.get(0)
        })
        .optional()?;
    Ok(value)
}

pub fn set_setting(db: &Connection, key: &str, value: &str) -> Result<(), EngineError> {
    db.execute(
        "INSERT INTO settings (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        (key, value),
    )?;
    Ok(())
}
