//! Built-in `Provider` for Bandcamp: no account, no service, no yt-dlp.
//!
//! Search goes through the same JSON endpoint bandcamp.com's own search box uses;
//! playback takes the full-length `mp3-128` stream that every public track page
//! hands to its web player (the `data-tralbum` blob). Huge independent catalogue —
//! the source that fills in what YouTube (blocked on some networks) and SoundCloud
//! (majors often preview-only) lack.

use std::net::IpAddr;
use std::path::Path;
use std::sync::LazyLock;
use std::time::Duration;

use async_trait::async_trait;
use lofty::file::{AudioFile, TaggedFileExt};
use polyhrome_shared::{DownloadOptions, DownloadResult, Provider, ProviderError, SearchCandidate, StreamInfo};
use serde_json::{json, Value};

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) \
                  Chrome/131.0.0.0 Safari/537.36";

fn is_allowed_bc_url(url: &str) -> bool {
    let Ok(u) = reqwest::Url::parse(url) else {
        return false;
    };
    if u.scheme() != "https" || !u.username().is_empty() || u.password().is_some() || u.port().is_some() {
        return false;
    }
    let Some(host) = u.host_str() else {
        return false;
    };
    if host.starts_with('[') || host.parse::<IpAddr>().is_ok() {
        return false;
    }
    let h = host.to_ascii_lowercase();
    h == "bandcamp.com"
        || h.ends_with(".bandcamp.com")
        || h == "bcbits.com"
        || h.ends_with(".bcbits.com")
}

fn bc_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects");
        }
        if !is_allowed_bc_url(attempt.url().as_str()) {
            return attempt.error("blocked Bandcamp redirect host");
        }
        attempt.follow()
    })
}

static CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .redirect(bc_redirect_policy())
        .user_agent(UA)
        .build()
        .expect("provider-bandcamp HTTP client")
});
static MEDIA_CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(Duration::from_secs(30))
        .redirect(bc_redirect_policy())
        .user_agent(UA)
        .build()
        .expect("provider-bandcamp MEDIA HTTP client")
});

fn net(e: impl std::fmt::Display) -> ProviderError {
    ProviderError::Network(format!("Bandcamp: {e}"))
}

#[derive(Clone, Default)]
pub struct BandcampProvider;

impl BandcampProvider {
    pub fn new() -> Self {
        Self
    }
}

fn result_to_candidate(r: &Value) -> Option<SearchCandidate> {
    if r.get("type").and_then(Value::as_str) != Some("t") {
        return None;
    }
    let url = r.get("item_url_path").and_then(Value::as_str)?.to_string();
    let artist = r.get("band_name").and_then(Value::as_str).map(str::to_string);
    Some(SearchCandidate {
        external_id: url,
        provider_id: "bandcamp".to_string(),
        title: r.get("name").and_then(Value::as_str)?.to_string(),
        artist: artist.clone(),
        duration_sec: None,
        channel_or_uploader: artist,
        is_live: false,
        thumbnail_url: r.get("img").and_then(Value::as_str).map(str::to_string),
        bitrate_kbps: Some(128),
        codec: Some("mp3".to_string()),
        description: r.get("album_name").and_then(Value::as_str).map(str::to_string),
    })
}

/// Minimal HTML attribute unescape — enough for the JSON inside `data-tralbum`.
fn unescape(s: &str) -> String {
    s.replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
}

/// The page's `data-tralbum` JSON (track/album data for the web player).
fn tralbum(page: &str) -> Option<Value> {
    let start = page.find("data-tralbum=\"")? + "data-tralbum=\"".len();
    let end = start + page[start..].find('"')?;
    serde_json::from_str(&unescape(&page[start..end])).ok()
}

fn https_host_is(url: &str, domain: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else { return false };
    let Some(host) = rest.split(['/', '?', '#']).next() else { return false };
    if host.is_empty() || host.contains(['@', ':', '\\']) {
        return false;
    }
    let host = host.to_ascii_lowercase();
    host == domain || host.ends_with(&format!(".{domain}"))
}

