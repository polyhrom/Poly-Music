use chrono::Utc;
use polyhrome_db::rusqlite::{Connection, Row};
use polyhrome_shared::{Track, TrackSourceRef};
use serde::Serialize;

use crate::EngineError;

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct HealthStatus {
    pub status: &'static str,
    pub track_count: i64,
    pub time: String,
}

pub fn health(db: &Connection) -> Result<HealthStatus, EngineError> {
    let track_count: i64 = db.query_row("SELECT COUNT(*) FROM tracks", [], |row| row.get(0))?;
    Ok(HealthStatus {
        status: "ok",
        track_count,
        time: Utc::now().to_rfc3339(),
    })
}

pub(crate) fn track_from_row(row: &Row) -> polyhrome_db::rusqlite::Result<Track> {
    let provider_id: Option<String> = row.get("provider_id")?;
    let external_id: Option<String> = row.get("external_id")?;
    let source = match (provider_id, external_id) {
        (Some(provider_id), Some(external_id)) => Some(TrackSourceRef {
            provider_id,
            external_id,
            url: row.get("source_url")?,
        }),
        _ => None,
    };

    let file_path: Option<String> = row.get("file_path")?;
    let file_size_bytes = file_path
        .as_ref()
        .and_then(|p| std::fs::metadata(p).ok())
        .map(|m| m.len());

    Ok(Track {
        id: row.get("id")?,
        title: row.get("title")?,
        artist: row.get("artist")?,
        album: row.get("album")?,
        year: row.get("year")?,
        track_no: row.get("track_no")?,
        duration_sec: row.get("duration_sec")?,
        file_path,
        file_hash: row.get("file_hash")?,
        codec: row.get("codec")?,
        bitrate_kbps: row.get("bitrate_kbps")?,
        cover_path: row.get("cover_path")?,
        added_at: row.get("added_at")?,
        source,
        tags: Vec::new(),
        file_size_bytes,
        gain_db: row.get("gain_db")?,
    })
}

pub fn set_gain_db(db: &Connection, track_id: &str, gain_db: f64) -> Result<(), EngineError> {
    db.execute("UPDATE tracks SET gain_db = ?1 WHERE id = ?2", (gain_db, track_id))?;
    Ok(())
}

pub fn clear_gain_db(db: &Connection, track_id: &str) -> Result<(), EngineError> {
    db.execute("UPDATE tracks SET gain_db = NULL WHERE id = ?1", (track_id,))?;
    Ok(())
}

pub fn list_tracks(db: &Connection) -> Result<Vec<Track>, EngineError> {
    let mut stmt = db.prepare("SELECT * FROM tracks ORDER BY added_at DESC")?;
    let rows = stmt.query_map([], track_from_row)?;

    let mut tracks = Vec::new();
    for row in rows {
        tracks.push(row?);
    }
    Ok(tracks)
}

pub fn get_track(db: &Connection, id: &str) -> Result<Option<Track>, EngineError> {
    use polyhrome_db::rusqlite::OptionalExtension;
    let track = db
        .query_row("SELECT * FROM tracks WHERE id = ?1", [id], track_from_row)
        .optional()?;
    Ok(track)
}

pub fn delete_track(db: &Connection, id: &str) -> Result<(), EngineError> {
    db.execute("DELETE FROM tracks WHERE id = ?1", [id])?;
    Ok(())
}
