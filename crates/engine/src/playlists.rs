use chrono::Utc;
use polyhrome_db::rusqlite::{Connection, OptionalExtension};
use polyhrome_shared::{Playlist, Track};

use crate::library::track_from_row;
use crate::EngineError;

pub fn create_playlist(db: &Connection, name: &str) -> Result<Playlist, EngineError> {
    let id = uuid::Uuid::new_v4().to_string();
    let created_at = Utc::now().to_rfc3339();
    db.execute(
        "INSERT INTO playlists (id, name, is_favorites, is_smart, smart_query, created_at)
         VALUES (?1, ?2, 0, 0, NULL, ?3)",
        (&id, name, &created_at),
    )?;
    Ok(Playlist {
        id,
        name: name.to_string(),
        is_favorites: false,
        is_smart: false,
        smart_query: None,
        track_ids: Vec::new(),
        created_at,
    })
}

/// A smart playlist isn't a fixed track list — `smart_query` is a tag name, and its
/// contents are just "every track that currently has this tag", recomputed on every
/// read (see `smart_playlist_tracks`). Nothing is ever written to `playlist_tracks`
/// for these; that table stays exclusively for manual playlists.
#[allow(dead_code)]
pub fn create_smart_playlist(db: &Connection, name: &str, tag_name: &str) -> Result<Playlist, EngineError> {
    let id = uuid::Uuid::new_v4().to_string();
    let created_at = Utc::now().to_rfc3339();
    db.execute(
        "INSERT INTO playlists (id, name, is_favorites, is_smart, smart_query, created_at)
         VALUES (?1, ?2, 0, 1, ?3, ?4)",
        (&id, name, tag_name, &created_at),
    )?;
    Ok(Playlist {
        id,
        name: name.to_string(),
        is_favorites: false,
        is_smart: true,
        smart_query: Some(tag_name.to_string()),
        track_ids: Vec::new(),
        created_at,
    })
}

pub fn get_playlist(db: &Connection, id: &str) -> Result<Option<Playlist>, EngineError> {
    let playlist = db
        .query_row(
            "SELECT id, name, is_favorites, is_smart, smart_query, created_at
             FROM playlists WHERE id = ?1",
            [id],
            |row| {
                Ok(Playlist {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    is_favorites: row.get::<_, i64>(2)? != 0,
                    is_smart: row.get::<_, i64>(3)? != 0,
                    smart_query: row.get(4)?,
                    track_ids: Vec::new(),
                    created_at: row.get(5)?,
                })
            },
        )
        .optional()?;
    Ok(playlist)
}

/// Every track currently tagged `tag_name` — the live contents of a smart playlist.
fn smart_playlist_tracks(db: &Connection, tag_name: &str) -> Result<Vec<Track>, EngineError> {
    let mut stmt = db.prepare(
        "SELECT tracks.* FROM tracks
         JOIN track_tags ON track_tags.track_id = tracks.id
         JOIN tags ON tags.id = track_tags.tag_id
         WHERE tags.name = ?1
         ORDER BY tracks.added_at DESC",
    )?;
    let rows = stmt.query_map([tag_name], track_from_row)?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}

pub fn list_playlists(db: &Connection) -> Result<Vec<Playlist>, EngineError> {
    let mut stmt = db.prepare(
        "SELECT id, name, is_favorites, is_smart, smart_query, created_at
         FROM playlists ORDER BY created_at DESC",
    )?;
    let playlists = stmt.query_map([], |row| {
        Ok(Playlist {
            id: row.get(0)?,
            name: row.get(1)?,
            is_favorites: row.get::<_, i64>(2)? != 0,
            is_smart: row.get::<_, i64>(3)? != 0,
            smart_query: row.get(4)?,
            track_ids: Vec::new(),
            created_at: row.get(5)?,
        })
    })?;

    let mut out = Vec::new();
    for p in playlists {
        let mut playlist = p?;
        if playlist.is_smart {
            if let Some(tag) = &playlist.smart_query {
                playlist.track_ids = smart_playlist_tracks(db, tag)?.into_iter().map(|t| t.id).collect();
            }
            out.push(playlist);
            continue;
        }
        let mut ids_stmt = db.prepare(
            "SELECT track_id FROM playlist_tracks WHERE playlist_id = ?1 ORDER BY position",
        )?;
        let ids = ids_stmt
            .query_map([&playlist.id], |row| row.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        playlist.track_ids = ids;
        out.push(playlist);
    }
    Ok(out)
}

pub fn rename_playlist(db: &Connection, id: &str, name: &str) -> Result<(), EngineError> {
    db.execute("UPDATE playlists SET name = ?1 WHERE id = ?2", (name, id))?;
    Ok(())
}

pub fn delete_playlist(db: &Connection, id: &str) -> Result<(), EngineError> {
    db.execute("DELETE FROM playlists WHERE id = ?1", [id])?;
    Ok(())
}

pub fn add_track(db: &Connection, playlist_id: &str, track_id: &str) -> Result<(), EngineError> {
    let next_position: i64 = db.query_row(
        "SELECT COALESCE(MAX(position), -1) + 1 FROM playlist_tracks WHERE playlist_id = ?1",
        [playlist_id],
        |row| row.get(0),
    )?;
    db.execute(
        "INSERT INTO playlist_tracks (playlist_id, track_id, position)
         VALUES (?1, ?2, ?3)
         ON CONFLICT(playlist_id, track_id) DO NOTHING",
        (playlist_id, track_id, next_position),
    )?;
    Ok(())
}

pub fn remove_track(
    db: &Connection,
    playlist_id: &str,
    track_id: &str,
) -> Result<(), EngineError> {
    db.execute(
        "DELETE FROM playlist_tracks WHERE playlist_id = ?1 AND track_id = ?2",
        (playlist_id, track_id),
    )?;
    Ok(())
}

pub fn list_playlist_tracks(
    db: &Connection,
    playlist_id: &str,
) -> Result<Vec<polyhrome_shared::Track>, EngineError> {
    if let Some(playlist) = get_playlist(db, playlist_id)? {
        if playlist.is_smart {
            return match &playlist.smart_query {
                Some(tag) => smart_playlist_tracks(db, tag),
                None => Ok(Vec::new()),
            };
        }
    }
    let mut stmt = db.prepare(
        "SELECT tracks.* FROM tracks
         JOIN playlist_tracks ON playlist_tracks.track_id = tracks.id
         WHERE playlist_tracks.playlist_id = ?1
         ORDER BY playlist_tracks.position",
    )?;
    let rows = stmt.query_map([playlist_id], track_from_row)?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}
