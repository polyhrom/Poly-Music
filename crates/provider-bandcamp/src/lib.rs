//! Built-in `Provider` for Bandcamp: no account, no service, no yt-dlp.
//!
//! Search goes through the same JSON endpoint bandcamp.com's own search box uses;
//! playback takes the full-length `mp3-128` stream that every public track page
//! hands to its web player (the `data-tralbum` blob). Huge independent catalogue —
//! the source that fills in what YouTube (blocked on some networks) and SoundCloud
//! (majors often preview-only) lack.

use std::path::Path;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use async_trait::async_trait;
use lofty::config::ParseOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::probe::Probe;
use polyhrome_shared::net_guard::{
    host_matches_domain, is_public_domain_name, resolve_public_addrs_blocking,
};
use polyhrome_shared::{
    DownloadOptions, DownloadResult, Provider, ProviderError, SearchCandidate, StreamInfo,
};
use serde_json::{json, Value};

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) \
                  Chrome/131.0.0.0 Safari/537.36";
const MAX_BC_PAGE_BYTES: usize = 4 * 1024 * 1024;
const MAX_BC_JSON_BYTES: usize = 2 * 1024 * 1024;
const MAX_TRALBUM_BYTES: usize = 512 * 1024;
const MAX_BC_DOWNLOAD_BYTES: u64 = 200 * 1024 * 1024;

static DNS_SEM: LazyLock<Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| Arc::new(tokio::sync::Semaphore::new(16)));

struct SafePublicDnsResolver;

impl reqwest::dns::Resolve for SafePublicDnsResolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().to_ascii_lowercase();
        Box::pin(async move {
            let permit = tokio::time::timeout(
                Duration::from_secs(3),
                Arc::clone(&DNS_SEM).acquire_owned(),
            )
            .await
            .map_err(|_| {
                Box::new(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "DNS semaphore timed out",
                )) as Box<dyn std::error::Error + Send + Sync>
            })?
            .map_err(|_| {
                Box::new(std::io::Error::other("DNS semaphore closed"))
                    as Box<dyn std::error::Error + Send + Sync>
            })?;
            let resolved = tokio::time::timeout(
                Duration::from_secs(3),
                tokio::task::spawn_blocking(move || {
                    let _p = permit;
                    resolve_public_addrs_blocking(&host)
                }),
            )
            .await
            .map_err(|_| {
                Box::new(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "DNS lookup timed out",
                )) as Box<dyn std::error::Error + Send + Sync>
            })?
            .map_err(|e| {
                Box::new(std::io::Error::other(e.to_string()))
                    as Box<dyn std::error::Error + Send + Sync>
            })?
            .map_err(|e| Box::new(e) as Box<dyn std::error::Error + Send + Sync>)?;
            let addrs: reqwest::dns::Addrs = Box::new(resolved.into_iter());
            Ok(addrs)
        })
    }
}

fn is_allowed_bc_url_domains(url: &str, domains: &[&str]) -> bool {
    if url.is_empty() || url.len() > 4096 || url.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        return false;
    }
    let Ok(u) = reqwest::Url::parse(url) else {
        return false;
    };
    if u.scheme() != "https" || !u.username().is_empty() || u.password().is_some() {
        return false;
    }
    if u.port().is_some_and(|p| p != 443) {
        return false;
    }
    let Some(host) = u.host_str() else {
        return false;
    };
    if host.starts_with('[') || !is_public_domain_name(host) {
        return false;
    }
    domains.iter().any(|d| host_matches_domain(host, d))
}

fn is_allowed_bc_url(url: &str) -> bool {
    is_allowed_bc_url_domains(url, &["bandcamp.com", "bcbits.com"])
}

