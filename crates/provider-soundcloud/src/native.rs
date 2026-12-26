//! SoundCloud straight from the device (api-v2), no desktop service or yt-dlp.
//!
//! The public web client's `client_id` is scraped from soundcloud.com's JS bundles
//! (the same thing yt-dlp does) and cached. Tracks come as a progressive MP3 (full
//! length, 128 kbps) or, failing that, an HLS playlist of MP3 segments — both plain
//! MPEG audio the player decodes directly. SoundCloud has no "confirm you're not a
//! bot" gate, which is exactly why it's the fallback when YouTube blocks a network.

use std::io::Write;
use std::sync::{Arc, LazyLock, RwLock};
use std::time::{Duration, Instant};

use polyhrome_shared::net_guard::{
    host_matches_domain, is_public_domain_name, resolve_public_addrs_blocking,
};
use polyhrome_shared::{ProviderError, SearchCandidate};
use serde_json::Value;

const API: &str = "https://api-v2.soundcloud.com";
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) \
                  Chrome/131.0.0.0 Safari/537.36";
const CLIENT_ID_TTL: Duration = Duration::from_secs(12 * 3600);
const MAX_M3U8_BYTES: usize = 512 * 1024;
const MAX_SC_JSON_BYTES: usize = 4 * 1024 * 1024;
const MAX_SC_HTML_JS_BYTES: usize = 8 * 1024 * 1024;
const MAX_HLS_INIT_BYTES: usize = 2 * 1024 * 1024;
const MAX_HLS_SEGMENT_BYTES: usize = 8 * 1024 * 1024;
const MAX_HLS_SEGMENTS: usize = 1200;
const MAX_SC_DOWNLOAD_BYTES: u64 = 256 * 1024 * 1024;
const SC_CDN_DOMAINS: &[&str] = &["sndcdn.com", "soundcloud.com", "soundcloud.cloud"];

static DNS_SEM: LazyLock<Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| Arc::new(tokio::sync::Semaphore::new(16)));

pub(crate) struct SafePublicDnsResolver;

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

fn https_host_matches(url: &str, domains: &[&str]) -> bool {
    if url.is_empty() || url.len() > 4096 || url.starts_with('-') || url.bytes().any(|b| b <= 0x20 || b == 0x7f) {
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

pub(crate) fn is_sc_cdn_url(url: &str) -> bool {
    https_host_matches(url, SC_CDN_DOMAINS)
}

pub(crate) fn sc_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects");
        }
        if !is_sc_cdn_url(attempt.url().as_str()) {
            return attempt.error("blocked SoundCloud redirect host");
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

async fn read_json_limited(
    resp: reqwest::Response,
    max_bytes: usize,
) -> Result<Value, ProviderError> {
    let bytes = read_bytes_limited(resp, max_bytes).await?;
    serde_json::from_slice::<Value>(&bytes).map_err(net)
}

async fn read_text_limited(
    resp: reqwest::Response,
    max_bytes: usize,
) -> Result<String, ProviderError> {
    let bytes = read_bytes_limited(resp, max_bytes).await?;
    String::from_utf8(bytes).map_err(net)
}

static CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .redirect(sc_redirect_policy())
        .dns_resolver(Arc::new(SafePublicDnsResolver))
        .user_agent(UA)
        .build()
        .expect("provider-soundcloud HTTP client")
});
/// Media bodies are megabytes over a phone connection: no short overall timeout.
pub(crate) static MEDIA_CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(Duration::from_secs(30))
        .redirect(sc_redirect_policy())
        .dns_resolver(Arc::new(SafePublicDnsResolver))
        .user_agent(UA)
        .build()
        .expect("provider-soundcloud MEDIA HTTP client")
});
static CLIENT_ID: RwLock<Option<(String, Instant)>> = RwLock::new(None);

fn net(e: impl std::fmt::Display) -> ProviderError {
    ProviderError::Network(format!("SoundCloud: {e}"))
}

async fn client_id() -> Result<String, ProviderError> {
    if let Ok(g) = CLIENT_ID.read() {
        if let Some((id, at)) = g.as_ref() {
            if at.elapsed() < CLIENT_ID_TTL {
                return Ok(id.clone());
            }
        }
    }
    // Kept across launches: scraping it costs several big JS downloads.
    if let Some(id) = load_saved_id() {
        if let Ok(mut g) = CLIENT_ID.write() {
            *g = Some((id.clone(), Instant::now()));
        }
        return Ok(id);
    }
    let resp = CLIENT.get("https://soundcloud.com/").send().await.map_err(net)?;
    let html = read_text_limited(resp, MAX_SC_HTML_JS_BYTES).await?;
    // The id lives in one of the last app bundles.
    for script in script_urls(&html).into_iter().rev().take(16) {
        let Ok(resp) = CLIENT.get(&script).send().await else { continue };
        let Ok(js) = read_text_limited(resp, MAX_SC_HTML_JS_BYTES).await else { continue };
        if let Some(id) = find_client_id(&js) {
            if let Ok(mut g) = CLIENT_ID.write() {
                *g = Some((id.clone(), Instant::now()));
            }
            save_id_atomic(&id);
            return Ok(id);
        }
    }
    Err(net("client_id не найден на soundcloud.com"))
}