/// (stream url, duration) of the page's first streamable track.
fn stream_of(tr: &Value) -> Option<(String, Option<f64>)> {
    tr.get("trackinfo")?.as_array()?.iter().find_map(|t| {
        let url = t.pointer("/file/mp3-128")?.as_str()?.to_string();
        (https_host_is(&url, "bcbits.com") || https_host_is(&url, "bandcamp.com"))
            .then(|| (url, t.get("duration").and_then(Value::as_f64)))
    })
}

async fn fetch_page(url: &str) -> Result<Value, ProviderError> {
    if !https_host_is(url, "bandcamp.com") {
        return Err(ProviderError::NotFound(format!("{url}: недопустимый адрес Bandcamp")));
    }
    let page = CLIENT.get(url).send().await.map_err(net)?.text().await.map_err(net)?;
    tralbum(&page).ok_or_else(|| ProviderError::NotFound(format!("{url}: нет данных плеера")))
}

fn hash_file(path: &Path) -> std::io::Result<String> {
    let bytes = std::fs::read(path)?;
    Ok(blake3::hash(&bytes).to_hex().to_string())
}

#[async_trait(?Send)]
impl Provider for BandcampProvider {
    fn id(&self) -> &str {
        "bandcamp"
    }

    fn display_name(&self) -> &str {
        "Bandcamp"
    }

    async fn search(&self, query: &str, on_batch: &mut dyn FnMut(Vec<SearchCandidate>)) -> Result<(), ProviderError> {
        let body = json!({"search_text": query, "search_filter": "t", "full_page": false, "fan_id": null});
        let d: Value = CLIENT
            .post("https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic")
            .json(&body)
            .send()
            .await
            .map_err(net)?
            .json()
            .await
            .map_err(net)?;
        let found: Vec<SearchCandidate> = d
            .pointer("/auto/results")
            .and_then(Value::as_array)
            .map(|r| r.iter().filter_map(result_to_candidate).collect())
            .unwrap_or_default();
        if !found.is_empty() {
            on_batch(found);
        }
        Ok(())
    }

    async fn resolve(&self, external_id: &str) -> Result<SearchCandidate, ProviderError> {
        let tr = fetch_page(external_id).await?;
        let (_, duration) = stream_of(&tr).ok_or_else(|| ProviderError::NotFound(external_id.to_string()))?;
        let title = tr.pointer("/trackinfo/0/title").or_else(|| tr.pointer("/current/title")).and_then(Value::as_str);
        let artist = tr.get("artist").and_then(Value::as_str).map(str::to_string);
        Ok(SearchCandidate {
            external_id: external_id.to_string(),
            provider_id: "bandcamp".to_string(),
            title: title.unwrap_or("Bandcamp").to_string(),
            artist: artist.clone(),
            duration_sec: duration,
            channel_or_uploader: artist,
            is_live: false,
            thumbnail_url: None,
            bitrate_kbps: Some(128),
            codec: Some("mp3".to_string()),
            description: None,
        })
    }

    async fn get_stream_url(&self, external_id: &str) -> Result<StreamInfo, ProviderError> {
        let tr = fetch_page(external_id).await?;
        let (url, _) = stream_of(&tr)
            .ok_or_else(|| ProviderError::NotFound(format!("{external_id}: трек не стримится")))?;
        Ok(StreamInfo { url, codec: "mp3".to_string(), bitrate_kbps: Some(128), expires_at: None })
    }

