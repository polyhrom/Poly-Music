//! Library backup/restore (Stage 7) — tags, playlists, and favorites to one JSON file
//! and back. Tracks themselves are identified by `file_path` (the DB's own stable
//! identity for a track across rescans — see the unique index in migration `002`), so
//! this is meant for restoring on the *same* machine/library folder (after a wiped DB,
//! a botched migration, etc.), not for moving a library to a different computer where
//! paths won't match.

use chrono::Utc;
use polyhrome_db::rusqlite::Connection;
use polyhrome_shared::Tag;
use serde::{Deserialize, Serialize};

use crate::favorites::FavoriteEntry;
use crate::{favorites, library, playlists, tags, EngineError};

const BACKUP_VERSION: u32 = 1;

#[derive(Debug, Serialize, Deserialize)]
pub struct Backup {
    pub version: u32,
    pub exported_at: String,
    pub tags: Vec<Tag>,
    pub track_tags: Vec<TrackTagBackup>,
    pub playlists: Vec<PlaylistBackup>,
    pub favorites: Vec<FavoriteEntry>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct TrackTagBackup {
    pub file_path: String,
    pub tag_name: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PlaylistBackup {
    pub name: String,
    pub track_file_paths: Vec<String>,
}

#[derive(Debug, Default, Serialize)]
pub struct ImportReport {
    pub track_tags_applied: usize,
    pub track_tags_skipped_missing: usize,
    pub playlists_created: usize,
    pub playlist_tracks_applied: usize,
    pub playlist_tracks_skipped_missing: usize,
    pub favorites_added: usize,
}

pub fn export(db: &Connection) -> Result<Backup, EngineError> {
    let tracks = library::list_tracks(db)?;
    let tags_by_track = tags::tags_by_track(db)?;

    let mut track_tags = Vec::new();
    for track in &tracks {
        let Some(path) = &track.file_path else { continue };
        if let Some(list) = tags_by_track.get(&track.id) {
            for tag in list {
                track_tags.push(TrackTagBackup { file_path: path.clone(), tag_name: tag.name.clone() });
            }
        }
    }

    let mut playlist_backups = Vec::new();
    for p in playlists::list_playlists(db)? {
        let playlist_tracks = playlists::list_playlist_tracks(db, &p.id)?;
        let track_file_paths = playlist_tracks.into_iter().filter_map(|t| t.file_path).collect();
        playlist_backups.push(PlaylistBackup { name: p.name, track_file_paths });
    }

    Ok(Backup {
        version: BACKUP_VERSION,
        exported_at: Utc::now().to_rfc3339(),
        tags: tags::list_tags(db)?,
        track_tags,
        playlists: playlist_backups,
        favorites: favorites::list_favorites(db)?,
    })
}

pub fn import(db: &Connection, backup: &Backup) -> Result<ImportReport, EngineError> {
    let mut report = ImportReport::default();

    let tracks = library::list_tracks(db)?;
    let by_path: std::collections::HashMap<&str, &str> = tracks
        .iter()
        .filter_map(|t| t.file_path.as_deref().map(|p| (p, t.id.as_str())))
        .collect();

    for tt in &backup.track_tags {
        match by_path.get(tt.file_path.as_str()) {
            Some(track_id) => {
                tags::add_tag_to_track(db, track_id, &tt.tag_name)?;
                report.track_tags_applied += 1;
            }
            None => report.track_tags_skipped_missing += 1,
        }
    }

    for p in &backup.playlists {
        let playlist = playlists::create_playlist(db, &p.name)?;
        report.playlists_created += 1;
        for path in &p.track_file_paths {
            match by_path.get(path.as_str()) {
                Some(track_id) => {
                    playlists::add_track(db, &playlist.id, track_id)?;
                    report.playlist_tracks_applied += 1;
                }
                None => report.playlist_tracks_skipped_missing += 1,
            }
        }
    }

    for f in &backup.favorites {
        favorites::add_favorite(db, &f.to_candidate())?;
        report.favorites_added += 1;
    }

    Ok(report)
}