/// Per-user private cache directory (0700 on Unix); never falls back to shared `/tmp`.
fn saved_id_dir() -> Option<std::path::PathBuf> {
    #[cfg(windows)]
    {
        let base = std::env::var_os("LOCALAPPDATA")
            .filter(|v| !v.is_empty())
            .or_else(|| std::env::var_os("APPDATA").filter(|v| !v.is_empty()))
            .or_else(|| std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()))?;
        Some(std::path::PathBuf::from(base).join("polyhrome").join("cache"))
    }
    #[cfg(not(windows))]
    {
        let base = std::env::var_os("XDG_RUNTIME_DIR")
            .filter(|v| !v.is_empty())
            .or_else(|| std::env::var_os("XDG_CACHE_HOME").filter(|v| !v.is_empty()))
            .map(std::path::PathBuf::from)
            .or_else(|| {
                std::env::var_os("HOME")
                    .filter(|v| !v.is_empty())
                    .map(|h| std::path::PathBuf::from(h).join(".cache"))
            })?;
        Some(base.join("polyhrome"))
    }
}

fn saved_id_path() -> Option<std::path::PathBuf> {
    Some(saved_id_dir()?.join("sc-client-id.txt"))
}

fn save_id_atomic(id: &str) {
    let Some(dir) = saved_id_dir() else { return };
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    let Ok(dir_meta) = std::fs::symlink_metadata(&dir) else { return };
    if !dir_meta.file_type().is_dir() {
        return;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).is_err() {
            return;
        }
    }
    let tmp = dir.join(format!("sc-client-id.{}.tmp", uuid::Uuid::new_v4()));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let Ok(mut f) = opts.open(&tmp) else { return };
    if f.write_all(id.as_bytes()).is_err() || f.flush().is_err() {
        drop(f);
        let _ = std::fs::remove_file(&tmp);
        return;
    }
    drop(f);
    let target = dir.join("sc-client-id.txt");
    if std::fs::rename(&tmp, &target).is_err() {
        #[cfg(windows)]
        {
            let _ = std::fs::remove_file(&target);
            if std::fs::rename(&tmp, &target).is_err() {
                let _ = std::fs::remove_file(&tmp);
            }
        }
        #[cfg(not(windows))]
        {
            let _ = std::fs::remove_file(&tmp);
        }
    }
}

/// The saved id while it's younger than the TTL.
fn load_saved_id() -> Option<String> {
    let path = saved_id_path()?;
    let meta = std::fs::symlink_metadata(&path).ok()?;
    if !meta.file_type().is_file() || meta.len() > 128 {
        return None;
    }
    let age = meta.modified().ok()?.elapsed().ok()?;
    if age > CLIENT_ID_TTL {
        return None;
    }
    let id = std::fs::read_to_string(path).ok()?.trim().to_string();
    (id.len() == 32 && id.bytes().all(|b| b.is_ascii_alphanumeric())).then_some(id)
}

fn forget_client_id() {
    if let Ok(mut g) = CLIENT_ID.write() {
        *g = None;
    }
    if let Some(path) = saved_id_path() {
        let _ = std::fs::remove_file(path);
    }
}

fn script_urls(html: &str) -> Vec<String> {
    html.split("<script crossorigin src=\"")
        .skip(1)
        .filter_map(|rest| rest.split('"').next())
        .filter(|u| u.starts_with("https://a-v2.sndcdn.com/assets/") && u.ends_with(".js"))
        .map(str::to_string)
        .collect()
}

fn find_client_id(js: &str) -> Option<String> {
    let mut rest = js;
    while let Some(i) = rest.find("client_id") {
        rest = &rest[i + "client_id".len()..];
        let after = rest.trim_start_matches([' ', ':', '=']);
        let Some(after) = after.strip_prefix('"') else { continue };
        let id: String = after.chars().take_while(|c| c.is_ascii_alphanumeric()).collect();
        if id.len() == 32 && after[32..].starts_with('"') {
            return Some(id);
        }
    }
    None
}

