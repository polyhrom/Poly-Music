mod backup;
mod config;
mod downloads;
mod favorites;
mod library;
mod normalize;
mod playlists;
mod recommender;
mod scanner;
mod settings;
mod stats;
mod tags;

pub use backup::{Backup, ImportReport};
pub use config::Config;
pub use favorites::{FavoriteBatchAnchor, FavoriteEntry};
pub use library::HealthStatus;
pub use scanner::ScanReport;
pub use stats::{HistoryEntry, ListeningStats};

use std::fs;
use std::sync::Arc;

use polyhrome_db::rusqlite::Connection;
use polyhrome_db::{open_database, DbError};
use polyhrome_provider_soundcloud::SoundcloudProvider;
use polyhrome_provider_youtube::YoutubeProvider;
use polyhrome_shared::{
    DownloadResult, PlayEventType, Playlist, Provider, ProviderError, Recommendation,
    RecommendationRequest, SearchCandidate, Tag, Track,
};

#[derive(thiserror::Error, Debug)]
pub enum EngineError {
    #[error(transparent)]
    Db(#[from] DbError),
    #[error(transparent)]
    Sqlite(#[from] polyhrome_db::rusqlite::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Provider(#[from] ProviderError),
    #[error(
        "источники поиска недоступны: {0}. Проверьте подключение к API или запустите scripts/fetch-binaries.ps1"
    )]
    ProviderUnavailable(String),
    #[error("рекомендации: {0}")]
    Recommend(String),
    #[error("выравнивание громкости: {0}")]
    Normalize(String),
    #[error("резервная копия: {0}")]
    Backup(String),
}

const DEVICE_ID_SETTINGS_KEY: &str = "device_id_v1";

/// The engine is the one seam all UI / plugin / (future remote) callers go through —
/// see PROMPT.md §11. v1 calls it in-process; a future remote instance would implement
/// the same operations over a transport instead of touching `db` directly.
pub struct Engine {
    db: Connection,
    config: Config,
    providers: Vec<Arc<dyn Provider>>,
    /// Fresh per process launch — distinguishes listening sessions in `play_events`.
    session_id: String,
    /// Stable across launches (persisted in `settings`) — this installation, not this run.
    device_id: String,
    /// Stage 7 incognito mode — deliberately in-memory only (never persisted): turning
    /// it on always starts "off" again next launch. `log_play_event` checks this
    /// itself, so every caller gets the behavior for free without threading a flag
    /// through the whole play/queue call chain in the UI layer.
    incognito: bool,
}

impl Engine {
    pub fn open(config: Config) -> Result<Self, EngineError> {
        fs::create_dir_all(&config.data_dir)?;
        fs::create_dir_all(&config.library_dir)?;
        let db_path = config.db_file_path();
        let db = open_database(&db_path).map_err(|e| {
            eprintln!("Failed to open DB at {:?}: {:?}", db_path, e);
            e
        })?;
        // "Absolutely all music must be findable" (PROMPT.md §4) — one source alone
        // can't do that: YouTube age-gates some videos behind a sign-in yt-dlp can't
        // reliably satisfy here (see docs/PROGRESS.md), so SoundCloud fills the gap.
        // A provider that fails to construct (tools missing) is just skipped, not fatal.
        // Order = preference: sources that need no sign-in and aren't blocked by
        // network go first; YouTube (biggest catalogue, but it challenges VPN/mobile
        // IPs with "confirm you're not a bot") is the fallback.
        let mut providers: Vec<Arc<dyn Provider>> = Vec::new();
        if let Ok(p) = SoundcloudProvider::new(&config.repo_root) {
            providers.push(Arc::new(p));
        }
        providers.push(Arc::new(polyhrome_provider_bandcamp::BandcampProvider::new()));
        if let Ok(p) = YoutubeProvider::new(&config.repo_root) {
            providers.push(Arc::new(p));
        }

        let session_id = uuid::Uuid::new_v4().to_string();
        let device_id = settings::get_setting(&db, DEVICE_ID_SETTINGS_KEY)?.unwrap_or_else(|| {
            let id = uuid::Uuid::new_v4().to_string();
            let _ = settings::set_setting(&db, DEVICE_ID_SETTINGS_KEY, &id);
            id
        });

        Ok(Self { db, config, providers, session_id, device_id, incognito: false })
    }

