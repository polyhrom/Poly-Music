use polyhrome_db::rusqlite::Connection;
use polyhrome_shared::Tag;

use crate::EngineError;

fn row_to_tag(row: &polyhrome_db::rusqlite::Row) -> polyhrome_db::rusqlite::Result<Tag> {
    Ok(Tag {
        id: row.get("id")?,
        name: row.get("name")?,
        color: row.get("color")?,
        pinned: row.get::<_, i64>("pinned")? != 0,
        is_auto: row.get::<_, i64>("is_auto")? != 0,
    })
}

pub fn list_tags(db: &Connection) -> Result<Vec<Tag>, EngineError> {
    let mut stmt = db.prepare("SELECT * FROM tags ORDER BY pinned DESC, name ASC")?;
    let rows = stmt.query_map([], row_to_tag)?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}

/// Finds a tag by (case-insensitive) name, creating it if it doesn't exist yet, and
/// links it to the track. Idempotent — tagging the same track twice with the same
/// name is a no-op the second time.
pub fn add_tag_to_track(db: &Connection, track_id: &str, tag_name: &str) -> Result<(), EngineError> {
    let tag_name = tag_name.trim();
    if tag_name.is_empty() {
        return Ok(());
    }

    let existing: Option<String> = db
        .query_row(
            "SELECT id FROM tags WHERE name = ?1 COLLATE NOCASE",
            [tag_name],
            |row| row.get(0),
        )
        .ok();

    let tag_id = match existing {
        Some(id) => id,
        None => {
            let id = uuid::Uuid::new_v4().to_string();
            db.execute(
                "INSERT INTO tags (id, name, color, pinned, is_auto) VALUES (?1, ?2, NULL, 0, 0)",
                (&id, tag_name),
            )?;
            id
        }
    };

    db.execute(
        "INSERT INTO track_tags (track_id, tag_id, is_auto) VALUES (?1, ?2, 0)
         ON CONFLICT(track_id, tag_id) DO NOTHING",
        (track_id, &tag_id),
    )?;
    Ok(())
}

/// Same as `add_tag_to_track`, but marks the tag (if newly created) and the
/// track-tag link as system-inferred (`is_auto`) rather than user-typed —
/// used by the scanner to tag tracks by their file's genre metadata without
/// the user having to type anything. A tag that already exists (whether it
/// started auto or manual) is reused as-is; only the link gets `is_auto`.
pub fn add_auto_tag_to_track(db: &Connection, track_id: &str, tag_name: &str) -> Result<(), EngineError> {
    let tag_name = tag_name.trim();
    if tag_name.is_empty() {
        return Ok(());
    }

    let existing: Option<String> = db
        .query_row(
            "SELECT id FROM tags WHERE name = ?1 COLLATE NOCASE",
            [tag_name],
            |row| row.get(0),
        )
        .ok();

    let tag_id = match existing {
        Some(id) => id,
        None => {
            let id = uuid::Uuid::new_v4().to_string();
            db.execute(
                "INSERT INTO tags (id, name, color, pinned, is_auto) VALUES (?1, ?2, NULL, 0, 1)",
                (&id, tag_name),
            )?;
            id
        }
    };

    db.execute(
        "INSERT INTO track_tags (track_id, tag_id, is_auto) VALUES (?1, ?2, 1)
         ON CONFLICT(track_id, tag_id) DO NOTHING",
        (track_id, &tag_id),
    )?;
    Ok(())
}

pub fn remove_tag_from_track(db: &Connection, track_id: &str, tag_id: &str) -> Result<(), EngineError> {
    db.execute(
        "DELETE FROM track_tags WHERE track_id = ?1 AND tag_id = ?2",
        (track_id, tag_id),
    )?;
    Ok(())
}

pub fn delete_tag(db: &Connection, tag_id: &str) -> Result<(), EngineError> {
    db.execute("DELETE FROM tags WHERE id = ?1", [tag_id])?;
    Ok(())
}

/// One query for every track's tags, grouped — avoids N+1 when listing the library.
pub fn tags_by_track(
    db: &Connection,
) -> Result<std::collections::HashMap<String, Vec<Tag>>, EngineError> {
    let mut stmt = db.prepare(
        "SELECT track_tags.track_id, tags.id, tags.name, tags.color, tags.pinned, tags.is_auto
         FROM track_tags JOIN tags ON tags.id = track_tags.tag_id",
    )?;
    let rows = stmt.query_map([], |row| {
        let track_id: String = row.get(0)?;
        let tag = Tag {
            id: row.get(1)?,
            name: row.get(2)?,
            color: row.get(3)?,
            pinned: row.get::<_, i64>(4)? != 0,
            is_auto: row.get::<_, i64>(5)? != 0,
        };
        Ok((track_id, tag))
    })?;

    let mut map: std::collections::HashMap<String, Vec<Tag>> = std::collections::HashMap::new();
    for row in rows {
        let (track_id, tag) = row?;
        map.entry(track_id).or_default().push(tag);
    }
    Ok(map)
}
