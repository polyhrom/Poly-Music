//! Core domain entities. Shared between engine, UI and plugins.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Track {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub year: Option<i32>,
    pub track_no: Option<i32>,
    pub duration_sec: f64,
    pub file_path: Option<String>,
    pub file_hash: Option<String>,
    pub codec: Option<String>,
    pub bitrate_kbps: Option<i32>,
    pub cover_path: Option<String>,
    pub added_at: String,
    pub source: Option<TrackSourceRef>,
    pub tags: Vec<String>,
    /// Not persisted in the DB — stat'd live off `file_path` when the track is listed,
    /// so it always reflects what's actually on disk right now.
    pub file_size_bytes: Option<u64>,
    /// Loudness-normalization offset in dB, from `Engine::analyze_track_gain` (ffmpeg
    /// `volumedetect`). `None` = not analyzed yet — playback just uses raw volume.
    pub gain_db: Option<f64>,
}

/// Points back to the provider + provider-native id a track was resolved from.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrackSourceRef {
    pub provider_id: String,
    pub external_id: String,
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Playlist {
    pub id: String,
    pub name: String,
    pub is_favorites: bool,
    pub is_smart: bool,
    pub smart_query: Option<String>,
    pub track_ids: Vec<String>,
    pub created_at: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Tag {
    pub id: String,
    pub name: String,
    pub color: Option<String>,
    pub pinned: bool,
    pub is_auto: bool,
}