fn is_allowed_bc_page_url(url: &str) -> bool {
    is_allowed_bc_url_domains(url, &["bandcamp.com"])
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

async fn read_bytes_limited(
    mut resp: reqwest::Response,
    max_bytes: usize,
) -> Result<Vec<u8>, ProviderError> {
    if let Some(len) = resp.content_length() {
        if len > max_bytes as u64 {
            return Err(net(format!("response too large ({len} bytes)")));
        }
    }
    let mut buf = Vec::with_capacity(
        resp.content_length()
            .map(|n| (n as usize).min(max_bytes).min(64 * 1024))
            .unwrap_or(8 * 1024),
    );
    while let Some(chunk) = resp.chunk().await.map_err(net)? {
        if buf.len().saturating_add(chunk.len()) > max_bytes {
            return Err(net("response exceeded size limit"));
        }
        buf.extend_from_slice(&chunk);
    }
    Ok(buf)
}

static CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .redirect(bc_redirect_policy())
        .dns_resolver(Arc::new(SafePublicDnsResolver))
        .user_agent(UA)
        .build()
        .expect("provider-bandcamp HTTP client")
});
static MEDIA_CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(Duration::from_secs(30))
        .redirect(bc_redirect_policy())
        .dns_resolver(Arc::new(SafePublicDnsResolver))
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
    let url = r.get("item_url_path").and_then(Value::as_str)?;
    if !is_allowed_bc_page_url(url) {
        return None;
    }
    let artist = r.get("band_name").and_then(Value::as_str).map(str::to_string);
    let thumbnail_url = r
        .get("img")
        .and_then(Value::as_str)
        .filter(|u| is_allowed_bc_url(u))
        .map(str::to_string);
    Some(SearchCandidate {
        external_id: url.to_string(),
        provider_id: "bandcamp".to_string(),
        title: r.get("name").and_then(Value::as_str)?.to_string(),
        artist: artist.clone(),
        duration_sec: None,
        channel_or_uploader: artist,
        is_live: false,
        thumbnail_url,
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
    if end - start > MAX_TRALBUM_BYTES {
        return None;
    }
    serde_json::from_str(&unescape(&page[start..end])).ok()
}

/// (stream url, duration) of the page's first streamable track.
fn stream_of(tr: &Value) -> Option<(String, Option<f64>)> {
    tr.get("trackinfo")?.as_array()?.iter().find_map(|t| {
        let url = t.pointer("/file/mp3-128")?.as_str()?.to_string();
        is_allowed_bc_url(&url).then(|| (url, t.get("duration").and_then(Value::as_f64)))
    })
}

async fn fetch_page(url: &str) -> Result<Value, ProviderError> {
    if !is_allowed_bc_page_url(url) {
        return Err(ProviderError::NotFound(format!("{url}: недопустимый адрес Bandcamp")));
    }
    let resp = CLIENT.get(url).send().await.map_err(net)?;
    if !resp.status().is_success() {
        return Err(net(format!("HTTP {}", resp.status())));
    }
    let bytes = read_bytes_limited(resp, MAX_BC_PAGE_BYTES).await?;
    let page = String::from_utf8_lossy(&bytes);
    tralbum(&page).ok_or_else(|| ProviderError::NotFound(format!("{url}: нет данных плеера")))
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
        let resp = CLIENT
            .post("https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic")
            .json(&body)
            .send()
            .await
            .map_err(net)?;
        if !resp.status().is_success() {
            return Err(net(format!("HTTP {}", resp.status())));
        }
        let bytes = read_bytes_limited(resp, MAX_BC_JSON_BYTES).await?;
        let d: Value = serde_json::from_slice(&bytes).map_err(net)?;
        let found: Vec<SearchCandidate> = d
            .pointer("/auto/results")
            .and_then(Value::as_array)
            .map(|r| r.iter().take(100).filter_map(result_to_candidate).collect())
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
        if !is_allowed_bc_url(&url) {
            return Err(ProviderError::NotFound("Bandcamp: недопустимый URL потока".into()));
        }
        let mut req = MEDIA_CLIENT.get(&url);
        // 128 kbps = 16 KB/s; a bit extra so a preview clip isn't cut short.
        let budget = options.preview_seconds.map(|s| s as u64 * 16_000 + 32_000);
        let max_bytes = budget.unwrap_or(MAX_BC_DOWNLOAD_BYTES).min(MAX_BC_DOWNLOAD_BYTES);
        if let Some(b) = budget {
            req = req.header(reqwest::header::RANGE, format!("bytes=0-{}", b.saturating_sub(1)));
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
        let mut hasher = blake3::Hasher::new();
        let mut written = 0u64;
        while let Some(chunk) = match resp.chunk().await {
            Ok(c) => c,
            Err(e) => {
                drop(file);
                let _ = tokio::fs::remove_file(&final_path).await;
                return Err(net(e));
            }
        } {
            let remaining = max_bytes.saturating_sub(written) as usize;
            if remaining == 0 {
                if budget.is_some() {
                    break;
                }
                drop(file);
                let _ = tokio::fs::remove_file(&final_path).await;
                return Err(net("поток превышает допустимый размер"));
            }
            let slice = &chunk[..chunk.len().min(remaining)];
            if let Err(e) = file.write_all(slice).await {
                drop(file);
                let _ = tokio::fs::remove_file(&final_path).await;
                return Err(ProviderError::ExternalTool(e.to_string()));
            }
            hasher.update(slice);
            written += slice.len() as u64;
            if budget.is_some_and(|b| written >= b) {
                break;
            }
        }
        if let Err(e) = file.flush().await {
            drop(file);
            let _ = tokio::fs::remove_file(&final_path).await;
            return Err(ProviderError::ExternalTool(e.to_string()));
        }
        drop(file);
        let file_hash = hasher.finalize().to_hex().to_string();
        let inspect_path = final_path.clone();
        let (codec, bitrate_kbps, duration_sec) = match tokio::task::spawn_blocking(move || {
            let opts = ParseOptions::new().read_tags(false).read_cover_art(false);
            let tagged = Probe::open(&inspect_path)
                .map_err(|e| e.to_string())?
                .options(opts)
                .read()
                .map_err(|e| e.to_string())?;
            let props = tagged.properties();
            Ok::<_, String>((
                format!("{:?}", tagged.file_type()),
                props.audio_bitrate().map(|b| b as i32),
                props.duration().as_secs_f64(),
            ))
        })
        .await
        {
            Ok(Ok(info)) => info,
            Ok(Err(e)) => {
                let _ = tokio::fs::remove_file(&final_path).await;
                return Err(ProviderError::ExternalTool(e));
            }
            Err(e) => {
                let _ = tokio::fs::remove_file(&final_path).await;
                return Err(ProviderError::ExternalTool(format!("metadata task panicked: {e}")));
            }
        };
        Ok(DownloadResult {
            file_path: final_path.to_string_lossy().to_string(),
            file_hash,
            codec,
            bitrate_kbps,
            duration_sec,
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
        assert!(is_allowed_bc_page_url("https://bm.bandcamp.com/track/x"));
        assert!(!is_allowed_bc_page_url("http://bm.bandcamp.com/track/x"));
        assert!(!is_allowed_bc_page_url("https://evilbandcamp.com/track/x"));
        assert!(!is_allowed_bc_page_url("https://bm.bandcamp.com:8443/track/x"));
        assert!(!is_allowed_bc_page_url("https://.bandcamp.com/track/x"));
        assert!(!is_allowed_bc_page_url("https://bm.bandcamp.com/track/\r\nx"));
    }

    #[test]
    fn only_tracks_become_candidates() {
        let t = json!({"type": "t", "name": "Cruising", "band_name": "black midi", "item_url_path": "https://bm.bandcamp.com/track/cruising", "img": "https://f4.bcbits.com/a.jpg"});
        let c = result_to_candidate(&t).unwrap();
        assert_eq!((c.title.as_str(), c.artist.as_deref()), ("Cruising", Some("black midi")));
        assert_eq!(c.thumbnail_url.as_deref(), Some("https://f4.bcbits.com/a.jpg"));
        assert!(result_to_candidate(&json!({"type": "a", "name": "x"})).is_none());
        // Reject evil item URLs and strip non-Bandcamp cover URLs.
        assert!(result_to_candidate(&json!({"type": "t", "name": "X", "item_url_path": "https://evil.example/x"})).is_none());
        let bad_img = result_to_candidate(&json!({"type": "t", "name": "X", "item_url_path": "https://bm.bandcamp.com/track/x", "img": "https://127.0.0.1/x.jpg"})).unwrap();
        assert_eq!(bad_img.thumbnail_url, None);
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
