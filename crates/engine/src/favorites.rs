use chrono::{DateTime, Duration, SecondsFormat, Utc};
use polyhrome_db::rusqlite::{Connection, OptionalExtension};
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

/// Anchor reserved at the start of a multi-batch favorite import so every
/// flushed batch receives strictly descending `added_at` timestamps in source
/// order (`index 0` = newest / top of Favorites, `index N-1` = oldest / bottom
/// of this import, still strictly newer than all pre-existing favorites).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FavoriteBatchAnchor {
    top_utc: DateTime<Utc>,
}

impl FavoriteBatchAnchor {
    /// Timestamp assigned to source position `index` (`0` = newest / top).
    pub fn timestamp_for(&self, index: usize) -> DateTime<Utc> {
        self.top_utc - Duration::microseconds(index as i64)
    }
}

/// Fixed-width UTC RFC3339 with nanosecond precision (`+00:00`), so SQLite
/// `ORDER BY added_at DESC` matches exact chronological order with zero
/// variable-width or sub-millisecond tie ambiguity.
fn format_timestamp(ts: DateTime<Utc>) -> String {
    ts.to_rfc3339_opts(SecondsFormat::Nanos, false)
}

/// Returns a UTC timestamp strictly greater (both chronologically and
/// lexicographically in SQLite `ORDER BY added_at DESC`) than every existing
/// `added_at` value in `favorites`, and at least `Utc::now()`.
fn next_base_timestamp(db: &Connection) -> Result<DateTime<Utc>, EngineError> {
    let max_raw: Option<String> = db
        .query_row("SELECT MAX(added_at) FROM favorites", [], |row| row.get(0))
        .optional()?
        .flatten();
    let mut base = Utc::now();
    if let Some(raw) = max_raw {
        if let Ok(parsed) = DateTime::parse_from_rfc3339(&raw) {
            let existing = parsed.with_timezone(&Utc);
            let min_next = existing + Duration::microseconds(1);
            if base < min_next {
                base = min_next;
            }
        }
        // Safeguard against legacy strings ending in `Z` (ASCII 90 > '.' ASCII 46)
        // within the exact same second: advance past that whole second if needed.
        if format_timestamp(base) <= raw {
            base += Duration::seconds(1);
        }
    }
    Ok(base)
}

pub fn add_favorite_at(
    db: &Connection,
    candidate: &SearchCandidate,
    added_at: DateTime<Utc>,
) -> Result<(), EngineError> {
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
            format_timestamp(added_at),
            &candidate.thumbnail_url,
        ),
    )?;
    Ok(())
}

pub fn add_favorite(db: &Connection, candidate: &SearchCandidate) -> Result<(), EngineError> {
    let ts = next_base_timestamp(db)?;
    add_favorite_at(db, candidate, ts)
}

/// Reserves a strictly descending timestamp window for `total_items` tracks
/// (`index 0` gets `floor + (total_items - 1) µs`; `index total_items - 1`
/// gets `floor`, which is still strictly newer than all pre-existing favorites).
pub fn reserve_favorite_batch(
    db: &Connection,
    total_items: usize,
) -> Result<FavoriteBatchAnchor, EngineError> {
    let floor = next_base_timestamp(db)?;
    let span_us = total_items.saturating_sub(1) as i64;
    Ok(FavoriteBatchAnchor {
        top_utc: floor + Duration::microseconds(span_us),
    })
}

pub fn add_favorite_at_slot(
    db: &Connection,
    candidate: &SearchCandidate,
    anchor: FavoriteBatchAnchor,
    index: usize,
) -> Result<(), EngineError> {
    add_favorite_at(db, candidate, anchor.timestamp_for(index))
}