/// GET an api-v2 JSON endpoint; a stale client_id (401/403) is refreshed once.
async fn api_get(path: &str, params: &[(&str, &str)]) -> Result<Value, ProviderError> {
    for attempt in 0..2 {
        let id = client_id().await?;
        let resp = CLIENT
            .get(format!("{API}{path}"))
            .query(params)
            .query(&[("client_id", id.as_str())])
            .send()
            .await
            .map_err(net)?;
        let status = resp.status();
        if (status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN) && attempt == 0 {
            forget_client_id();
            continue;
        }
        if status == reqwest::StatusCode::NOT_FOUND {
            return Err(ProviderError::NotFound(format!("SoundCloud: {path}")));
        }
        if !status.is_success() {
            return Err(net(format!("HTTP {status}")));
        }
        return read_json_limited(resp, MAX_SC_JSON_BYTES).await;
    }
    Err(net("client_id отклонён"))
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum StreamKind {
    /// One MP3 file.
    Progressive,
    /// An m3u8 of MP3 segments.
    HlsMp3,
    /// An m3u8 of AAC segments — since late 2026 most tracks offer only this.
    HlsAac,
}

/// The transcoding to fetch: full-length MPEG audio, progressive preferred.
fn pick_transcoding(track: &Value) -> Option<(String, StreamKind)> {
    let list = track.pointer("/media/transcodings")?.as_array()?;
    let full = |t: &&Value| !t.get("snipped").and_then(Value::as_bool).unwrap_or(false);
    let is = |t: &&Value, proto: &str| {
        t.pointer("/format/protocol").and_then(Value::as_str) == Some(proto)
            && t.pointer("/format/mime_type").and_then(Value::as_str) == Some("audio/mpeg")
    };
    list.iter()
        .filter(full)
        .find(|t| is(t, "progressive"))
        .map(|t| (t, StreamKind::Progressive))
        .or_else(|| list.iter().filter(full).find(|t| is(t, "hls")).map(|t| (t, StreamKind::HlsMp3)))
        .or_else(|| {
            let aac = |t: &&Value| {
                t.pointer("/format/protocol").and_then(Value::as_str) == Some("hls")
                    && t.pointer("/format/mime_type").and_then(Value::as_str).is_some_and(|m| m.starts_with("audio/mp4"))
            };
            // The best AAC preset offered (aac_160k for Go+ uploads, else aac_96k).
            let rate = |t: &&Value| t.get("preset").and_then(Value::as_str).and_then(|p| p.strip_prefix("aac_")?.strip_suffix('k')?.parse::<u32>().ok()).unwrap_or(0);
            list.iter().filter(full).filter(aac).max_by_key(rate).map(|t| (t, StreamKind::HlsAac))
        })
        .and_then(|(t, k)| Some((t.get("url")?.as_str()?.to_string(), k)))
}

/// Label releases served only as encrypted HLS (DRM): the plain `hls` entry they
/// still list answers 404 when signed. Not decrypted here — such tracks are played
/// from another source instead.
fn is_drm(track: &Value) -> bool {
    track
        .pointer("/media/transcodings")
        .and_then(Value::as_array)
        .is_some_and(|l| {
            l.iter().any(|t| {
                t.pointer("/format/protocol").and_then(Value::as_str).is_some_and(|p| p.contains("encrypted"))
            })
        })
}

/// Tracks that only play a 30 s preview (Go+) or are DRM-only are useless here.
fn playable(track: &Value) -> bool {
    track.get("policy").and_then(Value::as_str) != Some("SNIP") && !is_drm(track) && pick_transcoding(track).is_some()
}

fn to_candidate(track: &Value) -> Option<SearchCandidate> {
    let permalink = track.get("permalink_url")?.as_str()?;
    if !crate::valid_soundcloud_url(permalink) {
        return None;
    }
    let permalink = permalink.to_string();
    let title = track.get("title")?.as_str()?.to_string();
    let artist = track
        .pointer("/publisher_metadata/artist")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| track.pointer("/user/username").and_then(Value::as_str))
        .map(str::to_string);
    let uploader = track.pointer("/user/username").and_then(Value::as_str).map(str::to_string);
    let artwork = track
        .get("artwork_url")
        .and_then(Value::as_str)
        .or_else(|| track.pointer("/user/avatar_url").and_then(Value::as_str))
        .map(|u| u.replace("-large.", "-t500x500."))
        .filter(|u| is_sc_cdn_url(u));
    Some(SearchCandidate {
        external_id: permalink,
        provider_id: "soundcloud".to_string(),
        title,
        artist,
        duration_sec: track.get("duration").and_then(Value::as_f64).map(|ms| ms / 1000.0),
        channel_or_uploader: uploader,
        is_live: false,
        thumbnail_url: artwork,
        bitrate_kbps: Some(128),
        codec: Some("mp3".to_string()),
        description: None,
    })
}