    pub fn config(&self) -> &Config {
        &self.config
    }

    /// Runs `f` inside a single SQLite `BEGIN IMMEDIATE ... COMMIT` transaction,
    /// rolling back automatically on error or unwind.
    pub fn with_transaction<T, E, F>(&self, f: F) -> Result<T, E>
    where
        E: From<EngineError>,
        F: FnOnce(&Self) -> Result<T, E>,
    {
        struct TxGuard<'a> {
            db: &'a Connection,
            active: bool,
        }
        impl Drop for TxGuard<'_> {
            fn drop(&mut self) {
                if self.active {
                    let _ = self.db.execute_batch("ROLLBACK");
                }
            }
        }

        self.db
            .execute_batch("BEGIN IMMEDIATE")
            .map_err(EngineError::from)?;
        let mut guard = TxGuard { db: &self.db, active: true };
        let val = f(self)?;
        self.db
            .execute_batch("COMMIT")
            .map_err(EngineError::from)?;
        guard.active = false;
        Ok(val)
    }

    /// Cheap clone (just Arc bumps) so callers can search/download without holding the
    /// DB mutex across an `.await`.
    pub fn providers(&self) -> Vec<Arc<dyn Provider>> {
        self.providers.clone()
    }

    pub fn record_download(
        &self,
        candidate: &SearchCandidate,
        result: &DownloadResult,
    ) -> Result<Track, EngineError> {
        let track = downloads::record_download(&self.db, candidate, result)?;
        let _ = self.log_play_event(PlayEventType::Download, &track.id, None);
        Ok(track)
    }

    pub fn health(&self) -> Result<HealthStatus, EngineError> {
        library::health(&self.db)
    }

    pub fn list_tracks(&self) -> Result<Vec<Track>, EngineError> {
        let mut tracks = library::list_tracks(&self.db)?;
        let mut tags_by_track = tags::tags_by_track(&self.db)?;
        for track in &mut tracks {
            if let Some(tags) = tags_by_track.remove(&track.id) {
                track.tags = tags.into_iter().map(|t| t.name).collect();
            }
        }
        Ok(tracks)
    }

    pub fn get_track(&self, id: &str) -> Result<Option<Track>, EngineError> {
        library::get_track(&self.db, id)
    }

    pub fn scan_library(&self) -> Result<ScanReport, EngineError> {
        scanner::scan_library(&self.db, &self.config.library_dir)
    }

    /// Scans only `library_dir/<sub>` (e.g. "imported" — files added from the phone).
    /// A full `scan_library` would re-read tags of *every* file and overwrite the
    /// titles/artists of downloaded tracks, whose files carry no tags.
    pub fn scan_library_subdir(&self, sub: &str) -> Result<ScanReport, EngineError> {
        scanner::scan_library(&self.db, &self.config.library_dir.join(sub))
    }

    /// Runs ffmpeg's `volumedetect` on the track's file and stores the resulting gain
    /// offset so playback can compensate for it. Opt-in (not run on every
    /// download/scan) and blocking — ffmpeg has to decode the whole file, so this can
    /// take a moment on a long track; callers on the UI thread should expect that.
    pub fn analyze_track_gain(&self, track_id: &str) -> Result<f64, EngineError> {
        let track = self
            .get_track(track_id)?
            .ok_or_else(|| EngineError::Normalize("трек не найден".to_string()))?;
        let file_path = track
            .file_path
            .ok_or_else(|| EngineError::Normalize("у трека нет локального файла".to_string()))?;
        let ffmpeg = polyhrome_tools::locate_ffmpeg(&self.config.repo_root)
            .map_err(|e| EngineError::Normalize(e.to_string()))?;
        let gain_db = normalize::analyze_gain(&ffmpeg, std::path::Path::new(&file_path))?;
        library::set_gain_db(&self.db, track_id, gain_db)?;
        Ok(gain_db)
    }

    /// Undoes `analyze_track_gain` — clears the stored offset so playback goes back
    /// to the track's raw volume, without re-running ffmpeg.
    pub fn reset_track_gain(&self, track_id: &str) -> Result<(), EngineError> {
        library::clear_gain_db(&self.db, track_id)
    }

    pub fn delete_track(&self, id: &str) -> Result<(), EngineError> {
        library::delete_track(&self.db, id)
    }

    pub fn add_favorite(&self, candidate: &SearchCandidate) -> Result<(), EngineError> {
        favorites::add_favorite(&self.db, candidate)?;
        if candidate.provider_id == "local" {
            let _ = self.log_play_event(PlayEventType::Like, &candidate.external_id, None);
        } else if let Ok(tracks) = library::list_tracks(&self.db) {
            if let Some(t) = tracks.iter().find(|t| {
                t.source.as_ref().map(|s| s.provider_id == candidate.provider_id && s.external_id == candidate.external_id).unwrap_or(false)
            }) {
                let _ = self.log_play_event(PlayEventType::Like, &t.id, None);
            }
        }
        Ok(())
    }

    pub fn reserve_favorite_batch(&self, total_items: usize) -> Result<FavoriteBatchAnchor, EngineError> {
        favorites::reserve_favorite_batch(&self.db, total_items)
    }

    pub fn add_favorite_at_slot(
        &self,
        candidate: &SearchCandidate,
        anchor: FavoriteBatchAnchor,
        index: usize,
    ) -> Result<(), EngineError> {
        favorites::add_favorite_at_slot(&self.db, candidate, anchor, index)?;
        if candidate.provider_id == "local" {
            let _ = self.log_play_event(PlayEventType::Like, &candidate.external_id, None);
        }
        Ok(())
    }

    pub fn add_favorites_ordered(&self, candidates: &[SearchCandidate]) -> Result<(), EngineError> {
        favorites::add_favorites_ordered(&self.db, candidates)?;
        for c in candidates {
            if c.provider_id == "local" {
                let _ = self.log_play_event(PlayEventType::Like, &c.external_id, None);
            }
        }
        Ok(())
    }

    pub fn remove_favorite(&self, provider_id: &str, external_id: &str) -> Result<(), EngineError> {
        favorites::remove_favorite(&self.db, provider_id, external_id)
    }

    pub fn list_favorites(&self) -> Result<Vec<FavoriteEntry>, EngineError> {
        favorites::list_favorites(&self.db)
    }

    pub fn create_playlist(&self, name: &str) -> Result<Playlist, EngineError> {
        playlists::create_playlist(&self.db, name)
    }

    pub fn list_playlists(&self) -> Result<Vec<Playlist>, EngineError> {
        playlists::list_playlists(&self.db)
    }

    pub fn rename_playlist(&self, id: &str, name: &str) -> Result<(), EngineError> {
        playlists::rename_playlist(&self.db, id, name)
    }

    pub fn delete_playlist(&self, id: &str) -> Result<(), EngineError> {
        playlists::delete_playlist(&self.db, id)
    }

    pub fn add_track_to_playlist(&self, playlist_id: &str, track_id: &str) -> Result<(), EngineError> {
        playlists::add_track(&self.db, playlist_id, track_id)
    }

    pub fn remove_track_from_playlist(
        &self,
        playlist_id: &str,
        track_id: &str,
    ) -> Result<(), EngineError> {
        playlists::remove_track(&self.db, playlist_id, track_id)
    }

    pub fn list_playlist_tracks(&self, playlist_id: &str) -> Result<Vec<Track>, EngineError> {
        playlists::list_playlist_tracks(&self.db, playlist_id)
    }

    pub fn list_tags(&self) -> Result<Vec<Tag>, EngineError> {
        tags::list_tags(&self.db)
    }

    pub fn add_tag_to_track(&self, track_id: &str, tag_name: &str) -> Result<(), EngineError> {
        tags::add_tag_to_track(&self.db, track_id, tag_name)
    }

    pub fn remove_tag_from_track(&self, track_id: &str, tag_id: &str) -> Result<(), EngineError> {
        tags::remove_tag_from_track(&self.db, track_id, tag_id)
    }

    pub fn delete_tag(&self, tag_id: &str) -> Result<(), EngineError> {
        tags::delete_tag(&self.db, tag_id)
    }

    pub fn get_setting(&self, key: &str) -> Result<Option<String>, EngineError> {
        settings::get_setting(&self.db, key)
    }

    pub fn set_setting(&self, key: &str, value: &str) -> Result<(), EngineError> {
        settings::set_setting(&self.db, key, value)
    }

    pub fn log_play_event(
        &self,
        event_type: PlayEventType,
        track_id: &str,
        position_sec: Option<f64>,
    ) -> Result<(), EngineError> {
        if self.incognito {
            return Ok(());
        }
        recommender::log_event(&self.db, &self.session_id, &self.device_id, event_type, track_id, position_sec)
    }

    pub fn set_incognito(&mut self, value: bool) {
        self.incognito = value;
    }

    pub fn is_incognito(&self) -> bool {
        self.incognito
    }

    pub fn recommend(&self, request: RecommendationRequest) -> Result<Vec<Recommendation>, EngineError> {
        recommender::recommend(&self.db, request)
    }

    pub fn recommend_for_tracks(&self, seed_tracks: &[Track], limit: usize) -> Result<Vec<Recommendation>, EngineError> {
        recommender::recommend_for_tracks(&self.db, seed_tracks, limit)
    }

    pub fn listening_stats(&self, limit: usize) -> Result<ListeningStats, EngineError> {
        stats::listening_stats(&self.db, limit)
    }

    pub fn recent_history(&self, limit: usize) -> Result<Vec<HistoryEntry>, EngineError> {
        stats::recent_history(&self.db, limit)
    }

    /// Writes a timestamped `backup-<date>.json` into the data dir (tags, playlists,
    /// favorites — see `backup::export` for exactly what and why) and returns its path.
    pub fn export_backup_to_file(&self) -> Result<std::path::PathBuf, EngineError> {
        let bundle = backup::export(&self.db)?;
        let json = serde_json::to_string_pretty(&bundle).map_err(|e| EngineError::Backup(e.to_string()))?;
        let filename = format!("backup-{}.json", chrono::Utc::now().format("%Y%m%d-%H%M%S"));
        let path = self.config.data_dir.join(filename);
        std::fs::write(&path, json)?;
        Ok(path)
    }

    pub fn import_backup_from_file(&self, path: &std::path::Path) -> Result<ImportReport, EngineError> {
        let json = std::fs::read_to_string(path)?;
        let bundle: Backup = serde_json::from_str(&json).map_err(|e| EngineError::Backup(e.to_string()))?;
        backup::import(&self.db, &bundle)
    }

    /// Newest `backup-*.json` in the data dir by filename (the timestamp format sorts
    /// correctly as a plain string) — lets the UI offer "restore the last backup"
    /// without needing a file picker.
    pub fn latest_backup_path(&self) -> Option<std::path::PathBuf> {
        let mut candidates: Vec<std::path::PathBuf> = std::fs::read_dir(&self.config.data_dir)
            .ok()?
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .filter(|p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.starts_with("backup-") && n.ends_with(".json"))
            })
            .collect();
        candidates.sort();
        candidates.pop()
    }
}
