//! Fully local recommendation engine. v1 backend = heuristics + vector similarity over
//! locally logged events. A LocalAiProvider (OpenAI-compatible local endpoint) can be
//! plugged in later for tag inference / mood classification / NL search — PROMPT.md §7.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

use crate::track::Track;

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub enum PlayEventType {
    Play,
    Skip,
    Repeat,
    Like,
    Download,
    Seek,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlayEvent {
    pub event_type: PlayEventType,
    pub track_id: String,
    pub position_sec: Option<f64>,
    pub at_iso: String,
    pub session_id: String,
    pub device_id: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Recommendation {
    pub track: Track,
    pub score: f64,
    pub reason: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RecommendationMode {
    MoreLikeThis,
    MyWave,
    MoodRadio,
    ForgottenGems,
    DailyMix,
    NewFromArtists,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecommendationRequest {
    pub mode: RecommendationMode,
    pub seed_track_id: Option<String>,
    pub tag: Option<String>,
    /// 0 = familiar, 1 = discovery.
    pub discovery_slider: Option<f32>,
    pub limit: Option<u32>,
}

#[derive(thiserror::Error, Debug)]
pub enum RecommenderError {
    #[error("recommender failure: {0}")]
    Failed(String),
}

#[async_trait]
pub trait Recommender: Send + Sync {
    fn id(&self) -> &str;
    async fn recommend(
        &self,
        request: RecommendationRequest,
    ) -> Result<Vec<Recommendation>, RecommenderError>;
    async fn log_event(&self, event: PlayEvent) -> Result<(), RecommenderError>;
}