pub(crate) async fn search(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let json = api_get("/search/tracks", &[("q", query), ("limit", "25")]).await?;
    Ok(json
        .get("collection")
        .and_then(Value::as_array)
        .map(|items| items.iter().filter(|t| playable(t)).filter_map(to_candidate).collect())
        .unwrap_or_default())
}

async fn resolve_track(permalink: &str) -> Result<Value, ProviderError> {
    api_get("/resolve", &[("url", permalink)]).await
}

pub(crate) async fn resolve(permalink: &str) -> Result<SearchCandidate, ProviderError> {
    let track = resolve_track(permalink).await?;
    to_candidate(&track).ok_or_else(|| ProviderError::NotFound(permalink.to_string()))
}

fn playable_candidates(json: &Value) -> Vec<SearchCandidate> {
    json.get("collection")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                // Charts wrap each item as {"track": {...}}.
                .map(|t| t.get("track").unwrap_or(t))
                .filter(|t| playable(t))
                .filter_map(to_candidate)
                .collect()
        })
        .unwrap_or_default()
}

/// Numeric track id behind a permalink (or an id that already is one).
async fn track_id(external_id: &str) -> Result<u64, ProviderError> {
    if let Ok(id) = external_id.parse::<u64>() {
        return Ok(id);
    }
    let track = resolve_track(external_id).await?;
    track.get("id").and_then(Value::as_u64).ok_or_else(|| ProviderError::NotFound(external_id.to_string()))
}

fn norm_name(s: &str) -> String {
    s.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect()
}

/// The artist's SoundCloud profile. With a `seed` track whose uploader *is* this
/// artist, that exact account is used; otherwise the best user match for `name`.
/// Tracks: their popular ones first, then the latest uploads.
pub async fn artist_profile(seed: Option<&str>, name: &str) -> Result<polyhrome_shared::ArtistProfile, ProviderError> {
    let want = norm_name(name);
    let mut user: Option<Value> = None;
    if let Some(p) = seed.filter(|p| crate::valid_soundcloud_url(p)) {
        if let Ok(t) = resolve_track(p).await {
            let u = t.get("user").cloned();
            let uname = u.as_ref().and_then(|u| u.get("username")).and_then(Value::as_str).unwrap_or("");
            if !want.is_empty() && norm_name(uname) == want {
                user = u;
            }
        }
    }
    if user.is_none() {
        let found = api_get("/search/users", &[("q", name), ("limit", "10")]).await?;
        let list = found.get("collection").and_then(Value::as_array).cloned().unwrap_or_default();
        // Only an account with this very name — never a look-alike.
        user = list
            .iter()
            .find(|u| u.get("username").and_then(Value::as_str).is_some_and(|n| norm_name(n) == want))
            .cloned();
    }
    let user = user.ok_or_else(|| ProviderError::NotFound(format!("SoundCloud: {name}")))?;
    let id = user.get("id").and_then(Value::as_u64).ok_or_else(|| ProviderError::NotFound(name.to_string()))?;
    let full = api_get(&format!("/users/{id}"), &[]).await.unwrap_or(user);

    let top = api_get(&format!("/users/{id}/toptracks"), &[("limit", "20")]).await;
    let latest = api_get(&format!("/users/{id}/tracks"), &[("limit", "50")]).await;
    let mut tracks = top.map(|j| playable_candidates(&j)).unwrap_or_default();
    for c in latest.map(|j| playable_candidates(&j)).unwrap_or_default() {
        if !tracks.iter().any(|t| t.external_id == c.external_id) {
            tracks.push(c);
        }
    }
    let followers = full.get("followers_count").and_then(Value::as_u64);
    Ok(polyhrome_shared::ArtistProfile {
        name: full.get("username").and_then(Value::as_str).unwrap_or(name).to_string(),
        avatar_url: full
            .get("avatar_url")
            .and_then(Value::as_str)
            .map(|u| u.replace("-large.", "-t500x500."))
            .filter(|u| is_sc_cdn_url(u)),
        subtitle: followers.map(|n| n.to_string()),
        tracks,
    })
}

/// Search-box autocomplete: what people type after `prefix`.
pub async fn suggest(prefix: &str) -> Result<Vec<String>, ProviderError> {
    let json = api_get("/search/queries", &[("q", prefix), ("limit", "8")]).await?;
    Ok(json
        .get("collection")
        .and_then(Value::as_array)
        .map(|items| items.iter().filter_map(|i| i.get("output")?.as_str().map(str::to_string)).collect())
        .unwrap_or_default())
}

