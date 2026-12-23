//! Live probe for the free, on-device Spotify catalog -> YouTube/SoundCloud full-copy path.
//!
//! Run with:
//! `cargo run -p polyhrome-provider-spotify --example full_copy_probe`

use polyhrome_provider_soundcloud as soundcloud;
use polyhrome_provider_spotify as spotify;
use polyhrome_provider_youtube as youtube;
use polyhrome_shared::SearchCandidate;

#[tokio::main]
async fn main() {
    let query = "Rick Astley Never Gonna Give You Up";
    let sp = spotify::search_tracks(query).await.unwrap_or_default();
    println!("Spotify catalog candidates: {}", sp.len());
    if let Some(first) = sp.first() {
        println!(
            "Spotify top hit: {} — {} ({:.0}s, cover={:?})",
            first.title,
            first.artist.as_deref().unwrap_or("?"),
            first.duration_sec.unwrap_or(0.0),
            first.thumbnail_url
        );
    }

    let (yt, sc) = tokio::join!(youtube::search_music(query), soundcloud::search_tracks(query));
    let yt = yt.unwrap_or_default();
    let sc = sc.unwrap_or_default();
    println!("YouTube candidates: {}, SoundCloud candidates: {}", yt.len(), sc.len());

    for candidate in yt.iter().filter(|c| likely_original(c)) {
        match youtube::stream_source(&candidate.external_id).await {
            Ok((url, ua, _ext)) => {
                if check_stream(&url, Some(&ua)).await {
                    println!("OK YouTube full copy: {} — {}", candidate.title, candidate.external_id);
                    return;
                }
            }
            Err(e) => println!("YouTube stream error: {} — {e}", candidate.title),
        }
    }
    for candidate in sc.iter().filter(|c| likely_original(c)) {
        if let Ok((url, _hls)) = soundcloud::stream_source(&candidate.external_id).await {
            if check_stream(&url, None).await {
                println!("OK SoundCloud full copy: {} — {}", candidate.title, candidate.external_id);
                return;
            }
        }
    }
    println!("FAIL: no playable original full copy resolved");
}

fn likely_original(candidate: &SearchCandidate) -> bool {
    let title = candidate.title.to_lowercase();
    let artist = candidate.artist.as_deref().unwrap_or("").to_lowercase();
    const VERSIONS: [&str; 8] = [
        "cover", "karaoke", "slowed", "nightcore", "remix", "instrumental", "sped up", "reverb",
    ];
    title.contains("never gonna give you up")
        && artist.contains("rick astley")
        && !VERSIONS.iter().any(|version| title.contains(version))
        && candidate
            .duration_sec
            .is_some_and(|duration| (duration - 214.0).abs() <= 60.0)
}

async fn check_stream(url: &str, user_agent: Option<&str>) -> bool {
    let mut request = reqwest::Client::new()
        .get(url)
        .header("Range", "bytes=0-1023");
    if let Some(user_agent) = user_agent {
        request = request.header("User-Agent", user_agent);
    }
    request
        .send()
        .await
        .map(|response| response.status().is_success())
        .unwrap_or(false)
}