/// Inserts `candidates` preserving their display order (`candidates[0]` at the
/// top / newest of Favorites, `candidates[N-1]` at the bottom of this batch),
/// with strictly monotonic descending `added_at` timestamps above all
/// pre-existing favorites.
pub fn add_favorites_ordered(
    db: &Connection,
    candidates: &[SearchCandidate],
) -> Result<(), EngineError> {
    if candidates.is_empty() {
        return Ok(());
    }
    let anchor = reserve_favorite_batch(db, candidates.len())?;
    for (idx, candidate) in candidates.iter().enumerate() {
        add_favorite_at_slot(db, candidate, anchor, idx)?;
    }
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
         FROM favorites ORDER BY added_at DESC, rowid DESC",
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

#[cfg(test)]
mod tests {
    use super::*;
    use polyhrome_db::run_migrations;

    fn open_mem_db() -> Connection {
        let db = Connection::open_in_memory().expect("in-memory sqlite");
        run_migrations(&db).expect("migrations");
        db
    }

    fn cand(id: &str, title: &str) -> SearchCandidate {
        SearchCandidate {
            external_id: id.to_string(),
            provider_id: "youtube".to_string(),
            title: title.to_string(),
            artist: Some("Artist".to_string()),
            duration_sec: Some(180.0),
            channel_or_uploader: None,
            is_live: false,
            thumbnail_url: None,
            bitrate_kbps: None,
            codec: None,
            description: None,
        }
    }

    #[test]
    fn ordered_batch_preserves_newest_first_order_without_inverting() {
        let db = open_mem_db();
        let existing = cand("old_existing", "Existing Before Import");
        add_favorite(&db, &existing).unwrap();

        let imported = vec![
            cand("t_newest", "Newest Track"),
            cand("t_middle", "Middle Track"),
            cand("t_oldest", "Oldest Track"),
        ];
        add_favorites_ordered(&db, &imported).unwrap();

        let ids: Vec<String> = list_favorites(&db)
            .unwrap()
            .into_iter()
            .map(|f| f.external_id)
            .collect();
        assert_eq!(ids, vec!["t_newest", "t_middle", "t_oldest", "old_existing"]);
    }

    #[test]
    fn streaming_multi_batch_import_preserves_order_across_batches_and_gaps() {
        let db = open_mem_db();
        add_favorite(&db, &cand("pre_existing", "Pre Existing")).unwrap();

        let total = 50usize;
        let anchor = reserve_favorite_batch(&db, total).unwrap();

        // Batch 1 (newest 20 tracks), skipping index 2 as "not found"
        for idx in 0..20 {
            if idx == 2 {
                continue;
            }
            add_favorite_at_slot(&db, &cand(&format!("y_{idx}"), &format!("Track {idx}")), anchor, idx)
                .unwrap();
        }
        // Simulate a manual like happening AFTER batch 1 while import is still running
        add_favorite(&db, &cand("manual_during", "Manual Like During Import")).unwrap();

        // Batch 2 (middle 20 tracks) and Batch 3 (oldest 10 tracks)
        for idx in 20..40 {
            add_favorite_at_slot(&db, &cand(&format!("y_{idx}"), &format!("Track {idx}")), anchor, idx)
                .unwrap();
        }
        for idx in 40..50 {
            add_favorite_at_slot(&db, &cand(&format!("y_{idx}"), &format!("Track {idx}")), anchor, idx)
                .unwrap();
        }

        let ids: Vec<String> = list_favorites(&db)
            .unwrap()
            .into_iter()
            .map(|f| f.external_id)
            .collect();

        let mut expected = vec!["manual_during".to_string()];
        for idx in 0..50 {
            if idx == 2 {
                continue;
            }
            expected.push(format!("y_{idx}"));
        }
        expected.push("pre_existing".to_string());
        assert_eq!(ids, expected);
    }

    #[test]
    fn tight_loop_single_likes_and_legacy_z_timestamps_sort_deterministically() {
        let db = open_mem_db();
        // Insert a legacy row with a 'Z' suffix right at the current second
        let legacy_z = Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string();
        db.execute(
            "INSERT INTO favorites (id, provider_id, external_id, title, artist, duration_sec, added_at, thumbnail_url)
             VALUES ('legacy-1', 'youtube', 'legacy_z', 'Legacy Z', 'Artist', 100.0, ?1, NULL)",
            [&legacy_z],
        )
        .unwrap();

        // Tight-loop single likes (newest last -> C, B, A on display)
        add_favorite(&db, &cand("a", "A")).unwrap();
        add_favorite(&db, &cand("b", "B")).unwrap();
        add_favorite(&db, &cand("c", "C")).unwrap();

        let ids: Vec<String> = list_favorites(&db)
            .unwrap()
            .into_iter()
            .map(|f| f.external_id)
            .collect();
        assert_eq!(ids, vec!["c", "b", "a", "legacy_z"]);
    }
}
