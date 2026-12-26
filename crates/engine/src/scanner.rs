use chrono::Utc;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::tag::{Accessor, ItemKey};
use polyhrome_db::rusqlite::Connection;
use walkdir::WalkDir;

use crate::EngineError;

const AUDIO_EXTENSIONS: &[&str] = &["mp3", "flac", "m4a", "mp4", "aac", "ogg", "opus", "wav", "aiff"];

#[derive(Debug, Default)]
pub struct ScanReport {
    pub found: usize,
    pub added_or_updated: usize,
    pub failed: usize,
}

pub fn scan_library(db: &Connection, library_dir: &std::path::Path) -> Result<ScanReport, EngineError> {
    let mut report = ScanReport::default();

    let mut upsert = db.prepare(
        "INSERT INTO tracks
            (id, title, artist, album, year, track_no, duration_sec, file_path,
             codec, bitrate_kbps, added_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
         ON CONFLICT(file_path) DO UPDATE SET
            title = excluded.title,
            artist = excluded.artist,
            album = excluded.album,
            year = excluded.year,
            track_no = excluded.track_no,
            duration_sec = excluded.duration_sec,
            codec = excluded.codec,
            bitrate_kbps = excluded.bitrate_kbps",
    )?;

    for entry in WalkDir::new(library_dir)
        .into_iter()
        .filter_entry(|e| e.file_name().to_str() != Some(".polyhrome-tmp"))
        .filter_map(|e| e.ok())
        .filter(|e| e.file_type().is_file())
    {
        let path = entry.path();
        let is_audio = path
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| AUDIO_EXTENSIONS.contains(&e.to_lowercase().as_str()))
            .unwrap_or(false);
        if !is_audio {
            continue;
        }
        report.found += 1;

        match read_track(path) {
            Some(meta) => {
                let path_str = path.to_string_lossy().to_string();
                let file_stem = path
                    .file_stem()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_else(|| "Unknown".to_string());
                let genre = meta.genre.clone();

                upsert.execute((
                    uuid::Uuid::new_v4().to_string(),
                    meta.title.unwrap_or(file_stem),
                    meta.artist.unwrap_or_else(|| "Unknown Artist".to_string()),
                    meta.album,
                    meta.year,
                    meta.track_no,
                    meta.duration_sec,
                    path_str.clone(),
                    meta.codec,
                    meta.bitrate_kbps,
                    Utc::now().to_rfc3339(),
                ))?;
                report.added_or_updated += 1;

                // Auto-hashtags, from whatever's actually usable for this file — no
                // typing required:
                //  - the folder it lives in under the library root (always present,
                //    and fully under the user's own control: organize downloads into
                //    folders by mood/genre/artist and they become tags automatically),
                //  - the genre embedded in the file's own tags, when it's not one of
                //    the generic placeholder values every download source stamps on
                //    everything ("Music", "Unknown", ...) and so is useless as a tag.
                // `id` is looked up rather than reusing the uuid we generated above —
                // on an existing track the upsert's ON CONFLICT branch keeps that
                // row's original id.
                let folder_tag = path
                    .parent()
                    .filter(|parent| *parent != library_dir)
                    .and_then(|parent| parent.file_name())
                    .and_then(|name| name.to_str())
                    .map(normalize_tag_name)
                    .filter(|s| !s.is_empty());
                let genre_tag = genre
                    .as_deref()
                    .map(normalize_tag_name)
                    .filter(|s| !s.is_empty() && !is_generic_genre(s));
                // Mood, guessed from the track's own embedded lyrics (same source as
                // the "Показать текст" panel — local-first, no network/ML call). Most
                // files won't have any lyrics embedded, so this often won't fire;
                // that's fine, same graceful no-op as the lyrics panel itself.
                let mood_tag = meta.lyrics.as_deref().and_then(detect_mood_tag);

                if folder_tag.is_some() || genre_tag.is_some() || mood_tag.is_some() {
                    let track_id: Option<String> = db
                        .query_row("SELECT id FROM tracks WHERE file_path = ?1", [&path_str], |row| row.get(0))
                        .ok();
                    if let Some(track_id) = track_id {
                        if let Some(tag) = &folder_tag {
                            let _ = crate::tags::add_auto_tag_to_track(db, &track_id, tag);
                        }
                        if let Some(tag) = &genre_tag {
                            let _ = crate::tags::add_auto_tag_to_track(db, &track_id, tag);
                        }
                        if let Some(tag) = mood_tag {
                            let _ = crate::tags::add_auto_tag_to_track(db, &track_id, tag);
                        }
                    }
                }
            }
            None => {
                report.failed += 1;
            }
        }
    }

    Ok(report)
}

