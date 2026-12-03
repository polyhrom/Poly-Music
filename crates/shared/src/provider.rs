//! A music source. Built-in sources (YouTube, SoundCloud, Bandcamp, Invidious, ...)
//! and third-party plugin sources implement the exact same trait — see PROMPT.md §10
//! ("eat your own dog food"). Never call yt-dlp or any fetch logic directly from UI
//! code; always go through a Provider.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SearchCandidate {
    pub external_id: String,
    pub provider_id: String,
    pub title: String,
    pub artist: Option<String>,
    pub duration_sec: Option<f64>,
    pub channel_or_uploader: Option<String>,
    pub is_live: bool,
    pub thumbnail_url: Option<String>,
    pub bitrate_kbps: Option<i32>,
    pub codec: Option<String>,
    /// Used by `rank_results`'s title/description heuristics (PROMPT.md §4).
    pub description: Option<String>,
}

/// An artist's page on one source (SoundCloud user, YouTube Music artist channel).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ArtistProfile {
    pub name: String,
    pub avatar_url: Option<String>,
    /// e.g. "10,1 млн подписчиков" / "123 456 followers" — shown as given.
    pub subtitle: Option<String>,
    pub tracks: Vec<SearchCandidate>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StreamInfo {
    pub url: String,
    pub codec: String,
    pub bitrate_kbps: Option<i32>,
    pub expires_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DownloadResult {
    pub file_path: String,
    pub file_hash: String,
    pub codec: String,
    pub bitrate_kbps: Option<i32>,
    pub duration_sec: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TargetCodec {
    Opus,
    M4a,
    Mp3,
    Flac,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DownloadOptions {
    pub target_codec: Option<TargetCodec>,
    pub target_bitrate_kbps: Option<i32>,
    pub output_dir: String,
    pub file_name_template: Option<String>,
    /// When set, only the first `preview_seconds` seconds are fetched — a small,
    /// fast download so playback can start almost immediately instead of
    /// waiting for the whole track. The caller is responsible for kicking off a
    /// second, full (`None`) download afterward and swapping playback over to
    /// it once that's ready. Honored by providers backed by yt-dlp via
    /// `--download-sections`; a provider that doesn't support partial fetches
    /// is free to ignore it and return the full file.
    pub preview_seconds: Option<u32>,
}

#[derive(thiserror::Error, Debug)]
pub enum ProviderError {
    #[error("network error: {0}")]
    Network(String),
    #[error("not found: {0}")]
    NotFound(String),
    #[error("external tool failed: {0}")]
    ExternalTool(String),
}

/// One music source = one implementation of this trait, registered in a table and
/// toggleable/reorderable by the user in settings (PROMPT.md §4).
// `Self: Send + Sync` so `Arc<dyn Provider>` can sit in a Dioxus context (it requires
// Send + Sync at the type level even though the app is effectively single-threaded).
// This is unrelated to the `?Send` below, which is about the *futures* these async
// methods return not needing to be Send — they capture a non-Send `&mut dyn FnMut`
// callback — a real concrete provider (just holding paths/strings) is Send + Sync fine.
#[async_trait(?Send)]
pub trait Provider: Send + Sync {
    fn id(&self) -> &str;
    fn display_name(&self) -> &str;

    /// Streams result batches as each page/segment comes back — never blocks on the
    /// slowest provider. Implementations should push partial batches through `on_batch`.
    async fn search(
        &self,
        query: &str,
        on_batch: &mut dyn FnMut(Vec<SearchCandidate>),
    ) -> Result<(), ProviderError>;

    async fn resolve(&self, external_id: &str) -> Result<SearchCandidate, ProviderError>;
    /// Algorithmic "radio"/related tracks seeded by one provider-native id. Powers
    /// "Моя волна", which must surface *new* music, not the local library. Providers
    /// without such an endpoint keep the default (no suggestions).
    async fn radio(&self, _external_id: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
        Ok(Vec::new())
    }
    async fn get_stream_url(&self, external_id: &str) -> Result<StreamInfo, ProviderError>;
    async fn download(
        &self,
        external_id: &str,
        options: &DownloadOptions,
    ) -> Result<DownloadResult, ProviderError>;
}

/// Pure ranking function — remix-aware, deterministic, unit-testable in isolation.
pub type RankResults = fn(&str, Vec<SearchCandidate>) -> Vec<SearchCandidate>;

#[derive(Debug, Clone)]
pub struct DedupedTrackGroup {
    pub primary: SearchCandidate,
    pub duplicates: Vec<SearchCandidate>,
}