/// SoundCloud's own "related tracks" for the wave.
pub(crate) async fn related(permalink: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let id = track_id(permalink).await?;
    let json = api_get(&format!("/tracks/{id}/related"), &[("limit", "50")]).await?;
    Ok(playable_candidates(&json))
}

/// What's trending right now, all genres — the wave's seed when there's no taste yet.
pub async fn trending() -> Result<Vec<SearchCandidate>, ProviderError> {
    let chart = api_get(
        "/charts",
        &[("kind", "trending"), ("genre", "soundcloud:genres:all-music"), ("limit", "50")],
    )
    .await
    .map(|json| playable_candidates(&json))
    .unwrap_or_default();
    if chart.len() >= 10 {
        return Ok(chart);
    }
    // The chart endpoint came back empty (seen 2026-10-29): a mix of popular-genre
    // searches instead, four genres picked by the clock so it varies between launches.
    // A new user (no likes yet) gets their whole home screen from this.
    const GENRES: [&str; 12] = [
        "hip hop", "pop hits", "phonk", "house", "drill", "r&b", "techno", "rap",
        "lofi", "edm", "dance hits", "indie",
    ];
    let k = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() / 600).unwrap_or(0) as usize;
    let q = |i: usize| GENRES[(k * 5 + i * 3) % GENRES.len()];
    let (a, b, c, d) = tokio::join!(search(q(0)), search(q(1)), search(q(2)), search(q(3)));
    let lists: Vec<Vec<SearchCandidate>> = [a, b, c, d].into_iter().filter_map(Result::ok).collect();
    if lists.is_empty() && chart.is_empty() {
        return Err(ProviderError::Network("SoundCloud is unreachable".into()));
    }
    let mut out = chart;
    let mut seen: std::collections::HashSet<String> = out.iter().map(|c| c.external_id.clone()).collect();
    for i in 0..lists.iter().map(Vec::len).max().unwrap_or(0) {
        for l in &lists {
            if let Some(c) = l.get(i) {
                if seen.insert(c.external_id.clone()) {
                    out.push(c.clone());
                }
            }
        }
    }
    Ok(out)
}

/// Positions (seconds) of the track's timed comments — people comment on the part
/// they came for, so their density is SoundCloud's "most replayed".
pub async fn comment_times(permalink: &str) -> Result<Vec<f64>, ProviderError> {
    let id = track_id(permalink).await?;
    let mut out = Vec::new();
    let mut offset = 0usize;
    // A few pages are plenty for a density curve.
    for _ in 0..3 {
        let off = offset.to_string();
        let json = api_get(
            &format!("/tracks/{id}/comments"),
            &[("limit", "200"), ("offset", off.as_str()), ("threaded", "0"), ("filter_replies", "1")],
        )
        .await?;
        let page = json.get("collection").and_then(Value::as_array).cloned().unwrap_or_default();
        out.extend(page.iter().filter_map(|c| c.get("timestamp")?.as_f64()).map(|ms| ms / 1000.0));
        if page.len() < 200 || json.get("next_href").is_none_or(Value::is_null) {
            break;
        }
        offset += page.len();
    }
    Ok(out)
}

/// A signed media URL for the track (short-lived, fetch right away).
pub(crate) async fn stream(permalink: &str) -> Result<(String, StreamKind), ProviderError> {
    let track = resolve_track(permalink).await?;
    if track.get("policy").and_then(Value::as_str) == Some("SNIP") {
        return Err(ProviderError::NotFound(format!("{permalink}: на SoundCloud только 30-секундное превью")));
    }
    if is_drm(&track) {
        return Err(ProviderError::NotFound(format!("{permalink}: на SoundCloud трек только под защитой (DRM)")));
    }
    let (transcoding, kind) =
        pick_transcoding(&track).ok_or_else(|| ProviderError::NotFound(format!("{permalink}: нет MP3-потока")))?;
    if !https_host_matches(&transcoding, &["soundcloud.com"]) {
        return Err(net("недопустимый хост transcoding"));
    }
    let id = client_id().await?;
    let resp = CLIENT
        .get(&transcoding)
        .query(&[("client_id", id.as_str())])
        .send()
        .await
        .map_err(net)?;
    let signed = read_json_limited(resp, 512 * 1024).await?;
    let url = signed
        .get("url")
        .and_then(Value::as_str)
        .ok_or_else(|| net("нет ссылки на поток"))?
        .to_string();
    if !is_sc_cdn_url(&url) {
        return Err(net("недопустимый хост потока"));
    }
    Ok((url, kind))
}