    async fn download(&self, external_id: &str, options: &DownloadOptions) -> Result<DownloadResult, ProviderError> {
        use tokio::io::AsyncWriteExt;
        let url = self.get_stream_url(external_id).await?.url;
        let mut req = MEDIA_CLIENT.get(&url);
        // 128 kbps = 16 KB/s; a bit extra so a preview clip isn't cut short.
        let budget = options.preview_seconds.map(|s| s as u64 * 16_000 + 32_000);
        if let Some(b) = budget {
            req = req.header(reqwest::header::RANGE, format!("bytes=0-{}", b - 1));
        }
        let mut resp = req.send().await.map_err(net)?;
        if !resp.status().is_success() {
            return Err(net(format!("поток: HTTP {}", resp.status())));
        }
        tokio::fs::create_dir_all(&options.output_dir)
            .await
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        let final_path = Path::new(&options.output_dir).join(format!("{}.mp3", uuid::Uuid::new_v4()));
        let mut file = tokio::fs::File::create(&final_path)
            .await
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        let mut written = 0u64;
        while let Some(chunk) = resp.chunk().await.map_err(net)? {
            file.write_all(&chunk).await.map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            written += chunk.len() as u64;
            if budget.is_some_and(|b| written >= b) {
                break;
            }
        }
        file.flush().await.map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        drop(file);
        let file_hash = hash_file(&final_path).map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        let tagged = lofty::read_from_path(&final_path).map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        let props = tagged.properties();
        Ok(DownloadResult {
            file_path: final_path.to_string_lossy().to_string(),
            file_hash,
            codec: format!("{:?}", tagged.file_type()),
            bitrate_kbps: props.audio_bitrate().map(|b| b as i32),
            duration_sec: props.duration().as_secs_f64(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tralbum_parsing() {
        let page = r#"<div data-tralbum="{&quot;artist&quot;:&quot;black midi&quot;,&quot;trackinfo&quot;:[{&quot;title&quot;:&quot;Cruising&quot;,&quot;duration&quot;:387.0,&quot;file&quot;:{&quot;mp3-128&quot;:&quot;https://t4.bcbits.com/stream/x&quot;}}]}" data-x="1">"#;
        let tr = tralbum(page).unwrap();
        assert_eq!(stream_of(&tr), Some(("https://t4.bcbits.com/stream/x".into(), Some(387.0))));
        let no_stream = json!({"trackinfo": [{"file": null}]});
        assert!(stream_of(&no_stream).is_none());
        let evil_stream = json!({"trackinfo": [{"duration": 10.0, "file": {"mp3-128": "http://127.0.0.1:8080/secret"}}]});
        assert!(stream_of(&evil_stream).is_none());
        assert!(https_host_is("https://bm.bandcamp.com/track/x", "bandcamp.com"));
        assert!(!https_host_is("http://bm.bandcamp.com/track/x", "bandcamp.com"));
        assert!(!https_host_is("https://evilbandcamp.com/track/x", "bandcamp.com"));
    }

    #[test]
    fn only_tracks_become_candidates() {
        let t = json!({"type": "t", "name": "Cruising", "band_name": "black midi", "item_url_path": "https://bm.bandcamp.com/track/cruising", "img": "https://f4.bcbits.com/a.jpg"});
        let c = result_to_candidate(&t).unwrap();
        assert_eq!((c.title.as_str(), c.artist.as_deref()), ("Cruising", Some("black midi")));
        assert!(result_to_candidate(&json!({"type": "a", "name": "x"})).is_none());
    }

    /// `cargo test -p polyhrome-provider-bandcamp -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn live_search_and_clip() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let p = BandcampProvider::new();
            let mut found = Vec::new();
            p.search("black midi", &mut |b| found.extend(b)).await.unwrap();
            println!("found {}: {:?}", found.len(), found.iter().take(3).map(|c| (&c.title, &c.artist)).collect::<Vec<_>>());
            let dir = std::env::temp_dir().join("poly-bc-test");
            let opts = DownloadOptions {
                target_codec: None,
                target_bitrate_kbps: None,
                output_dir: dir.to_string_lossy().to_string(),
                file_name_template: None,
                preview_seconds: Some(12),
            };
            let r = p.download(&found[0].external_id, &opts).await.unwrap();
            println!("clip: {} {:.1}s", r.file_path, r.duration_sec);
        });
    }
}
