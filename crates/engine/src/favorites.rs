use chrono::Utc;
use polyhrome_db::rusqlite::Connection;
use polyhrome_shared::SearchCandidate;
use serde::{Deserialize, Serialize};

use crate::EngineError;

/// A liked track that hasn't necessarily been downloaded to the library — just enough
/// to re-preview or download it later. Real Track rows are for actual local files.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FavoriteEntry {
    pub provider_id: String,
    pub external_id: String,
    pub title: String,
    pub artist: Option<String>,
    pub duration_sec: Option<f64>,
    /// Captured from the `SearchCandidate` at the moment it was favorited — favorites
    /// aren't re-searched later, so this is the only chance to keep a cover around.
    /// `serde(default)` so older backup JSON files (from before this field existed)
    /// still import fine.
    #[serde(default)]
    pub thumbnail_url: Option<String>,
}

impl FavoriteEntry {
    pub fn to_candidate(&self) -> SearchCandidate {
        SearchCandidate {
            external_id: self.external_id.clone(),
            provider_id: self.provider_id.clone(),
            title: self.title.clone(),
            artist: self.artist.clone(),
            duration_sec: self.duration_sec,
            channel_or_uploader: self.artist.clone(),
            is_live: false,
            thumbnail_url: self.thumbnail_url.clone(),
            bitrate_kbps: None,
            codec: None,
            description: None,
        }
    }
}

pub fn add_favorite(db: &Connection, candidate: &SearchCandidate) -> Result<(), EngineError> {
    db.execute(
        "INSERT INTO favorites
            (id, provider_id, external_id, title, artist, duration_sec, added_at, thumbnail_url)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(provider_id, external_id) DO NOTHING",
        (
            uuid::Uuid::new_v4().to_string(),
            &candidate.provider_id,
            &candidate.external_id,
            &candidate.title,
            &candidate.artist,
            candidate.duration_sec,
            Utc::now().to_rfc3339(),
            &candidate.thumbnail_url,
        ),
    )?;
    Ok(())
}

pub fn remove_favorite(
    db: &Connection,
    provider_id: &str,
    external_id: &str,
) -> Result<(), EngineError> {
    db.execute(
        "DELETE FROM favorites WHERE provider_id = ?1 AND external_id = ?2",
        (provider_id, external_id),
    )?;
    Ok(())
}

pub fn list_favorites(db: &Connection) -> Result<Vec<FavoriteEntry>, EngineError> {
    let mut stmt = db.prepare(
        "SELECT provider_id, external_id, title, artist, duration_sec, thumbnail_url
         FROM favorites ORDER BY added_at DESC",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok(FavoriteEntry {
            provider_id: row.get(0)?,
            external_id: row.get(1)?,
            title: row.get(2)?,
            artist: row.get(3)?,
            duration_sec: row.get(4)?,
            thumbnail_url: row.get(5)?,
        })
    })?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}
