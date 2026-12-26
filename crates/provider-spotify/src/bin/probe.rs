//! Live probe: proves what Spotify hands out without a server or a key.
//!
//! Run from the crate folder:
//!   cargo run --bin probe
//!
//! Expected:
//!   • old track  → preview URL           (keyless, works)
//!   • new track  → "no preview" error     (substitute() will swap in a copy)
//!   • search     → anonymous GQL results  (no API key or login)

use polyhrome_provider_spotify::{search_tracks, stream_source};

#[tokio::main]
async fn main() {
    // 1. Keyless playback: an old track that HAS a 30-second preview.
    //    "Never Gonna Give You Up" — Rick Astley.
    let old = "11dFghVXANMlKmJXsNCbNl";
    match stream_source(old).await {
        Ok((url, _)) => println!("✅ старый трек — превью есть: {url}"),
        Err(e) => println!("❌ старый трек — превью: {e}"),
    }

    // 2. A recent release that usually ships WITHOUT a preview → substitute().
    //    "VOGUE" — Don Toliver (Top 50 Global).
    let fresh = "0KZi2EIPlUGzm75Mcp9MGo";
    match stream_source(fresh).await {
        Ok((url, _)) => println!("✅ свежий трек — превью есть: {url}"),
        Err(e) => println!("⚠️  свежий трек — превью нет (сыграет копия с другой площадки): {e}"),
    }

    // 3. Search: anonymous embed token + GQL, no API key or login.
    match search_tracks("lil peep").await {
        Ok(list) => {
            println!("✅ поиск: {} результатов", list.len());
            for c in list.iter().take(5) {
                println!(
                    "   • {} — {} ({}с)",
                    c.title,
                    c.artist.as_deref().unwrap_or("?"),
                    c.duration_sec.unwrap_or(0.0) as u32
                );
            }
        }
        Err(e) => println!("⚠️  поиск: {e}"),
    }
}
