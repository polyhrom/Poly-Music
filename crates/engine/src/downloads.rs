use chrono::Utc;
use polyhrome_db::rusqlite::Connection;
use polyhrome_shared::{DownloadResult, SearchCandidate, Track};

use crate::library::track_from_row;
use crate::EngineError;

fn canonical_source_url(provider_id: &str, external_id: &str) -> Option<String> {
    let id = external_id.trim();
    if id.is_empty() {
        return None;
    }
    if id.starts_with("https://") || id.starts_with("http://") {
        return Some(id.to_string());
    }
    match provider_id {
        "youtube" => Some(format!("https://www.youtube.com/watch?v={id}")),
        "soundcloud" if id.contains('/') => {
            Some(format!("https://soundcloud.com/{}", id.trim_start_matches('/')))
        }
        _ => None,
    }
}

pub fn record_download(
    db: &Connection,
    candidate: &SearchCandidate,
    result: &DownloadResult,
) -> Result<Track, EngineError> {
    let source_url = canonical_source_url(&candidate.provider_id, &candidate.external_id);

    db.execute(
        "INSERT INTO tracks
            (id, title, artist, duration_sec, file_path, file_hash, codec,
             bitrate_kbps, added_at, provider_id, external_id, source_url)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
         ON CONFLICT(file_path) DO UPDATE SET
            title = excluded.title,
            artist = excluded.artist,
            duration_sec = excluded.duration_sec,
            file_hash = excluded.file_hash,
            codec = excluded.codec,
            bitrate_kbps = excluded.bitrate_kbps,
            provider_id = excluded.provider_id,
            external_id = excluded.external_id,
            source_url = excluded.source_url",
        (
            uuid::Uuid::new_v4().to_string(),
            &candidate.title,
            candidate.artist.as_deref().unwrap_or("Unknown Artist"),
            result.duration_sec,
            &result.file_path,
            &result.file_hash,
            &result.codec,
            result.bitrate_kbps,
            Utc::now().to_rfc3339(),
            &candidate.provider_id,
            &candidate.external_id,
            &source_url,
        ),
    )?;

    let track = db.query_row(
        "SELECT * FROM tracks WHERE file_path = ?1",
        [&result.file_path],
        track_from_row,
    )?;

    // Auto-hashtag by source — always present for a download, unlike genre
    // metadata (which downloaders usually leave blank or generic anyway).
    let _ = crate::tags::add_auto_tag_to_track(db, &track.id, &candidate.provider_id);

    Ok(track)
}

#[cfg(test)]
mod tests {
    use super::canonical_source_url;

    #[test]
    fn source_url_matches_provider_instead_of_always_youtube() {
        assert_eq!(
            canonical_source_url("youtube", "dQw4w9WgXcQ").as_deref(),
            Some("https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        );
        assert_eq!(
            canonical_source_url("soundcloud", "lil_peep/star-shopping").as_deref(),
            Some("https://soundcloud.com/lil_peep/star-shopping")
        );
        assert_eq!(
            canonical_source_url("soundcloud", "123456789"),
            None
        );
        assert_eq!(
            canonical_source_url("bandcamp", "https://artist.bandcamp.com/track/song").as_deref(),
            Some("https://artist.bandcamp.com/track/song")
        );
        assert_eq!(canonical_source_url("local", "abc-123"), None);
    }
}