struct TrackMeta {
    title: Option<String>,
    artist: Option<String>,
    album: Option<String>,
    year: Option<i32>,
    track_no: Option<i32>,
    duration_sec: f64,
    codec: Option<String>,
    bitrate_kbps: Option<i32>,
    genre: Option<String>,
    lyrics: Option<String>,
}

fn read_track(path: &std::path::Path) -> Option<TrackMeta> {
    let tagged_file = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        lofty::probe::Probe::open(path)
            .ok()?
            .options(lofty::config::ParseOptions::new().read_cover_art(false))
            .read()
            .ok()
    }))
    .ok()??;
    let tag = tagged_file.primary_tag().or_else(|| tagged_file.first_tag());

    let title = tag.and_then(|t| t.title()).map(|s| s.to_string());
    let artist = tag.and_then(|t| t.artist()).map(|s| s.to_string());
    let album = tag.and_then(|t| t.album()).map(|s| s.to_string());
    let year = tag.and_then(|t| t.date()).map(|d| d.year as i32);
    let track_no = tag.and_then(|t| t.track()).map(|t| t as i32);
    let genre = tag.and_then(|t| t.genre()).map(|s| s.to_string());
    let lyrics = tag
        .and_then(|t| t.get_string(ItemKey::Lyrics).or_else(|| t.get_string(ItemKey::UnsyncLyrics)))
        .map(|s| s.to_string())
        .filter(|s| !s.trim().is_empty());

    let properties = tagged_file.properties();
    let duration_sec = properties.duration().as_secs_f64();
    let bitrate_kbps = properties.audio_bitrate().map(|b| b as i32);
    let codec = Some(format!("{:?}", tagged_file.file_type()));

    Some(TrackMeta {
        title,
        artist,
        album,
        year,
        track_no,
        duration_sec,
        codec,
        bitrate_kbps,
        genre,
        lyrics,
    })
}

/// Turns a raw genre string from file metadata (which can carry spaces,
/// slashes, mixed case — e.g. "Hip-Hop/Rap") into a plain hashtag-style name
/// consistent with the manually-typed tags (lowercase, no separators).
fn normalize_tag_name(raw: &str) -> String {
    raw.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(|c| c.to_lowercase())
        .collect()
}

/// Placeholder "genres" that download tools and encoders stamp on
/// everything regardless of actual content — tagging every track with one
/// of these would make the tag meaningless rather than useful.
const GENERIC_GENRES: &[&str] = &["music", "unknown", "other", "unclassified", "na", "none", "audio"];

fn is_generic_genre(normalized: &str) -> bool {
    GENERIC_GENRES.contains(&normalized)
}

const SAD_WORDS: &[&str] = &[
    "грусть", "грустно", "грустн", "тоска", "тоскливо", "слёзы", "слезы", "плачу", "плакать",
    "плачет", "одиноко", "одинок", "боль", "больно", "разбит", "скучаю", "потерял", "потеряла",
    "умер", "умерла", "печаль", "печально", "sad", "sadness", "cry", "crying", "tears", "lonely",
    "alone", "broken", "heartbreak", "hurt", "miss you", "lost", "empty", "hopeless", "depressed",
];
const HAPPY_WORDS: &[&str] = &[
    "счастье", "счастлив", "радость", "радостно", "весело", "веселый", "весёлый", "улыбка",
    "солнце", "танцу", "праздник", "happy", "joy", "joyful", "smile", "dance", "dancing", "party",
    "fun", "sunshine", "celebrate",
];

/// Rough mood guess from embedded lyrics — plain keyword counting (Russian +
/// English), local and instant, no ML/network call. Deliberately requires
/// at least two distinct hits and a clear lean one way, so an incidental
/// word (e.g. a single "alone" in an otherwise upbeat song) doesn't
/// mistag it; a lyrics-less file (the common case) just yields nothing.
fn detect_mood_tag(lyrics: &str) -> Option<&'static str> {
    let lower = lyrics.to_lowercase();
    let sad_count = SAD_WORDS.iter().filter(|w| lower.contains(*w)).count();
    let happy_count = HAPPY_WORDS.iter().filter(|w| lower.contains(*w)).count();

    if sad_count >= 2 && sad_count > happy_count {
        Some("sad")
    } else if happy_count >= 2 && happy_count > sad_count {
        Some("happy")
    } else {
        None
    }
}
