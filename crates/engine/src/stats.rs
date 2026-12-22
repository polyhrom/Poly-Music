//! Listening statistics (Stage 7) — derived entirely from `play_events`, the same
//! table the recommender reads (see `recommender.rs`). No separate aggregate table:
//! the library is small enough that computing this on demand is cheap, and it can
//! never drift out of sync with the real event log.

use std::collections::HashMap;

use chrono::{DateTime, Local};
use polyhrome_db::rusqlite::Connection;
use serde::Serialize;

use crate::{library, EngineError};

#[derive(Debug, Serialize)]
pub struct TrackPlayCount {
    pub track_id: String,
    pub title: String,
    pub artist: String,
    pub play_count: u32,
}

#[derive(Debug, Serialize)]
pub struct ArtistPlayCount {
    pub artist: String,
    pub play_count: u32,
}

#[derive(Debug, Default, Serialize)]
pub struct ListeningStats {
    pub total_plays: u32,
    pub total_listening_sec: f64,
    pub top_tracks: Vec<TrackPlayCount>,
    pub top_artists: Vec<ArtistPlayCount>,
    pub tracks_never_played: u32,
}

pub fn listening_stats(db: &Connection, limit: usize) -> Result<ListeningStats, EngineError> {
    let tracks = library::list_tracks(db)?;

    let mut counts: HashMap<String, u32> = HashMap::new();
    {
        let mut stmt =
            db.prepare("SELECT track_id, COUNT(*) FROM play_events WHERE type = 'play' GROUP BY track_id")?;
        let rows = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, u32>(1)?)))?;
        for row in rows {
            let (id, count) = row?;
            counts.insert(id, count);
        }
    }

    let mut stats = ListeningStats::default();
    let mut artist_counts: HashMap<String, u32> = HashMap::new();

    for t in &tracks {
        let count = counts.get(&t.id).copied().unwrap_or(0);
        if count == 0 {
            stats.tracks_never_played += 1;
            continue;
        }
        stats.total_plays += count;
        stats.total_listening_sec += t.duration_sec * count as f64;
        *artist_counts.entry(t.artist.clone()).or_insert(0) += count;
        stats.top_tracks.push(TrackPlayCount {
            track_id: t.id.clone(),
            title: t.title.clone(),
            artist: t.artist.clone(),
            play_count: count,
        });
    }

    stats.top_tracks.sort_by(|a, b| b.play_count.cmp(&a.play_count));
    stats.top_tracks.truncate(limit);

    stats.top_artists = artist_counts
        .into_iter()
        .map(|(artist, play_count)| ArtistPlayCount { artist, play_count })
        .collect();
    stats.top_artists.sort_by(|a, b| b.play_count.cmp(&a.play_count));
    stats.top_artists.truncate(limit);

    Ok(stats)
}

/// One row of "what actually happened, in order" — the raw event log, as opposed to
/// `listening_stats`' aggregates. A `LEFT JOIN` (not inner) because a track can be
/// deleted from the library after being played; those rows still show up, just
/// without a title/artist to display.
#[derive(Debug, Serialize)]
pub struct HistoryEntry {
    pub at_display: String,
    pub event_type: String,
    pub track_id: String,
    pub title: Option<String>,
    pub artist: Option<String>,
}

fn format_event_time(at_iso: &str) -> String {
    DateTime::parse_from_rfc3339(at_iso)
        .map(|dt| dt.with_timezone(&Local).format("%d.%m %H:%M").to_string())
        .unwrap_or_else(|_| at_iso.to_string())
}

pub fn recent_history(db: &Connection, limit: usize) -> Result<Vec<HistoryEntry>, EngineError> {
    let mut stmt = db.prepare(
        "SELECT play_events.at_iso, play_events.type, play_events.track_id,
                tracks.title, tracks.artist
         FROM play_events
         LEFT JOIN tracks ON tracks.id = play_events.track_id
         ORDER BY play_events.at_iso DESC
         LIMIT ?1",
    )?;
    let rows = stmt.query_map([limit as i64], |row| {
        let at_iso: String = row.get(0)?;
        Ok(HistoryEntry {
            at_display: format_event_time(&at_iso),
            event_type: row.get(1)?,
            track_id: row.get(2)?,
            title: row.get(3)?,
            artist: row.get(4)?,
        })
    })?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}