async fn read_m3u8_bounded(url: &str) -> Result<String, ProviderError> {
    if !is_sc_cdn_url(url) {
        return Err(net("недопустимый URL HLS-плейлиста"));
    }
    let resp = MEDIA_CLIENT.get(url).send().await.map_err(net)?;
    if !resp.status().is_success() {
        return Err(net(format!("HLS: HTTP {}", resp.status())));
    }
    read_text_limited(resp, MAX_M3U8_BYTES).await
}

fn hls_segments(playlist: &str, base: &str) -> Vec<String> {
    let Ok(base_url) = reqwest::Url::parse(base) else {
        return Vec::new();
    };
    playlist
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .filter_map(|l| base_url.join(l).ok().map(|u| u.to_string()))
        .take(MAX_HLS_SEGMENTS)
        .collect()
}

/// Writes the track (or its first `preview_seconds`) to `path` and returns the
/// container extension actually written (`"aac"` for remuxed ADTS, `"mp3"` for MPEG).
pub(crate) async fn download_to(
    permalink: &str,
    path: &std::path::Path,
    preview_seconds: Option<u32>,
) -> Result<&'static str, ProviderError> {
    use tokio::io::AsyncWriteExt;
    let (url, kind) = stream(permalink).await?;
    if !is_sc_cdn_url(&url) {
        return Err(net("недопустимый URL потока"));
    }
    let mut file = tokio::fs::File::create(path).await.map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
    // 128 kbps = 16 KB/s; a little extra so the clip isn't cut short.
    let byte_budget = preview_seconds.map(|s| s as u64 * 16_000 + 32_000);
    let mut written = 0u64;
    if kind == StreamKind::HlsAac {
        // fMP4 fragments → one ADTS stream (see `adts`).
        let m3u8 = read_m3u8_bounded(&url).await?;
        let (init, segs) = crate::adts::playlist(&m3u8, &url);
        let init_url = init
            .filter(|u| is_sc_cdn_url(u))
            .ok_or_else(|| net("нет допустимого init-сегмента"))?;
        let init_resp = MEDIA_CLIENT.get(&init_url).send().await.map_err(net)?;
        if !init_resp.status().is_success() {
            return Err(net(format!("init: HTTP {}", init_resp.status())));
        }
        let init = read_bytes_limited(init_resp, MAX_HLS_INIT_BYTES).await?;
        let remux = crate::adts::Remux::new(&init).ok_or_else(|| net("не AAC-поток"))?;
        for u in segs.into_iter().take(MAX_HLS_SEGMENTS) {
            if !is_sc_cdn_url(&u) {
                return Err(net("недопустимый URL сегмента HLS"));
            }
            let resp = MEDIA_CLIENT.get(&u).send().await.map_err(net)?;
            if !resp.status().is_success() {
                return Err(net(format!("поток: HTTP {}", resp.status())));
            }
            let seg_bytes = read_bytes_limited(resp, MAX_HLS_SEGMENT_BYTES).await?;
            let adts = remux.segment(&seg_bytes);
            if written.saturating_add(adts.len() as u64) > MAX_SC_DOWNLOAD_BYTES {
                return Err(net("поток превышает максимальный размер загрузки"));
            }
            file.write_all(&adts).await.map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            written += adts.len() as u64;
            if byte_budget.is_some_and(|b| written >= b) {
                break;
            }
        }
        file.flush().await.map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        if written == 0 {
            return Err(net("пустой поток"));
        }
        return Ok("aac");
    }
    let urls = match kind {
        StreamKind::Progressive => vec![url],
        StreamKind::HlsMp3 | StreamKind::HlsAac => {
            let m3u8 = read_m3u8_bounded(&url).await?;
            hls_segments(&m3u8, &url)
                .into_iter()
                .filter(|u| is_sc_cdn_url(u))
                .collect()
        }
    };
    'outer: for u in urls {
        if !is_sc_cdn_url(&u) {
            return Err(net("недопустимый URL сегмента"));
        }
        let mut req = MEDIA_CLIENT.get(&u);
        if let (Some(b), StreamKind::Progressive) = (byte_budget, &kind) {
            req = req.header(reqwest::header::RANGE, format!("bytes=0-{}", b - 1));
        }
        let mut resp = req.send().await.map_err(net)?;
        if !resp.status().is_success() {
            return Err(net(format!("поток: HTTP {}", resp.status())));
        }
        while let Some(chunk) = resp.chunk().await.map_err(net)? {
            if written.saturating_add(chunk.len() as u64) > MAX_SC_DOWNLOAD_BYTES {
                return Err(net("поток превышает максимальный размер загрузки"));
            }
            file.write_all(&chunk).await.map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            written += chunk.len() as u64;
            if byte_budget.is_some_and(|b| written >= b) {
                break 'outer;
            }
        }
    }
    file.flush().await.map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
    if written == 0 {
        return Err(net("пустой поток"));
    }
    Ok("mp3")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn client_id_extraction() {
        let js = r#"foo({client_id:"pmagYZKQF6mRtNmtRzPkXSQJ76jYHLN8",env:"x"})"#;
        assert_eq!(find_client_id(js).as_deref(), Some("pmagYZKQF6mRtNmtRzPkXSQJ76jYHLN8"));
        // Must skip non-quoted occurrences like `e.client_id` and keep scanning!
        let js_with_prop = r#"var x=e.client_id;a.client_id=t;foo({client_id:"pmagYZKQF6mRtNmtRzPkXSQJ76jYHLN8"})"#;
        assert_eq!(find_client_id(js_with_prop).as_deref(), Some("pmagYZKQF6mRtNmtRzPkXSQJ76jYHLN8"));
        assert_eq!(find_client_id(r#"client_id:"short""#), None);
        let html = r#"<script crossorigin src="https://a-v2.sndcdn.com/assets/0-abc.js"></script><script crossorigin src="https://x.com/y.js">"#;
        assert_eq!(script_urls(html), vec!["https://a-v2.sndcdn.com/assets/0-abc.js"]);
    }

    #[test]
    fn sc_cdn_url_validation_rejects_ssrf_targets() {
        assert!(is_sc_cdn_url("https://cf-hls-media.sndcdn.com/media/1/seg.m4s"));
        assert!(is_sc_cdn_url("https://api-v2.soundcloud.com/media/abc"));
        assert!(is_sc_cdn_url("https://playback.media-streaming.soundcloud.cloud/a/b.m4s"));
        assert!(!is_sc_cdn_url("https://127.0.0.1/secret"));
        assert!(!is_sc_cdn_url("https://100.64.0.1:8091/admin"));
        assert!(!is_sc_cdn_url("https://169.254.169.254/latest/meta-data"));
        assert!(!is_sc_cdn_url("https://evil.com/seg.mp3"));
        assert!(!is_sc_cdn_url("https://d123456.cloudfront.net/seg.mp3"));
        assert!(!is_sc_cdn_url("http://cf-hls-media.sndcdn.com/seg.mp3"));
        assert!(!is_sc_cdn_url("https://cf-hls-media.sndcdn.com:8080/seg.mp3"));
    }

    #[test]
    fn saved_id_path_uses_private_user_dir_not_shared_tmp() {
        if let Some(p) = saved_id_path() {
            let shared_tmp = std::env::temp_dir().join("polyhrome-sc-client-id.txt");
            assert_ne!(p, shared_tmp, "client_id cache must never live in predictable shared temp dir");
        }
    }

    #[test]
    fn transcoding_prefers_full_progressive_mp3() {
        let t = json!({"policy": "MONETIZE", "media": {"transcodings": [
            {"url": "hls-aac", "snipped": false, "format": {"protocol": "hls", "mime_type": "audio/mp4; codecs=\"mp4a.40.2\""}},
            {"url": "hls-mp3", "snipped": false, "format": {"protocol": "hls", "mime_type": "audio/mpeg"}},
            {"url": "prog", "snipped": false, "format": {"protocol": "progressive", "mime_type": "audio/mpeg"}}
        ]}});
        assert_eq!(pick_transcoding(&t), Some(("prog".into(), StreamKind::Progressive)));
        let snip = json!({"policy": "SNIP", "media": {"transcodings": [
            {"url": "p", "snipped": true, "format": {"protocol": "progressive", "mime_type": "audio/mpeg"}}]}});
        assert!(!playable(&snip));
        let drm = json!({"policy": "MONETIZE", "media": {"transcodings": [
            {"url": "e", "snipped": false, "format": {"protocol": "ctr-encrypted-hls", "mime_type": "audio/mp4"}},
            {"url": "h", "snipped": false, "format": {"protocol": "hls", "mime_type": "audio/mpeg"}}]}});
        assert!(!playable(&drm));
    }

    #[test]
    fn hls_relative_segments() {
        let pl = "#EXTM3U\n#EXTINF:10,\nseg1.mp3\n#EXTINF:10,\nhttps://cdn/seg2.mp3\n";
        assert_eq!(hls_segments(pl, "https://cdn/a/list.m3u8"), vec!["https://cdn/a/seg1.mp3", "https://cdn/seg2.mp3"]);
        // Pathless URL with query must NOT turn relative segment into another host's authority!
        let hijack = hls_segments("#EXTM3U\n127.0.0.1:8093/x\n", "https://cf-hls-media.sndcdn.com?q=1");
        assert_eq!(hijack, vec!["https://cf-hls-media.sndcdn.com/127.0.0.1:8093/x"]);
    }

    /// `cargo test -p polyhrome-provider-soundcloud native -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn live_search_and_clip() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let found = search("lil peep ghost boy").await.unwrap();
            println!("found {}: {:?}", found.len(), found.iter().take(3).map(|c| (&c.title, &c.artist, c.duration_sec)).collect::<Vec<_>>());
            let path = std::env::temp_dir().join("poly-sc-clip.mp3");
            download_to(&found[0].external_id, &path, Some(12)).await.unwrap();
            println!("clip bytes: {}", std::fs::metadata(&path).unwrap().len());
        });
    }

    /// `cargo test -p polyhrome-provider-soundcloud live_wave -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn live_wave_and_comments() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let url = "https://soundcloud.com/lil_peep/ghost-boy";
            let rel = related(url).await.unwrap();
            println!("related {}: {:?}", rel.len(), rel.iter().take(3).map(|c| &c.title).collect::<Vec<_>>());
            let tr = trending().await.unwrap();
            println!("trending {}: {:?}", tr.len(), tr.iter().take(3).map(|c| &c.title).collect::<Vec<_>>());
            let times = comment_times(url).await.unwrap();
            println!("comments {}", times.len());
            assert!(!rel.is_empty() && !tr.is_empty() && times.len() > 20);
        });
    }
}

