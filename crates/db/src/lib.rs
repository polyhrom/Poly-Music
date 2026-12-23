mod migrations;

use std::path::Path;

use chrono::Utc;
use rusqlite::Connection;

pub use rusqlite;

#[derive(thiserror::Error, Debug)]
pub enum DbError {
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
}

pub fn open_database(path: &Path) -> Result<Connection, DbError> {
    let db = Connection::open(path)?;
    db.pragma_update(None, "busy_timeout", 5000)?;
    db.pragma_update(None, "journal_mode", "WAL")?;
    db.pragma_update(None, "foreign_keys", "ON")?;
    run_migrations(&db)?;
    Ok(db)
}

pub fn run_migrations(db: &Connection) -> Result<(), DbError> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS _migrations (
            id TEXT PRIMARY KEY,
            applied_at TEXT NOT NULL
        )",
    )?;

    for migration in migrations::MIGRATIONS {
        let already_applied: bool = db.query_row(
            "SELECT EXISTS(SELECT 1 FROM _migrations WHERE id = ?1)",
            [migration.id],
            |row| row.get(0),
        )?;
        if already_applied {
            continue;
        }

        db.execute("BEGIN", [])?;
        let result = (migration.up)(db).and_then(|_| {
            db.execute(
                "INSERT INTO _migrations (id, applied_at) VALUES (?1, ?2)",
                (migration.id, Utc::now().to_rfc3339()),
            )
        });
        match result {
            Ok(_) => {
                db.execute("COMMIT", [])?;
            }
            Err(e) => {
                db.execute("ROLLBACK", [])?;
                return Err(e.into());
            }
        }
    }

    Ok(())
}