/// Every track of a listing as (candidate, playable here). Label tracks are often
/// DRM-only on SoundCloud: they are kept (marked unplayable) so an import can find
/// them elsewhere instead of silently dropping them.
fn all_candidates(items: &[Value]) -> Vec<(SearchCandidate, bool)> {
    items
        .iter()
        // Likes / charts wrap each item as {"track": {...}}; liked playlists are skipped.
        .filter_map(|t| if t.get("kind").and_then(Value::as_str) == Some("track") { Some(t) } else { t.get("track") })
        .filter_map(|t| to_candidate(t).map(|c| (c, playable(t))))
        .collect()
}

/// A SoundCloud link to import: a playlist/album (set), a user's likes
/// (`soundcloud.com/<user>/likes`), a user's tracks, or one track →
/// (title, [(track, playable here)]).
pub async fn collection(url: &str, limit: usize) -> Result<(String, Vec<(SearchCandidate, bool)>), ProviderError> {
    let likes = url.trim_end_matches('/').ends_with("/likes");
    let base = if likes { url.trim_end_matches('/').trim_end_matches("/likes") } else { url };
    let item = api_get("/resolve", &[("url", base)]).await?;
    let kind = item.get("kind").and_then(Value::as_str).unwrap_or("");
    let name = |k: &str| item.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    match kind {
        "playlist" | "system-playlist" => {
            let title = name("title");
            let tracks = item.get("tracks").and_then(Value::as_array).cloned().unwrap_or_default();
            // Sets list only the first few tracks in full; the rest come as bare ids.
            let mut full: Vec<Value> = Vec::new();
            let mut missing: Vec<String> = Vec::new();
            for t in tracks.iter().take(limit) {
                if t.get("title").is_some() {
                    full.push(t.clone());
                } else if let Some(id) = t.get("id").and_then(Value::as_u64) {
                    missing.push(id.to_string());
                }
            }
            for chunk in missing.chunks(50) {
                let ids = chunk.join(",");
                if let Ok(Value::Array(more)) = api_get("/tracks", &[("ids", ids.as_str())]).await {
                    full.extend(more);
                }
            }
            // Keep the set's order.
            let order: Vec<u64> = tracks.iter().filter_map(|t| t.get("id").and_then(Value::as_u64)).collect();
            full.sort_by_key(|t| t.get("id").and_then(Value::as_u64).and_then(|id| order.iter().position(|x| *x == id)).unwrap_or(usize::MAX));
            Ok((title, all_candidates(&full)))
        }
        "user" => {
            let id = item.get("id").and_then(Value::as_u64).ok_or_else(|| ProviderError::NotFound(url.to_string()))?;
            let who = name("username");
            let lim = limit.min(200).to_string();
            let (title, path) = if likes {
                (format!("Лайки {who}"), format!("/users/{id}/likes"))
            } else {
                (format!("Треки {who}"), format!("/users/{id}/tracks"))
            };
            let json = api_get(&path, &[("limit", lim.as_str())]).await?;
            let items = json.get("collection").and_then(Value::as_array).cloned().unwrap_or_default();
            Ok((title, all_candidates(&items)))
        }
        "track" => Ok((name("title"), all_candidates(std::slice::from_ref(&item)))),
        _ => Err(ProviderError::NotFound(url.to_string())),
    }
}

