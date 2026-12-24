//! Rust core for the Flutter app: search across sources and a local audio proxy.
//!
//! The player (just_audio / ExoPlayer) only ever plays `http://127.0.0.1:<port>/t/<src>/<hex id>`.
//! The proxy resolves a fresh stream for every request it can't serve from its short-lived
//! cache, so a long pause or a network switch never leaves the player holding a dead URL:
//! - SoundCloud HLS → 302 to the signed playlist (ExoPlayer plays HLS itself);
//! - SoundCloud progressive / YouTube → bytes are relayed with the client's Range header
//!   (seeking works) and, for YouTube, the User-Agent the URL is bound to. A 403/410 from
//!   upstream means the URL expired: resolve again once and retry.

use std::collections::{HashMap, VecDeque};
use std::sync::{LazyLock, Mutex, OnceLock};
use std::time::{Duration, Instant};

use futures_util::StreamExt;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// A track as the Flutter UI sees it.
#[derive(Debug, Clone)]
pub struct Track {
    pub source: String,
    pub id: String,
    pub title: String,
    pub artist: String,
    pub artwork: Option<String>,
    pub duration_sec: f64,
    /// Local proxy URL the player opens.
    pub url: String,
}

pub(crate) static RT: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    let workers = if cfg!(target_os = "windows") { 2 } else { 4 };
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(workers)
        .max_blocking_threads(8)
        .enable_all()
        .build()
        .expect("tokio runtime")
});
static PORT: OnceLock<u16> = OnceLock::new();
static START_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));
static SUBST_TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static PROXY_TOKEN: LazyLock<String> = LazyLock::new(|| {
    use rand::RngCore;
    let mut b = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut b);
    b.iter().map(|x| format!("{x:02x}")).collect()
});
static HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .read_timeout(Duration::from_secs(30))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 5 {
                return attempt.error("too many redirects");
            }
            if !is_safe_redirect_url(attempt.url()) {
                return attempt.error("blocked redirect target");
            }
            attempt.follow()
        }))
        .build()
        .expect("http client")
});
static HLS_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .read_timeout(Duration::from_secs(30))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 5 {
                return attempt.error("too many redirects");
            }
            if !is_allowed_hls_url(attempt.url().as_str()) {
                return attempt.error("blocked HLS redirect target");
            }
            attempt.follow()
        }))
        .build()
        .expect("hls http client")
});
static LOCAL_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .no_proxy()
        .connect_timeout(Duration::from_secs(5))
        .read_timeout(Duration::from_secs(30))
        .build()
        .expect("local http client")
});
static PROXY_CONN_LIMIT: LazyLock<std::sync::Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| std::sync::Arc::new(tokio::sync::Semaphore::new(64)));
static DOWNLOAD_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static REPAIR_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static EVICT_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

const MAX_HLS_SEGMENTS: usize = 1200;
const MAX_HLS_INIT_BYTES: usize = 2 * 1024 * 1024;
const MAX_HLS_PLAYLIST_BYTES: usize = 512 * 1024;
const MAX_HLS_MP3_ASSEMBLE_BYTES: usize = 25 * 1024 * 1024;

#[derive(Clone)]
struct Resolved {
    url: String,
    user_agent: Option<String>,
    referer: Option<String>,
    hls: bool,
    at: Instant,
}
static RESOLVED: LazyLock<Mutex<HashMap<String, Resolved>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
const FRESH_FOR: Duration = Duration::from_secs(10 * 60);
const MAX_RESOLVED: usize = 256;
const MAX_SUBST: usize = 2048;
const MAX_AAC_LAYOUTS: usize = 64;
/// What every track the UI got is (source:id → title, artist, duration): the proxy only
/// sees source + id, and needs the song's name to find another copy of it.
static META: LazyLock<Mutex<HashMap<String, (String, String, f64)>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
/// source:id that wouldn't play → the copy that plays instead (for this run), bounded LRU.
static SUBST: LazyLock<Mutex<VecDeque<(String, (String, String))>>> = LazyLock::new(|| Mutex::new(VecDeque::new()));
/// Recommended loudness adjustment gain in dB (`-loudnessDb` / ReplayGain Track) per `"source:id"`.
static LOUDNESS_GAIN: LazyLock<Mutex<HashMap<String, f64>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
/// Small LRU caches populated by `X-Poly-Prewarm: 1` for instant track transitions.
static SEG0_CACHE: LazyLock<Mutex<VecDeque<(String, Vec<u8>)>>> = LazyLock::new(|| Mutex::new(VecDeque::new()));
static CHUNK0_CACHE: LazyLock<Mutex<VecDeque<(String, u64, String, Vec<u8>)>>> = LazyLock::new(|| Mutex::new(VecDeque::new()));
/// Assembled HLS MP3 tracks (ID3 transport tags stripped + full Xing/Info TOC) so live
/// SoundCloud MP3 HLS streams support byte-range seeking and exact duration on Android/Desktop.
static HLS_MP3_CACHE: LazyLock<Mutex<VecDeque<(String, std::sync::Arc<Vec<u8>>, Instant)>>> =
    LazyLock::new(|| Mutex::new(VecDeque::new()));
const MAX_HLS_MP3_ITEMS: usize = 6;
const MAX_HLS_MP3_BYTES: usize = 48 * 1024 * 1024;
const MAX_PROXY_ERRS: usize = 128;
const PROXY_ERR_TTL: Duration = Duration::from_secs(120);
/// Bounded recent proxy playback errors `(source:id, code, detail, at)` queried by
/// Android ExoPlayer / Flutter via `GET /e/<tok>/<src>/<hex_id>`.
static LAST_PROXY_ERR: LazyLock<Mutex<VecDeque<(String, String, String, Instant)>>> =
    LazyLock::new(|| Mutex::new(VecDeque::new()));

fn contains_word(haystack: &str, word: &str) -> bool {
    let bytes = haystack.as_bytes();
    let wlen = word.len();
    let mut start = 0;
    while let Some(pos) = haystack[start..].find(word) {
        let abs = start + pos;
        let before_ok = abs == 0 || !bytes[abs - 1].is_ascii_alphanumeric();
        let after = abs + wlen;
        let after_ok = after >= bytes.len() || !bytes[after].is_ascii_alphanumeric();
        if before_ok && after_ok {
            return true;
        }
        start = abs + 1;
    }
    false
}

/// Joins an error and its causal source chain so OS/DNS/TLS/proxy details are
/// preserved for deterministic error classification.
pub(crate) fn format_err_chain(err: &(dyn std::error::Error + 'static)) -> String {
    let mut out = err.to_string();
    let mut cur = err.source();
    while let Some(src) = cur {
        let part = src.to_string();
        if !part.is_empty() && !out.contains(&part) {
            out.push_str(": ");
            out.push_str(&part);
        }
        cur = src.source();
    }
    out
}

pub(crate) fn redact_proxy_token(s: &str) -> String {
    let tok = PROXY_TOKEN.as_str();
    if tok.is_empty() || !s.contains(tok) {
        s.to_string()
    } else {
        s.replace(tok, "<redacted>")
    }
}

pub(crate) fn is_unsafe_local_path(p: &str) -> bool {
    if p.is_empty() || p.contains('\0') {
        return true;
    }
    let bytes = p.as_bytes();
    if bytes.len() >= 2
        && matches!(bytes[0], b'\\' | b'/')
        && matches!(bytes[1], b'\\' | b'/')
    {
        return true;
    }
    let norm = p.replace('\\', "/");
    if norm.starts_with("//") || norm.starts_with("/??/") {
        return true;
    }
    norm.split('/').any(|seg| {
        let rest = if seg.len() >= 2
            && seg.as_bytes()[0].is_ascii_alphabetic()
            && seg.as_bytes()[1] == b':'
        {
            &seg[2..]
        } else {
            seg
        };
        rest == ".."
    })
}

fn is_non_global_ip(ip: std::net::IpAddr) -> bool {
    match ip {
        std::net::IpAddr::V4(v4) => {
            let o = v4.octets();
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_unspecified()
                || v4.is_multicast()
                || o[0] == 0
                || (o[0] == 100 && (o[1] & 0xC0) == 64)
        }
        std::net::IpAddr::V6(v6) => {
            let s = v6.segments();
            v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || (s[0] & 0xFE00) == 0xFC00
                || (s[0] & 0xFFC0) == 0xFE80
                || v6
                    .to_ipv4_mapped()
                    .is_some_and(|v4| is_non_global_ip(std::net::IpAddr::V4(v4)))
        }
    }
}

fn parse_ip_host_str(host: &str) -> Option<std::net::IpAddr> {
    if let Ok(v4) = host.parse::<std::net::Ipv4Addr>() {
        return Some(std::net::IpAddr::V4(v4));
    }
    let v6_str = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')).unwrap_or(host);
    if let Ok(v6) = v6_str.parse::<std::net::Ipv6Addr>() {
        return Some(std::net::IpAddr::V6(v6));
    }
    None
}

pub(crate) fn is_safe_redirect_url(url: &reqwest::Url) -> bool {
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
        return false;
    }
    if url.port().is_some_and(|p| p != 443) {
        return false;
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    let h = host.trim_end_matches('.').to_ascii_lowercase();
    if h.is_empty()
        || h == "localhost"
        || h.ends_with(".localhost")
        || h.ends_with(".local")
        || h.ends_with(".internal")
        || h.ends_with(".arpa")
    {
        return false;
    }
    if let Some(ip) = parse_ip_host_str(&h) {
        return !is_non_global_ip(ip);
    }
    h.contains('.')
}

pub(crate) fn is_allowed_hls_url(url: &str) -> bool {
    let Some(host) = https_host(url) else {
        return false;
    };
    let Ok(parsed) = reqwest::Url::parse(url) else {
        return false;
    };
    if !is_safe_redirect_url(&parsed) {
        return false;
    }
    let Some(p_host) = parsed.host_str() else {
        return false;
    };
    if parse_ip_host_str(p_host).is_some() {
        return false;
    }
    let p_host = p_host.trim_end_matches('.').to_ascii_lowercase();
    if p_host != host {
        return false;
    }
    host_is(&host, "sndcdn.com")
        || host_is(&host, "soundcloud.com")
        || host_is(&host, "soundcloud.cloud")
        || host_is(&host, "cloudfront.net")
}

pub(crate) fn is_loopback_url(url: &str) -> bool {
    let Ok(parsed) = reqwest::Url::parse(url) else {
        return false;
    };
    let Some(host) = parsed.host_str() else {
        return false;
    };
    let h = host.trim_end_matches('.');
    if h.eq_ignore_ascii_case("localhost") {
        return true;
    }
    match parse_ip_host_str(h) {
        Some(std::net::IpAddr::V4(v4)) => v4.is_loopback(),
        Some(std::net::IpAddr::V6(v6)) => {
            v6.is_loopback() || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
        }
        None => false,
    }
}

pub(crate) fn classify_error_code(
    source: &str,
    status: Option<u16>,
    err_text: &str,
    had_byte0_stall: bool,
) -> &'static str {
    let lower = err_text.to_lowercase();
    let is_yt = source.eq_ignore_ascii_case("youtube");

    // 1. Offline / DNS failures
    if lower.contains("dns error")
        || lower.contains("failed to lookup")
        || lower.contains("nodename nor servname")
        || lower.contains("name or service not known")
        || lower.contains("network is unreachable")
        || lower.contains("no route to host")
        || lower.contains("os error 11001")
        || lower.contains("os error 10051")
        || lower.contains("os error 10065")
        || lower.contains("no such host is known")
        || lower.contains("temporary failure in name resolution")
        || lower.contains("getaddrinfo")
    {
        return "no_internet";
    }

    // 2. Upstream/system proxy failures
    if status == Some(407)
        || lower.contains("proxy")
        || lower.contains("tunnel")
        || lower.contains("socks")
        || (lower.contains("127.0.0.1")
            && (lower.contains("refused")
                || lower.contains("10061")
                || lower.contains("error trying to connect")))
    {
        return "proxy_error";
    }

    // 3. YouTube VPN IP bot-check or 403/429 rejection after fresh resolve retry
    let looks_like_bot_check = lower.contains("login_required")
        || lower.contains("not a bot")
        || lower.contains("sign in")
        || lower.contains("войдите")
        || lower.contains("просит войти")
        || lower.contains("не робот")
        || lower.contains("антибот")
        || lower.contains("confirm you")
        || lower.contains("bot check")
        || lower.contains("bot_check")
        || contains_word(&lower, "bot");
    if looks_like_bot_check || (is_yt && matches!(status, Some(403 | 429))) {
        return "vpn_blocked";
    }

    // 4. YouTube ISP DPI block / throttle (byte-0 stall, TLS/TCP reset, timeout)
    if is_yt
        && (had_byte0_stall
            || lower.contains("timeout")
            || lower.contains("timed out")
            || lower.contains("connection reset")
            || lower.contains("reset by peer")
            || lower.contains("unexpected eof")
            || lower.contains("early eof")
            || lower.contains("broken pipe")
            || contains_word(&lower, "tls")
            || lower.contains("rustls")
            || lower.contains("handshake")
            || lower.contains("10054")
            || lower.contains("10053")
            || lower.contains("connection closed before message completed")
            || lower.contains("stream failed before first byte"))
    {
        return "dpi_blocked";
    }

    // 5. Upstream server 5xx errors (must precede geo_or_unavailable because "503 Service Unavailable" contains "unavailable")
    if matches!(status, Some(500 | 502 | 503 | 504 | 520..=529))
        || lower.contains("service unavailable")
        || lower.contains("bad gateway")
        || lower.contains("internal server error")
        || lower.contains("gateway timeout")
    {
        return "source_down";
    }

    // 6. Geo-block / removed / private / unavailable track
    if matches!(status, Some(404 | 410))
        || lower.contains("unavailable")
        || lower.contains("недоступ")
        || lower.contains("private")
        || lower.contains("removed")
        || lower.contains("age-restricted")
        || lower.contains("age restricted")
        || lower.contains("age_restricted")
        || lower.contains("age gate")
        || lower.contains("confirm your age")
        || lower.contains("возраст")
        || contains_word(&lower, "age")
        || lower.contains("region")
        || lower.contains("country")
        || lower.contains("copyright")
        || lower.contains("playableinembed")
        || lower.contains("unplayable")
        || lower.contains("not found")
        || lower.contains("preview only")
        || contains_word(&lower, "drm")
        || lower.contains("catalog-only")
        || lower.contains("bad youtube id")
        || lower.contains("bad bandcamp")
        || lower.contains("bad soundcloud")
        || lower.contains("bad external")
    {
        return "geo_or_unavailable";
    }

    // 7. General timeout on non-YouTube sources
    if status == Some(408) || lower.contains("timeout") || lower.contains("timed out") {
        return "timeout";
    }

    "unknown"
}

fn sanitize_err_detail(raw: &str) -> String {
    let raw = redact_proxy_token(raw);
    let mut out = String::with_capacity(raw.len().min(240));
    let mut last_space = false;
    for ch in raw.chars() {
        let c = if ch == '\r' || ch == '\n' || ch == '\t' { ' ' } else { ch };
        if c == ' ' {
            if !last_space && !out.is_empty() {
                out.push(' ');
                last_space = true;
            }
        } else {
            out.push(c);
            last_space = false;
        }
        if out.len() >= 240 {
            break;
        }
    }
    out.trim().to_string()
}

pub(crate) fn record_proxy_err(source: &str, id: &str, code: &str, detail: &str) {
    let key = format!("{source}:{id}");
    let clean = sanitize_err_detail(detail);
    let mut q = LAST_PROXY_ERR.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _, _, at)| k != &key && at.elapsed() < PROXY_ERR_TTL);
    while q.len() >= MAX_PROXY_ERRS {
        q.pop_front();
    }
    q.push_back((key, code.to_string(), clean, Instant::now()));
}

pub(crate) fn get_proxy_err(source: &str, id: &str) -> Option<(String, String)> {
    let key = format!("{source}:{id}");
    let mut q = LAST_PROXY_ERR.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(_, _, _, at)| at.elapsed() < PROXY_ERR_TTL);
    q.iter()
        .rev()
        .find(|(k, _, _, _)| k == &key)
        .map(|(_, code, detail, _)| (code.clone(), detail.clone()))
}

fn clear_proxy_err(source: &str, id: &str) {
    let key = format!("{source}:{id}");
    let mut q = LAST_PROXY_ERR.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _, _, _)| k != &key);
}

fn http_status_for_error_code(code: &str) -> (u16, &'static str) {
    match code {
        "geo_or_unavailable" => (404, "Not Found"),
        "vpn_blocked" => (403, "Forbidden"),
        "timeout" | "dpi_blocked" => (504, "Gateway Timeout"),
        "no_internet" | "source_down" => (503, "Service Unavailable"),
        _ => (502, "Bad Gateway"),
    }
}

async fn write_proxy_error(
    sock: &mut TcpStream,
    status_code: u16,
    reason: &str,
    source: &str,
    id: &str,
    code: &str,
    detail: &str,
) -> anyhow::Result<()> {
    let clean_detail = sanitize_err_detail(detail);
    record_proxy_err(source, id, code, &clean_detail);
    let body = if clean_detail.is_empty() {
        format!("[poly:{code}] {reason}")
    } else {
        format!("[poly:{code}] {clean_detail}")
    };
    let resp = format!(
        "HTTP/1.1 {status_code} {reason}\r\nX-Poly-Error-Code: {code}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    sock.write_all(resp.as_bytes()).await?;
    Ok(())
}

async fn read_bounded_body_snippet(resp: reqwest::Response, max_bytes: usize) -> String {
    let mut out = Vec::with_capacity(max_bytes.min(512));
    let mut stream = resp.bytes_stream();
    let _ = tokio::time::timeout(Duration::from_secs(2), async {
        while let Some(item) = stream.next().await {
            let Ok(chunk) = item else { break };
            let rem = max_bytes.saturating_sub(out.len());
            if rem == 0 {
                break;
            }
            let take = rem.min(chunk.len());
            out.extend_from_slice(&chunk[..take]);
            if out.len() >= max_bytes {
                break;
            }
        }
    })
    .await;
    sanitize_err_detail(&String::from_utf8_lossy(&out))
}

static SUBST_IO_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

fn subst_get(key: &str) -> Option<(String, String)> {
    let mut q = SUBST.lock().unwrap_or_else(|p| p.into_inner());
    let pos = q.iter().position(|(k, _)| k == key)?;
    let entry = q.remove(pos)?;
    let val = entry.1.clone();
    q.push_back(entry);
    Some(val)
}

fn subst_put(key: String, val: (String, String)) {
    let mut q = SUBST.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _)| k != &key);
    while q.len() >= MAX_SUBST {
        q.pop_front();
    }
    q.push_back((key, val));
}

fn subst_remove(key: &str) {
    let mut q = SUBST.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _)| k != key);
}

fn subst_cache_path() -> Option<std::path::PathBuf> {
    Some(OFFLINE_DIR.get()?.parent()?.join("subst_cache.json"))
}

fn load_subst_from_path(path: &std::path::Path) {
    let Ok(bytes) = std::fs::read(path) else {
        return;
    };
    let Ok(entries) = serde_json::from_slice::<Vec<(String, (String, String))>>(&bytes) else {
        return;
    };
    let mut q = SUBST.lock().unwrap_or_else(|p| p.into_inner());
    for (key, (ts, ti)) in entries {
        let Some((os, oi)) = key.split_once(':') else {
            continue;
        };
        if !is_valid_track_id(os, oi)
            || !is_valid_track_id(&ts, &ti)
            || ts == "spotify"
            || (os == ts && oi == ti)
        {
            continue;
        }
        q.retain(|(k, _)| k != &key);
        while q.len() >= MAX_SUBST {
            q.pop_front();
        }
        q.push_back((key, (ts, ti)));
    }
}

fn load_subst_disk() {
    let Some(path) = subst_cache_path() else {
        return;
    };
    let _io = SUBST_IO_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    load_subst_from_path(&path);
}

#[cfg(windows)]
fn atomic_replace_file(src: &std::path::Path, dst: &std::path::Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
    const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
    extern "system" {
        fn MoveFileExW(
            lpExistingFileName: *const u16,
            lpNewFileName: *const u16,
            dwFlags: u32,
        ) -> i32;
    }
    let src_w: Vec<u16> = src.as_os_str().encode_wide().chain(Some(0)).collect();
    let dst_w: Vec<u16> = dst.as_os_str().encode_wide().chain(Some(0)).collect();
    let ok = unsafe {
        MoveFileExW(
            src_w.as_ptr(),
            dst_w.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    };
    if ok != 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

#[cfg(not(windows))]
fn atomic_replace_file(src: &std::path::Path, dst: &std::path::Path) -> std::io::Result<()> {
    std::fs::rename(src, dst)
}

fn flush_subst_to_path(path: &std::path::Path) {
    let snapshot: Vec<(String, (String, String))> = {
        let q = SUBST.lock().unwrap_or_else(|p| p.into_inner());
        q.iter().cloned().collect()
    };
    let Ok(json) = serde_json::to_vec(&snapshot) else {
        return;
    };
    let Some(parent) = path.parent() else {
        return;
    };
    let _ = std::fs::create_dir_all(parent);
    let seq = SUBST_TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("subst_cache.json");
    let tmp = parent.join(format!("{file_name}.tmp.{}.{seq}", std::process::id()));
    if std::fs::write(&tmp, &json).is_ok() {
        if atomic_replace_file(&tmp, path).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
    } else {
        let _ = std::fs::remove_file(&tmp);
    }
}

fn flush_subst_cache_blocking() {
    let Some(path) = subst_cache_path() else {
        return;
    };
    let _io = SUBST_IO_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    flush_subst_to_path(&path);
}

pub(crate) async fn flush_subst_cache() {
    let _ = tokio::task::spawn_blocking(flush_subst_cache_blocking).await;
}

pub(crate) fn remember_substitution(
    orig_source: &str,
    orig_id: &str,
    target_source: &str,
    target_id: &str,
) {
    if !is_valid_track_id(orig_source, orig_id)
        || !is_valid_track_id(target_source, target_id)
        || target_source == "spotify"
        || (orig_source == target_source && orig_id == target_id)
    {
        return;
    }
    subst_put(
        format!("{orig_source}:{orig_id}"),
        (target_source.to_string(), target_id.to_string()),
    );
}

pub(crate) fn make_spotify_track(
    id: String,
    title: String,
    artist: String,
    artwork: Option<String>,
    duration_sec: f64,
) -> Track {
    let artwork = artwork.filter(|a| https_host(a).is_some_and(|h| is_allowed_art_host(&h)));
    let clip = |s: String| s.chars().filter(|c| !c.is_control()).take(200).collect::<String>();
    let artist_clean = clip(artist);
    let dur = if duration_sec.is_finite() && duration_sec > 0.0 {
        Some(duration_sec)
    } else {
        None
    };
    to_track(polyhrome_shared::SearchCandidate {
        provider_id: "spotify".to_string(),
        external_id: id,
        title: clip(title),
        artist: (!artist_clean.trim().is_empty()).then_some(artist_clean),
        thumbnail_url: artwork,
        duration_sec: dur,
        channel_or_uploader: None,
        is_live: false,
        bitrate_kbps: None,
        codec: None,
        description: None,
    })
}

fn seg0_get(key: &str) -> Option<Vec<u8>> {
    SEG0_CACHE
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .iter()
        .find(|(k, _)| k == key)
        .map(|(_, b)| b.clone())
}

fn seg0_put(key: String, data: Vec<u8>) {
    if data.is_empty() || data.len() > 2 * 1024 * 1024 {
        return;
    }
    let mut q = SEG0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _)| k != &key);
    while q.len() >= 6 {
        q.pop_front();
    }
    q.push_back((key, data));
}

fn chunk0_get(key: &str) -> Option<(u64, String, Vec<u8>)> {
    CHUNK0_CACHE
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .iter()
        .find(|(k, _, _, _)| k == key)
        .map(|(_, total, ctype, b)| (*total, ctype.clone(), b.clone()))
}

fn chunk0_put(key: String, total: u64, ctype: String, data: Vec<u8>) {
    if data.is_empty() || data.len() > 1024 * 1024 {
        return;
    }
    let mut q = CHUNK0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _, _, _)| k != &key);
    while q.len() >= 6 {
        q.pop_front();
    }
    q.push_back((key, total, ctype, data));
}

fn parse_replaygain_text(s: &str) -> Option<f64> {
    let trimmed = s.trim();
    let num_part = trimmed
        .split_whitespace()
        .next()
        .unwrap_or(trimmed)
        .trim_end_matches(|c: char| c.is_ascii_alphabetic() || c.is_whitespace());
    num_part.parse::<f64>().ok().filter(|v| v.is_finite() && (-24.0..=24.0).contains(v))
}

fn file_loudness_gain(path: &std::path::Path) -> Option<f64> {
    use lofty::file::TaggedFileExt;
    let Ok(f) = lofty::read_from_path(path) else {
        return None;
    };
    let mut album_gain: Option<f64> = None;
    for tag in f.tags() {
        for item in tag.items() {
            let k = format!("{:?}", item.key()).to_ascii_lowercase();
            let Some(val) = item.value().text() else {
                continue;
            };
            if k.contains("replaygain") && k.contains("track") && k.contains("gain") {
                if let Some(g) = parse_replaygain_text(val) {
                    return Some(g);
                }
            } else if k.contains("r128_track_gain") {
                if let Ok(q78) = val.trim().parse::<f64>() {
                    let db = q78 / 256.0;
                    if db.is_finite() && (-24.0..=24.0).contains(&db) {
                        return Some(db);
                    }
                }
            } else if album_gain.is_none() && k.contains("replaygain") && k.contains("album") && k.contains("gain") {
                album_gain = parse_replaygain_text(val);
            }
        }
    }
    album_gain
}

fn put_loudness_gain(key: String, gain_db: f64) {
    if !gain_db.is_finite() {
        return;
    }
    let mut m = LOUDNESS_GAIN.lock().unwrap_or_else(|p| p.into_inner());
    if m.len() > 10_000 {
        m.clear();
    }
    m.insert(key, gain_db.clamp(-14.0, 14.0));
}

fn hex(s: &str) -> String {
    s.bytes().map(|b| format!("{b:02x}")).collect()
}
fn unhex(s: &str) -> Option<String> {
    let bytes: Option<Vec<u8>> = (0..s.len()).step_by(2).map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok()).collect();
    String::from_utf8(bytes?).ok()
}

/// Pure-Rust FIPS 180-4 SHA-256 returning a fixed 64-character lowercase hex digest.
fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(((data.len() + 9 + 63) / 64) * 64);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    let mut w = [0u32; 64];
    for chunk in msg.chunks_exact(64) {
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[4 * i], chunk[4 * i + 1], chunk[4 * i + 2], chunk[4 * i + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }
    let mut out = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut out, "{word:08x}");
    }
    out
}

fn disk_stem(source: &str, id: &str) -> String {
    format!("s256_{}", sha256_hex(format!("{source}:{id}").as_bytes()))
}

fn legacy_disk_stem(source: &str, id: &str) -> Option<String> {
    let raw = format!("{source}:{id}");
    (raw.len() <= 200).then(|| hex(&raw))
}

fn sibling_temp_path(base: &std::path::Path, kind: &str, seq: u64) -> std::path::PathBuf {
    let mut s = base.as_os_str().to_owned();
    s.push(format!(".{kind}.{seq}"));
    std::path::PathBuf::from(s)
}

fn is_temp_cache_file(name: &str) -> bool {
    if let Some((stem, ext)) = name.rsplit_once('.') {
        if ext == "part"
            || ext == "repair"
            || (ext.starts_with("part") && ext[4..].bytes().all(|b| b.is_ascii_digit()))
        {
            return true;
        }
        if !ext.is_empty()
            && ext.bytes().all(|b| b.is_ascii_digit())
            && (stem.ends_with(".part") || stem.ends_with(".repair"))
        {
            return true;
        }
    }
    false
}

/// Starts the local audio proxy (once) and returns its port.
pub fn start() -> anyhow::Result<u16> {
    if let Some(p) = PORT.get() {
        return Ok(*p);
    }
    let _guard = START_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(p) = PORT.get() {
        return Ok(*p);
    }
    let listener = RT.block_on(TcpListener::bind("127.0.0.1:0"))?;
    let port = listener.local_addr()?.port();
    RT.spawn(async move {
        loop {
            let Ok(permit) = PROXY_CONN_LIMIT.clone().acquire_owned().await else {
                break;
            };
            match listener.accept().await {
                Ok((sock, _)) => {
                    tokio::spawn(async move {
                        let _permit = permit;
                        let _ = serve(sock).await;
                    });
                }
                Err(_) => {
                    drop(permit);
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            }
        }
    });
    // Prewarm Spotify anonymous token in the background so the first search is instant.
    RT.spawn(async {
        polyhrome_provider_spotify::prewarm().await;
    });
    let _ = PORT.set(port);
    Ok(port)
}

fn proxy_url(source: &str, id: &str) -> String {
    format!("http://127.0.0.1:{}/t/{}/{source}/{}", PORT.get().copied().unwrap_or(0), *PROXY_TOKEN, hex(id))
}

fn remember_meta(source: &str, id: &str, title: &str, artist: &str, duration_sec: f64) {
    let title = title.trim();
    if source.is_empty() || id.is_empty() || title.is_empty() {
        return;
    }
    let artist = artist.trim();
    let dur = if duration_sec.is_finite() && duration_sec > 0.0 {
        duration_sec
    } else {
        0.0
    };
    let key = format!("{source}:{id}");
    let mut m = META.lock().unwrap_or_else(|p| p.into_inner());
    if m.len() > 50_000 {
        m.clear();
    }
    if let Some((prev_title, prev_artist, prev_dur)) = m.get_mut(&key) {
        *prev_title = title.to_string();
        if !artist.is_empty() {
            *prev_artist = artist.to_string();
        }
        if dur > 0.0 {
            *prev_dur = dur;
        }
        return;
    }
    m.insert(key, (title.to_string(), artist.to_string(), dur));
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                if let (Ok(s_hex), true) = (
                    std::str::from_utf8(&bytes[i + 1..i + 3]),
                    bytes[i + 1].is_ascii_hexdigit() && bytes[i + 2].is_ascii_hexdigit(),
                ) {
                    if let Ok(v) = u8::from_str_radix(s_hex, 16) {
                        out.push(v);
                        i += 3;
                        continue;
                    }
                }
                out.push(b'%');
                i += 1;
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Splits an HTTP request target into its path (without query) and optional
/// `(title, artist, duration_sec)` metadata passed via `?t=...&a=...&d=...`.
fn parse_path_and_meta_query(raw_path: &str) -> (&str, Option<(String, String, f64)>) {
    let Some((clean_path, query)) = raw_path.split_once('?') else {
        return (raw_path, None);
    };
    let mut title = String::new();
    let mut artist = String::new();
    let mut dur = 0.0f64;
    for pair in query.split('&') {
        let Some((k, v)) = pair.split_once('=') else {
            continue;
        };
        match k {
            "t" | "title" => title = percent_decode(v),
            "a" | "artist" => artist = percent_decode(v),
            "d" | "dur" => {
                if let Ok(parsed) = percent_decode(v).trim().parse::<f64>() {
                    if parsed.is_finite() && parsed > 0.0 {
                        dur = parsed;
                    }
                }
            }
            _ => {}
        }
    }
    let meta = (!title.trim().is_empty()).then_some((title, artist, dur));
    (clean_path, meta)
}

pub(crate) fn to_track(c: polyhrome_shared::SearchCandidate) -> Track {
    let url = proxy_url(&c.provider_id, &c.external_id);
    let artist = c.artist.clone().or_else(|| c.channel_or_uploader.clone()).unwrap_or_default();
    if !c.title.is_empty() {
        remember_meta(&c.provider_id, &c.external_id, &c.title, &artist, c.duration_sec.unwrap_or(0.0));
    }
    Track {
        source: c.provider_id,
        id: c.external_id,
        title: c.title,
        artist,
        artwork: c.thumbnail_url.map(|u| hires_art(&u)),
        duration_sec: c.duration_sec.unwrap_or(0.0),
        url,
    }
}

/// Searches SoundCloud and YouTube Music in parallel; SoundCloud results first.
pub async fn search(query: String) -> anyhow::Result<Vec<Track>> {
    search_in(query, "all".into()).await
}

fn finalize_search_outcome(
    out: Vec<Track>,
    succeeded_providers: usize,
    first_error: Option<String>,
) -> anyhow::Result<Vec<Track>> {
    if out.is_empty() {
        if succeeded_providers == 0 {
            if let Some(err) = first_error {
                anyhow::bail!("{err}");
            }
        }
        anyhow::bail!("ничего не нашлось");
    }
    Ok(out)
}

/// Search one source ("soundcloud" | "youtube" | "spotify" | "bandcamp" | "external") or "all" of them.
/// Note: "external" is ONLY queried when explicitly requested (never during "all").
pub async fn search_in(query: String, source: String) -> anyhow::Result<Vec<Track>> {
    use polyhrome_shared::Provider;
    if source == "external" {
        let q = query;
        let res = RT.spawn(async move { polyhrome_provider_external::search_tracks(&q).await }).await;
        return match res {
            Ok(Ok(list)) => finalize_search_outcome(list.into_iter().map(to_track).collect(), 1, None),
            Ok(Err(e)) => finalize_search_outcome(Vec::new(), 0, Some(e.to_string())),
            Err(e) => finalize_search_outcome(Vec::new(), 0, Some(e.to_string())),
        };
    }
    let want = |s: &str| source == "all" || source == s;
    let is_all = source == "all";
    let (q, q2, q3, q4) = (query.clone(), query.clone(), query.clone(), query.clone());
    let sc = want("soundcloud").then(|| RT.spawn(async move { polyhrome_provider_soundcloud::search_tracks(&q).await }));
    let yt = want("youtube").then(|| RT.spawn(async move { polyhrome_provider_youtube::search_music(&q2).await }));
    let sp = want("spotify").then(|| {
        RT.spawn(async move {
            if is_all {
                polyhrome_provider_spotify::search_tracks_fast(&q4, Duration::from_millis(3200)).await
            } else {
                polyhrome_provider_spotify::search_tracks(&q4).await
            }
        })
    });
    let bc = want("bandcamp").then(|| {
        RT.spawn(on_local(move || async move {
            let mut found = Vec::new();
            let res = polyhrome_provider_bandcamp::BandcampProvider::new()
                .search(&q3, &mut |b| found.extend(b))
                .await;
            match res {
                Ok(()) => Ok(found),
                Err(_) if !found.is_empty() => Ok(found),
                Err(e) => Err(e),
            }
        }))
    });
    let mut out = Vec::new();
    let mut succeeded_providers = 0usize;
    let mut first_error: Option<String> = None;

    if let Some(h) = sc {
        match h.await {
            Ok(Ok(list)) => {
                succeeded_providers += 1;
                out.extend(list.into_iter().map(to_track));
            }
            Ok(Err(e)) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
            Err(e) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
        }
    }
    if let Some(h) = yt {
        match h.await {
            Ok(Ok(list)) => {
                succeeded_providers += 1;
                out.extend(list.into_iter().map(to_track));
            }
            Ok(Err(e)) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
            Err(e) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
        }
    }
    if let Some(h) = sp {
        match h.await {
            Ok(Ok(list)) => {
                succeeded_providers += 1;
                out.extend(list.into_iter().map(to_track));
            }
            Ok(Err(e)) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
            Err(e) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
        }
    }
    if let Some(h) = bc {
        match h.await {
            Ok(Some(Ok(list))) => {
                succeeded_providers += 1;
                out.extend(list.into_iter().map(to_track));
            }
            Ok(Some(Err(e))) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
            Ok(None) => {
                first_error.get_or_insert_with(|| "Bandcamp недоступен".to_string());
            }
            Err(e) => {
                first_error.get_or_insert_with(|| e.to_string());
            }
        }
    }
    finalize_search_outcome(out, succeeded_providers, first_error)
}

/// Whether the stream of (source, id) resolves now (cached like a play's resolve).
pub(crate) async fn resolves(source: &str, id: &str) -> bool {
    resolve(source, id, false).await.is_ok()
}

async fn resolve(source: &str, id: &str, fresh: bool) -> anyhow::Result<Resolved> {
    let key = format!("{source}:{id}");
    if !fresh {
        if let Some(r) = RESOLVED
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .get(&key)
            .filter(|r| r.at.elapsed() < FRESH_FOR)
            .cloned()
        {
            return Ok(r);
        }
    }
    let r = match source {
        "youtube" => {
            anyhow::ensure!(
                (6..=20).contains(&id.len()) && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'),
                "bad youtube id"
            );
            let (url, ua, _ext, loudness_db) = polyhrome_provider_youtube::stream_source_with_loudness(id).await?;
            if let Some(ldb) = loudness_db {
                // InnerTube loudnessDb is how many dB the video sits ABOVE YouTube's target:
                // negate it to get the playback gain adjustment.
                put_loudness_gain(key.clone(), -ldb);
            }
            Resolved { url, user_agent: Some(ua), referer: None, hls: false, at: Instant::now() }
        }
        "spotify" => {
            anyhow::bail!("Spotify is catalog-only; use the full-copy fallback");
        }
        "bandcamp" => {
            anyhow::ensure!(https_host(id).is_some_and(|h| host_is(&h, "bandcamp.com")), "bad bandcamp url");
            use polyhrome_shared::Provider;
            let id2 = id.to_string();
            let s = on_local(move || async move { polyhrome_provider_bandcamp::BandcampProvider::new().get_stream_url(&id2).await })
                .await
                .ok_or_else(|| anyhow::anyhow!("Bandcamp недоступен"))??;
            Resolved { url: s.url, user_agent: None, referer: None, hls: false, at: Instant::now() }
        }
        "external" => {
            anyhow::ensure!(polyhrome_provider_external::id_ok(id), "bad external id");
            let s = polyhrome_provider_external::stream_source(id).await?;
            Resolved { url: s.url, user_agent: s.user_agent, referer: s.referer, hls: false, at: Instant::now() }
        }
        _ => {
            anyhow::ensure!(
                https_host(id).is_some_and(|h| h == "soundcloud.com" || h == "m.soundcloud.com")
                    || (!id.is_empty() && id.len() <= 20 && id.chars().all(|c| c.is_ascii_digit())),
                "bad soundcloud id"
            );
            let (url, hls) = polyhrome_provider_soundcloud::stream_source(id).await?;
            Resolved { url, user_agent: None, referer: None, hls, at: Instant::now() }
        }
    };
    let mut map = RESOLVED.lock().unwrap_or_else(|p| p.into_inner());
    map.retain(|_, v| v.at.elapsed() < FRESH_FOR);
    while map.len() >= MAX_RESOLVED {
        if let Some(oldest) = map.iter().min_by_key(|(_, v)| v.at).map(|(k, _)| k.clone()) {
            map.remove(&oldest);
        } else {
            break;
        }
    }
    map.insert(key, r.clone());
    Ok(r)
}

/// A SoundCloud AAC track as the ADTS file the proxy serves: the remux settings, the
/// segment URLs and where each segment starts in the output. Knowing the exact length
/// up front gives the player a duration and byte-range seeking from the first play.
struct AacLayout {
    playlist_url: String,
    remux: polyhrome_provider_soundcloud::adts::Remux,
    segments: Vec<String>,
    /// starts[i] = ADTS offset of segment i; starts[n] = total length.
    starts: Vec<u64>,
    at: Instant,
}

/// Keyed by the signed playlist URL (fresh as long as the resolve is), so seeks reuse it.
static AAC_LAYOUTS: LazyLock<Mutex<HashMap<String, std::sync::Arc<AacLayout>>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

async fn read_response_bounded(resp: reqwest::Response, max_bytes: usize) -> Option<Vec<u8>> {
    if resp.content_length().is_some_and(|n| n > max_bytes as u64) {
        return None;
    }
    let cap = resp
        .content_length()
        .and_then(|n| usize::try_from(n).ok())
        .map(|n| n.min(max_bytes).min(256 * 1024))
        .unwrap_or(8192);
    let mut out = Vec::with_capacity(cap);
    let mut stream = resp.bytes_stream();
    while let Some(item) = stream.next().await {
        let chunk = item.ok()?;
        if out.len().saturating_add(chunk.len()) > max_bytes {
            return None;
        }
        out.extend_from_slice(&chunk);
    }
    Some(out)
}

async fn read_response_prefix(resp: reqwest::Response, max_bytes: usize) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(max_bytes.min(32 * 1024));
    let mut stream = resp.bytes_stream();
    while let Some(item) = stream.next().await {
        let chunk = item.ok()?;
        let rem = max_bytes.saturating_sub(out.len());
        if rem == 0 {
            break;
        }
        let take = rem.min(chunk.len());
        out.extend_from_slice(&chunk[..take]);
        if out.len() >= max_bytes {
            break;
        }
    }
    Some(out)
}

async fn aac_layout(playlist_url: &str, init: &str, segments: &[String]) -> Option<std::sync::Arc<AacLayout>> {
    if let Some(l) = AAC_LAYOUTS.lock().unwrap_or_else(|p| p.into_inner()).get(playlist_url).filter(|l| l.at.elapsed() < FRESH_FOR) {
        return Some(l.clone());
    }
    if segments.is_empty() || segments.len() > MAX_HLS_SEGMENTS {
        return None;
    }
    if !is_allowed_hls_url(init) || !segments.iter().all(|u| is_allowed_hls_url(u)) {
        return None;
    }
    let init_resp = HLS_HTTP.get(init).send().await.ok().filter(|r| r.status().is_success())?;
    let init = read_response_bounded(init_resp, MAX_HLS_INIT_BYTES).await?;
    let remux = polyhrome_provider_soundcloud::adts::Remux::new(&init)?;
    // Each segment's moof sits in its first KB: fetch with bounded concurrency so large playlists
    // don't open hundreds of simultaneous sockets.
    let head = |u: String, n: usize| async move {
        let r = HLS_HTTP
            .get(&u)
            .header(reqwest::header::RANGE, format!("bytes=0-{}", n.saturating_sub(1)))
            .send()
            .await
            .ok()?;
        if !r.status().is_success() {
            return None;
        }
        read_response_prefix(r, n).await
    };
    let mut heads = vec![None; segments.len()];
    let futs: Vec<_> = segments
        .iter()
        .enumerate()
        .map(|(idx, u)| {
            let fut = head(u.clone(), 16 * 1024);
            async move { (idx, fut.await) }
        })
        .collect();
    let mut head_stream = futures_util::stream::iter(futs).buffer_unordered(8);
    while let Some((idx, h)) = head_stream.next().await {
        heads[idx] = h;
    }
    let mut starts = Vec::with_capacity(segments.len() + 1);
    let mut total = 0u64;
    for (u, h) in segments.iter().zip(heads) {
        let mut len = h.as_deref().and_then(|h| remux.segment_len(h));
        if len.is_none() {
            // A bigger moof than usual: the whole segment then (capped to 4 MiB).
            len = head(u.clone(), 4 * 1024 * 1024).await.as_deref().and_then(|h| remux.segment_len(h));
        }
        starts.push(total);
        total = total.checked_add(len? as u64)?;
    }
    starts.push(total);
    let l = std::sync::Arc::new(AacLayout {
        playlist_url: playlist_url.to_string(),
        remux,
        segments: segments.to_vec(),
        starts,
        at: Instant::now(),
    });
    let mut map = AAC_LAYOUTS.lock().unwrap_or_else(|p| p.into_inner());
    map.retain(|_, v| v.at.elapsed() < FRESH_FOR);
    while map.len() >= MAX_AAC_LAYOUTS {
        if let Some(oldest) = map.iter().min_by_key(|(_, v)| v.at).map(|(k, _)| k.clone()) {
            map.remove(&oldest);
        } else {
            break;
        }
    }
    map.insert(playlist_url.to_string(), l.clone());
    Some(l)
}

fn cache_candidate(range: Option<&str>) -> bool {
    range.is_none_or(|r| {
        r.trim().strip_prefix("bytes=0-").is_some_and(|end| {
            end.is_empty() || end.parse::<u64>().is_ok()
        })
    })
}

/// `bytes=a-` / `bytes=a-b` → (a, b inclusive), clamped to `total`. None = unsatisfiable.
fn byte_range(range: Option<&str>, total: u64) -> Option<(u64, u64)> {
    let last = total.checked_sub(1)?;
    let Some(r) = range.and_then(|r| r.trim().strip_prefix("bytes=")) else {
        return Some((0, last));
    };
    let (a, b) = r.split(',').next()?.split_once('-')?;
    let (a, b) = match (a.trim(), b.trim()) {
        ("", n) => {
            let n: u64 = n.parse().ok()?; // the last n bytes
            if n == 0 {
                return None;
            }
            (total.saturating_sub(n), last)
        }
        (a, "") => (a.parse().ok()?, last),
        (a, b) => (a.parse().ok()?, b.parse::<u64>().ok()?.min(last)),
    };
    (a <= b && a < total).then_some((a, b))
}

async fn serve_aac(
    mut sock: TcpStream,
    l: &AacLayout,
    range: Option<&str>,
    mut tee: Option<Tee>,
    head_only: bool,
) -> anyhow::Result<()> {
    let total = *l.starts.last().unwrap_or(&0);
    let Some((from, to)) = byte_range(range, total) else {
        sock.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nConnection: close\r\n\r\n").as_bytes()).await?;
        return Ok(());
    };
    let len = to.saturating_sub(from).saturating_add(1);
    let head = if range.is_some() {
        format!("HTTP/1.1 206 Partial Content\r\nContent-Type: audio/aac\r\nContent-Length: {len}\r\nContent-Range: bytes {from}-{to}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    } else {
        format!("HTTP/1.1 200 OK\r\nContent-Type: audio/aac\r\nContent-Length: {total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    };
    sock.write_all(head.as_bytes()).await?;
    if head_only {
        return Ok(());
    }
    // Only the whole file can fill the cache.
    if from != 0 || to.checked_add(1) != Some(total) {
        tee = None;
    }
    let first = l.starts.partition_point(|&s| s <= from).saturating_sub(1);
    let mut complete = true;
    for i in first..l.segments.len() {
        let (s, e) = (l.starts[i], l.starts[i + 1]);
        if s > to {
            break;
        }
        if e <= s {
            continue;
        }
        let cached = if i == 0 { seg0_get(&l.playlist_url) } else { None };
        let adts = match cached {
            Some(v) => v,
            None => {
                let raw = match HLS_HTTP.get(&l.segments[i]).send().await {
                    Ok(resp) if resp.status().is_success() => read_response_bounded(resp, 8 * 1024 * 1024).await,
                    _ => None,
                };
                let Some(raw) = raw else {
                    complete = false;
                    break;
                };
                l.remux.segment(&raw)
            }
        };
        if adts.len() as u64 != e - s {
            complete = false; // the segment changed under us: stop rather than send garbage
            break;
        }
        let a = from.saturating_sub(s) as usize;
        let b = to.saturating_add(1).min(e).saturating_sub(s) as usize;
        if a < b && b <= adts.len() && sock.write_all(&adts[a..b]).await.is_err() {
            return Ok(()); // the player hung up (seek / stop); the tee is dropped
        }
        if let Some(t) = tee.as_mut() {
            t.write(&adts);
        }
    }
    if let Some(t) = tee.take() {
        t.finish(complete);
    }
    Ok(())
}

async fn lookup_meta(source: &str, id: &str) -> Option<(String, String, f64)> {
    let key = format!("{source}:{id}");
    let meta = META.lock().unwrap_or_else(|p| p.into_inner()).get(&key).cloned();
    match meta {
        Some(m) if !m.0.trim().is_empty() => Some(m),
        _ if source == "spotify" => {
            let m = polyhrome_provider_spotify::track_meta(id).await?;
            remember_meta(source, id, &m.0, &m.1, m.2);
            Some(m)
        }
        _ => None,
    }
}

/// Selects the first resolvable substitute from `candidates` and caches it in `SUBST`.
/// When `cross_provider_only` is true (e.g. YouTube `googlevideo.com` DPI block),
/// candidates from the same failing provider are skipped so playback switches to
/// SoundCloud / Bandcamp instead of looping back to another blocked URL.
async fn select_substitute_from_candidates<F, Fut>(
    source: &str,
    id: &str,
    candidates: Vec<Track>,
    cross_provider_only: bool,
    mut probe_resolve: F,
) -> Option<(String, String)>
where
    F: FnMut(String, String) -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let key = format!("{source}:{id}");
    for t in candidates {
        if t.source == source && t.id == id {
            continue;
        }
        if cross_provider_only && t.source == source {
            continue;
        }
        if probe_resolve(t.source.clone(), t.id.clone()).await {
            subst_put(key, (t.source.clone(), t.id.clone()));
            return Some((t.source, t.id));
        }
    }
    None
}

/// When the source won't give this track (SoundCloud Go+ preview only, a blocked or
/// removed video — what imported playlists and recommendations used to skip as
/// «недоступен»), the same song from the other service, matched by title + artist +
/// length as on import. None = play it as is.
async fn substitute(source: &str, id: &str) -> Option<(String, String)> {
    let key = format!("{source}:{id}");
    let mut subst_dirty = false;
    if let Some(s) = subst_get(&key) {
        if resolve(&s.0, &s.1, false).await.is_ok() {
            return Some(s);
        }
        subst_remove(&key);
        subst_dirty = true;
    }
    if resolve(source, id, false).await.is_ok() {
        if subst_dirty && source == "spotify" {
            flush_subst_cache().await;
        }
        return None;
    }
    let Some((title, artist, dur)) = lookup_meta(source, id).await else {
        if subst_dirty && source == "spotify" {
            flush_subst_cache().await;
        }
        return None;
    };
    let alts = super::import::alternatives(&title, &artist, dur, (source, id)).await;
    let chosen = select_substitute_from_candidates(source, id, alts, false, |s, i| async move {
        resolve(&s, &i, false).await.is_ok()
    })
    .await;
    if (chosen.is_some() || subst_dirty) && source == "spotify" {
        flush_subst_cache().await;
    }
    chosen
}

/// Forced cross-provider substitute used when the primary provider resolved a stream
/// URL (e.g. YouTube InnerTube OK) but failed to deliver byte 0 (e.g. ISP DPI blocking
/// or throttling `googlevideo.com`). Bypasses the `resolve(source, id).is_ok()` check
/// and searches other providers (SoundCloud / Bandcamp), caching the working substitute
/// under both `source:id` and `orig_source:orig_id` (e.g. persisted `spotify:<id>`).
async fn substitute_force_for(
    source: &str,
    id: &str,
    orig_source: &str,
    orig_id: &str,
) -> Option<(String, String)> {
    let key = format!("{source}:{id}");
    if let Some(s) = subst_get(&key) {
        if s.0 != source {
            let ok = tokio::time::timeout(Duration::from_secs(6), resolve(&s.0, &s.1, false))
                .await
                .ok()
                .is_some_and(|r| r.is_ok());
            if ok {
                if orig_source != source || orig_id != id {
                    subst_put(format!("{orig_source}:{orig_id}"), s.clone());
                    flush_subst_cache().await;
                }
                return Some(s);
            }
            subst_remove(&key);
        }
    }
    let meta = match lookup_meta(source, id).await {
        Some(m) => Some(m),
        None if orig_source != source || orig_id != id => lookup_meta(orig_source, orig_id).await,
        None => None,
    };
    let (title, artist, dur) = meta?;
    let alts = tokio::time::timeout(
        Duration::from_secs(10),
        super::import::alternatives(&title, &artist, dur, (source, id)),
    )
    .await
    .ok()?;
    let chosen = select_substitute_from_candidates(source, id, alts, true, |s, i| async move {
        tokio::time::timeout(Duration::from_secs(6), resolve(&s, &i, false))
            .await
            .ok()
            .is_some_and(|r| r.is_ok())
    })
    .await?;
    if orig_source != source || orig_id != id {
        subst_put(format!("{orig_source}:{orig_id}"), chosen.clone());
    }
    flush_subst_cache().await;
    Some(chosen)
}

fn is_allowed_proxy_host(host: &str, port: u16) -> bool {
    let h = host.trim().to_ascii_lowercase();
    h == format!("127.0.0.1:{port}")
        || h == format!("localhost:{port}")
        || h == format!("[::1]:{port}")
}

async fn serve(mut sock: TcpStream) -> anyhow::Result<()> {
    // Read the request head (bounded in size and time to prevent Slowloris FD exhaustion).
    let mut buf = Vec::with_capacity(2048);
    let mut tmp = [0u8; 1024];
    let read_res = tokio::time::timeout(Duration::from_secs(5), async {
        while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
            let n = sock.read(&mut tmp).await?;
            if n == 0 || buf.len().saturating_add(n) > 16 * 1024 {
                return Ok::<bool, std::io::Error>(false);
            }
            buf.extend_from_slice(&tmp[..n]);
        }
        Ok(true)
    })
    .await;
    let Ok(Ok(true)) = read_res else {
        return Ok(());
    };
    let Some(hdr_end) = buf.windows(4).position(|w| w == b"\r\n\r\n") else {
        return Ok(());
    };
    let head = String::from_utf8_lossy(&buf[..hdr_end]).to_string();
    let mut lines = head.lines();
    let req_line = lines.next().unwrap_or("");
    let mut req_parts = req_line.split_whitespace();
    let method = req_parts.next().unwrap_or("");
    let path = req_parts.next().unwrap_or("/").to_string();
    if method != "GET" && method != "HEAD" {
        sock.write_all(
            b"HTTP/1.1 405 Method Not Allowed\r\nAllow: GET, HEAD\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        .await?;
        return Ok(());
    }
    let head_only = method == "HEAD";
    let headers: Vec<(String, String)> = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_string()))
        .collect();
    if let Ok(local_addr) = sock.local_addr() {
        let host_ok = headers
            .iter()
            .find(|(k, _)| k == "host")
            .is_some_and(|(_, v)| is_allowed_proxy_host(v, local_addr.port()));
        if !host_ok {
            sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        }
    }
    let range = headers.iter().find(|(k, _)| k == "range").map(|(_, v)| v.clone());
    let no_cache = headers.iter().any(|(k, _)| k == "x-poly-nocache");
    let prewarm = headers.iter().any(|(k, _)| k == "x-poly-prewarm");

    let (clean_path, meta_hint) = parse_path_and_meta_query(&path);
    let parts: Vec<&str> = clean_path.trim_start_matches('/').split('/').collect();
    let route = parts.first().copied().unwrap_or("");
    let (Some(&tok), Some(source), Some(id)) = (parts.get(1), parts.get(2), parts.get(3).and_then(|h| unhex(h))) else {
        sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    };
    if tok != PROXY_TOKEN.as_str() {
        sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }
    let source = source.to_string();
    if let Some((title, artist, dur)) = meta_hint {
        remember_meta(&source, &id, &title, &artist, dur);
    }

    if route == "m" {
        sock.write_all(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }
    if route == "asr" {
        // Never start a second stream for recognition. A playing track can
        // become available once Tee has atomically committed the entire file.
        let path = if source == "local" {
            local_imported_path(&id).await
        } else {
            offline_file(&source, &id).or_else(|| cache_file(&source, &id))
        };
        let (status, body) = match path {
            None => ("404 Not Found", String::new()),
            Some(_) if head_only => ("204 No Content", String::new()),
            Some(path) => match crate::asr::transcribe(&path).await {
                Some(json) => ("200 OK", json),
                None => ("422 Unprocessable Content", String::new()),
            },
        };
        let response = format!(
            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        sock.write_all(response.as_bytes()).await?;
        return Ok(());
    }
    if route == "l" {
        let gain = loudness_gain_for(&source, &id).await;
        let body = match gain {
            Some(g) => format!("{{\"gain_db\":{g:.3}}}"),
            None => "{\"gain_db\":null}".to_string(),
        };
        let resp = if head_only {
            format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            )
        } else {
            format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            )
        };
        sock.write_all(resp.as_bytes()).await?;
        return Ok(());
    }
    if route == "s" {
        if head_only {
            sock.write_all(
                b"HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        let mut ts = String::new();
        let mut ti_hex = String::new();
        if let Some((_, query)) = path.split_once('?') {
            for pair in query.split('&') {
                let Some((k, v)) = pair.split_once('=') else {
                    continue;
                };
                match k {
                    "ts" => ts = percent_decode(v),
                    "ti" => ti_hex = percent_decode(v),
                    _ => {}
                }
            }
        }
        let Some(ti) = (!ti_hex.is_empty()).then(|| unhex(&ti_hex)).flatten() else {
            sock.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        };
        if !is_valid_track_id(&source, &id)
            || !is_valid_track_id(&ts, &ti)
            || ts == "spotify"
            || (source == ts && id == ti)
        {
            sock.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        }
        remember_substitution(&source, &id, &ts, &ti);
        flush_subst_cache().await;
        sock.write_all(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await?;
        return Ok(());
    }
    if route == "e" {
        if let Some((code, detail)) = get_proxy_err(&source, &id) {
            let body = serde_json::json!({ "code": code, "detail": detail }).to_string();
            let resp = if head_only {
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
                    body.len()
                )
            } else {
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
            };
            sock.write_all(resp.as_bytes()).await?;
        } else {
            sock.write_all(
                b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
        }
        return Ok(());
    }
    if route != "t" {
        sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }
    if prewarm {
        let gain = prewarm_track(&source, &id).await;
        let gain_hdr = gain.map(|g| format!("X-Poly-Gain-Db: {g:.3}\r\n")).unwrap_or_default();
        let resp = format!("HTTP/1.1 204 No Content\r\n{gain_hdr}Content-Length: 0\r\nConnection: close\r\n\r\n");
        sock.write_all(resp.as_bytes()).await?;
        return Ok(());
    }

    // A file imported from the phone: its id is the path inside the app's import dir.
    if source == "local" {
        if let Some(path) = local_imported_path(&id).await {
            return serve_file(sock, &path, range.as_deref(), head_only).await;
        }
        write_proxy_error(
            &mut sock,
            404,
            "Not Found",
            &source,
            &id,
            "geo_or_unavailable",
            "local audio file not found",
        )
        .await?;
        return Ok(());
    }

    // Downloaded for offline: serve the file (with Range, so seeking works).
    if let Some(file) = offline_file(&source, &id) {
        return serve_file(sock, &file, range.as_deref(), head_only).await;
    }
    if let Some(file) = cache_file(&source, &id) {
        touch(&file);
        return serve_file(sock, &file, range.as_deref(), head_only).await;
    }
    // AVPlayer can specify the last byte even when requesting the whole song.
    // Each transport checks the actual total before committing the temp file.
    let tee = if !head_only && !no_cache && cache_candidate(range.as_deref()) { Tee::open(&source, &id) } else { None };
    let orig_source = source.clone();
    let orig_id = id.clone();
    // The cache keeps the original key: next time it plays from disk under it.
    let (source, id) = substitute(&orig_source, &orig_id)
        .await
        .unwrap_or((orig_source.clone(), orig_id.clone()));

    if source == "youtube" {
        return serve_chunked(sock, &source, &id, &orig_source, &orig_id, range.as_deref(), tee, head_only).await;
    }

    serve_direct_or_hls(sock, &source, &id, &orig_source, &orig_id, range.as_deref(), tee, head_only).await
}

async fn serve_direct_or_hls(
    mut sock: TcpStream,
    source: &str,
    id: &str,
    orig_source: &str,
    orig_id: &str,
    range: Option<&str>,
    mut tee: Option<Tee>,
    head_only: bool,
) -> anyhow::Result<()> {
    let mut last_status: Option<u16> = None;
    let mut last_err = String::new();
    for attempt in 0..2 {
        let r = match resolve(source, id, attempt > 0).await {
            Ok(r) => r,
            Err(e) => {
                let msg = format_err_chain(e.as_ref());
                let code = classify_error_code(source, None, &msg, false);
                let (st_code, st_reason) = http_status_for_error_code(code);
                write_proxy_error(&mut sock, st_code, st_reason, orig_source, orig_id, code, &msg).await?;
                return Ok(());
            }
        };
        let client = if is_loopback_url(&r.url) { &*LOCAL_HTTP } else { &*HTTP };
        if r.hls {
            if !is_allowed_hls_url(&r.url) {
                write_proxy_error(
                    &mut sock,
                    502,
                    "Bad Gateway",
                    orig_source,
                    orig_id,
                    "source_down",
                    "blocked HLS playlist host",
                )
                .await?;
                return Ok(());
            }
            // The player opened a plain URL, so it expects one MP3 stream: stitch the
            // playlist's segments into it (no Range — ExoPlayer seeks MP3 by bitrate).
            let mut playlist_status: Option<u16> = None;
            let mut playlist_err = String::new();
            let playlist = match HLS_HTTP.get(&r.url).send().await {
                Ok(resp) if resp.status().is_success() => read_response_bounded(resp, MAX_HLS_PLAYLIST_BYTES)
                    .await
                    .and_then(|b| String::from_utf8(b).ok())
                    .unwrap_or_default(),
                Ok(resp) => {
                    let sc = resp.status().as_u16();
                    let body = read_bounded_body_snippet(resp, 512).await;
                    playlist_status = Some(sc);
                    playlist_err = if body.is_empty() {
                        format!("HLS playlist HTTP {sc}")
                    } else {
                        format!("HLS playlist HTTP {sc}: {body}")
                    };
                    if attempt == 0 {
                        last_status = playlist_status;
                        last_err = playlist_err;
                        continue;
                    }
                    String::new()
                }
                Err(e) => {
                    playlist_err = format_err_chain(&e);
                    if attempt == 0 {
                        last_status = None;
                        last_err = playlist_err;
                        continue;
                    }
                    String::new()
                }
            };
            let (init, segments) = polyhrome_provider_soundcloud::adts::playlist(&playlist, &r.url);
            let segments: Vec<String> = segments
                .into_iter()
                .filter(|u| is_allowed_hls_url(u))
                .take(MAX_HLS_SEGMENTS)
                .collect();
            // AAC in fragmented MP4 (most SoundCloud tracks since late 2026): rewritten
            // as one ADTS stream, a whole segment at a time.
            if let Some(init) = init.filter(|u| is_allowed_hls_url(u)) {
                let Some(layout) = aac_layout(&r.url, &init, &segments).await else {
                    last_status = playlist_status;
                    last_err = if playlist_err.is_empty() {
                        "HLS AAC layout assembly failed".to_string()
                    } else {
                        playlist_err
                    };
                    if attempt == 0 {
                        continue;
                    }
                    let code = classify_error_code(source, last_status, &last_err, false);
                    let (st_code, st_reason) = http_status_for_error_code(code);
                    write_proxy_error(&mut sock, st_code, st_reason, orig_source, orig_id, code, &last_err).await?;
                    return Ok(());
                };
                clear_proxy_err(orig_source, orig_id);
                return serve_aac(sock, &layout, range, tee, head_only).await;
            }
            if let Some(bytes) = hls_mp3_assemble(&r.url, &segments).await {
                if let Some(mut t) = tee.take() {
                    t.write(&bytes);
                    t.finish(true);
                }
                clear_proxy_err(orig_source, orig_id);
                return serve_bytes(sock, &bytes, "audio/mpeg", range, head_only).await;
            }
            last_status = playlist_status;
            last_err = if playlist_err.is_empty() {
                "HLS stream assembly failed".to_string()
            } else {
                playlist_err
            };
            if attempt == 0 {
                continue;
            }
            let code = classify_error_code(source, last_status, &last_err, false);
            let (st_code, st_reason) = http_status_for_error_code(code);
            write_proxy_error(&mut sock, st_code, st_reason, orig_source, orig_id, code, &last_err).await?;
            return Ok(());
        }
        let mut req = client.get(&r.url);
        if let Some(ua) = &r.user_agent {
            req = req.header(reqwest::header::USER_AGENT, ua);
        }
        if let Some(ref_hdr) = &r.referer {
            req = req.header(reqwest::header::REFERER, ref_hdr);
        }
        if let Some(rg) = range {
            req = req.header(reqwest::header::RANGE, rg);
        }
        let up = match req.send().await {
            Ok(up) => up,
            Err(e) => {
                let err_str = format_err_chain(&e);
                last_status = None;
                last_err = err_str;
                if attempt == 0 {
                    continue;
                }
                let code = classify_error_code(source, None, &last_err, false);
                let (st_code, st_reason) = http_status_for_error_code(code);
                write_proxy_error(&mut sock, st_code, st_reason, orig_source, orig_id, code, &last_err).await?;
                return Ok(());
            }
        };
        let status = up.status();
        let sc = status.as_u16();
        if matches!(sc, 403 | 404 | 410 | 429 | 500..=599) && attempt == 0 {
            last_status = Some(sc);
            last_err = format!("upstream HTTP {sc}");
            continue; // expired or transient upstream error: resolve again once
        }
        if !status.is_success() && sc != 416 {
            let body = read_bounded_body_snippet(up, 512).await;
            let detail = if body.is_empty() {
                format!("upstream HTTP {sc}")
            } else {
                format!("upstream HTTP {sc}: {body}")
            };
            let code = classify_error_code(source, Some(sc), &detail, false);
            let (st_code, st_reason) = http_status_for_error_code(code);
            write_proxy_error(&mut sock, st_code, st_reason, orig_source, orig_id, code, &detail).await?;
            return Ok(());
        }
        clear_proxy_err(orig_source, orig_id);
        // If the player requested a mid-file byte range (seek) and upstream ignored Range
        // by replying 200 OK from byte 0, synthesize 206 Partial Content and discard the
        // leading bytes so ExoPlayer lands at the seek target instead of snapping to 0:00.
        let mut skip_bytes = 0u64;
        let mut limit_bytes: Option<u64> = None;
        let mut synth_206 = false;
        let mut headers = String::new();
        if status.as_u16() == 200 {
            if let (Some(rg), Some(total)) = (range, up.content_length()) {
                if let Some((from, to)) = byte_range(Some(rg), total) {
                    if from > 0 {
                        let count = to.saturating_sub(from).saturating_add(1);
                        let ctype = up
                            .headers()
                            .get("content-type")
                            .and_then(|v| v.to_str().ok())
                            .unwrap_or("audio/mpeg");
                        headers = format!(
                            "HTTP/1.1 206 Partial Content\r\ncontent-type: {ctype}\r\ncontent-length: {count}\r\ncontent-range: bytes {from}-{to}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                        );
                        skip_bytes = from;
                        limit_bytes = Some(count);
                        synth_206 = true;
                        tee = None;
                    }
                }
            }
        }
        if !synth_206 {
            headers = format!("HTTP/1.1 {} {}\r\n", status.as_u16(), status.canonical_reason().unwrap_or(""));
            for name in ["content-type", "content-length", "content-range"] {
                if let Some(v) = up.headers().get(name).and_then(|v| v.to_str().ok()) {
                    headers.push_str(&format!("{name}: {v}\r\n"));
                }
            }
            headers.push_str("Accept-Ranges: bytes\r\nConnection: close\r\n\r\n");
        }
        sock.write_all(headers.as_bytes()).await?;
        if head_only {
            return Ok(());
        }
        // Whole file expected: 200 + Content-Length, or 206 for "bytes 0-…/total".
        let expect = if synth_206 {
            None
        } else {
            match status.as_u16() {
                200 => up.content_length(),
                206 => up
                    .headers()
                    .get("content-range")
                    .and_then(|v| v.to_str().ok())
                    .filter(|v| v.trim_start().starts_with("bytes 0-"))
                    .and_then(|v| v.rsplit_once('/'))
                    .and_then(|(_, t)| t.trim().parse::<u64>().ok()),
                _ => None,
            }
        };
        let mut got = 0u64;
        let mut sent = 0u64;
        let mut body = up.bytes_stream();
        while let Some(chunk) = body.next().await {
            let chunk = chunk?;
            let mut slice: &[u8] = &chunk;
            if skip_bytes > 0 {
                let n = slice.len() as u64;
                if n <= skip_bytes {
                    skip_bytes -= n;
                    continue;
                }
                slice = &slice[skip_bytes as usize..];
                skip_bytes = 0;
            }
            if let Some(lim) = limit_bytes {
                let rem = lim.saturating_sub(sent);
                if rem == 0 {
                    break;
                }
                if (slice.len() as u64) > rem {
                    slice = &slice[..rem as usize];
                }
            }
            if !slice.is_empty() && sock.write_all(slice).await.is_err() {
                return Ok(()); // the player closed the connection (seek / stop)
            }
            sent += slice.len() as u64;
            got += chunk.len() as u64;
            if let Some(t) = tee.as_mut() {
                t.write(&chunk);
            }
        }
        if let Some(t) = tee.take() {
            t.finish(expect.is_some_and(|n| n == got && n > 0));
        }
        return Ok(());
    }
    let code = classify_error_code(source, last_status, &last_err, false);
    let (st_code, st_reason) = http_status_for_error_code(code);
    write_proxy_error(&mut sock, st_code, st_reason, orig_source, orig_id, code, &last_err).await?;
    Ok(())
}

async fn local_imported_path(id: &str) -> Option<std::path::PathBuf> {
    if is_unsafe_local_path(id) {
        return None;
    }
    let root = OFFLINE_DIR.get().and_then(|d| d.parent()).map(|r| r.join("imported"))?;
    std::fs::canonicalize(root)
        .ok()
        .zip(std::fs::canonicalize(id).ok())
        .filter(|(root, path)| path.starts_with(root) && path.is_file())
        .map(|(_, path)| path)
}

async fn loudness_gain_for(source: &str, id: &str) -> Option<f64> {
    let key = format!("{source}:{id}");
    if let Some(g) = LOUDNESS_GAIN.lock().unwrap_or_else(|p| p.into_inner()).get(&key).copied() {
        return Some(g);
    }
    if source == "local" {
        if let Some(path) = local_imported_path(id).await {
            if let Some(g) = file_loudness_gain(&path) {
                put_loudness_gain(key, g);
                return Some(g);
            }
        }
        return None;
    }
    if let Some(path) = offline_file(source, id).or_else(|| cache_file(source, id)) {
        if let Some(g) = file_loudness_gain(&path) {
            put_loudness_gain(key, g);
            return Some(g);
        }
    }
    let (eff_s, eff_i) = substitute(source, id).await.unwrap_or_else(|| (source.to_string(), id.to_string()));
    let eff_key = format!("{eff_s}:{eff_i}");
    if let Some(g) = LOUDNESS_GAIN.lock().unwrap_or_else(|p| p.into_inner()).get(&eff_key).copied() {
        put_loudness_gain(key, g);
        return Some(g);
    }
    if eff_s == "youtube" {
        let _ = resolve(&eff_s, &eff_i, false).await;
        if let Some(g) = LOUDNESS_GAIN.lock().unwrap_or_else(|p| p.into_inner()).get(&eff_key).copied() {
            put_loudness_gain(key, g);
            return Some(g);
        }
    }
    None
}

async fn prewarm_track(source: &str, id: &str) -> Option<f64> {
    if source == "local" {
        return loudness_gain_for(source, id).await;
    }
    let key = format!("{source}:{id}");
    if offline_file(source, id).is_some() || cache_file(source, id).is_some() {
        return loudness_gain_for(source, id).await;
    }
    let (eff_s, eff_i) = substitute(source, id).await.unwrap_or_else(|| (source.to_string(), id.to_string()));
    let eff_key = format!("{eff_s}:{eff_i}");
    let Ok(r) = resolve(&eff_s, &eff_i, false).await else {
        return None;
    };
    if eff_s == "youtube" {
        if chunk0_get(&eff_key).is_none() {
            let mut req = HTTP.get(&r.url).header(reqwest::header::RANGE, "bytes=0-1048575");
            if let Some(ua) = &r.user_agent {
                req = req.header(reqwest::header::USER_AGENT, ua);
            }
            if let Ok(up) = tokio::time::timeout(Duration::from_secs(6), req.send()).await {
                if let Ok(up) = up {
                    if up.status().as_u16() == 206 {
                        let total = up
                            .headers()
                            .get("content-range")
                            .and_then(|v| v.to_str().ok())
                            .and_then(|v| v.rsplit_once('/'))
                            .and_then(|(_, t)| t.trim().parse::<u64>().ok());
                        let ctype = up
                            .headers()
                            .get("content-type")
                            .and_then(|v| v.to_str().ok())
                            .unwrap_or("audio/mp4")
                            .to_string();
                        if let Some(total) = total.filter(|&n| n > 0) {
                            if let Ok(Ok(bytes)) = tokio::time::timeout(Duration::from_secs(6), up.bytes()).await {
                                if !bytes.is_empty() {
                                    chunk0_put(eff_key.clone(), total, ctype, bytes.to_vec());
                                }
                            }
                        }
                    }
                }
            }
        }
    } else if r.hls && is_allowed_hls_url(&r.url) {
        if let Ok(Ok(resp)) = tokio::time::timeout(Duration::from_secs(5), HLS_HTTP.get(&r.url).send()).await {
            if resp.status().is_success() {
                if let Some(playlist) = read_response_bounded(resp, MAX_HLS_PLAYLIST_BYTES)
                    .await
                    .and_then(|b| String::from_utf8(b).ok())
                {
                    let (init, segments) = polyhrome_provider_soundcloud::adts::playlist(&playlist, &r.url);
                    let segments: Vec<String> = segments
                        .into_iter()
                        .filter(|u| is_allowed_hls_url(u))
                        .take(MAX_HLS_SEGMENTS)
                        .collect();
                    if let Some(init) = init.filter(|u| is_allowed_hls_url(u)) {
                        if let Some(layout) = aac_layout(&r.url, &init, &segments).await {
                            if seg0_get(&layout.playlist_url).is_none() && !layout.segments.is_empty() {
                                if let Ok(Ok(seg_resp)) = tokio::time::timeout(Duration::from_secs(5), HLS_HTTP.get(&layout.segments[0]).send()).await {
                                    if seg_resp.status().is_success() {
                                        if let Some(seg_bytes) = read_response_bounded(seg_resp, 8 * 1024 * 1024).await {
                                            let adts = layout.remux.segment(&seg_bytes);
                                            if adts.len() as u64 == layout.starts[1].saturating_sub(layout.starts[0]) {
                                                seg0_put(layout.playlist_url.clone(), adts);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    LOUDNESS_GAIN
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(&eff_key)
        .copied()
        .map(|g| {
            put_loudness_gain(key, g);
            g
        })
}

/// googlevideo throttles one open-ended GET to about playback speed and drops it
/// mid-body now and then (ExoPlayer then fails with EOFException, typically right after a
/// seek), so YouTube is fetched in bounded 1 MiB ranges — as the desktop core and yt-dlp
/// do. A dropped piece is re-requested from the exact byte; 403/410 re-resolves the URL.
///
/// Ticket #40 DPI fallback: if byte 0 NEVER arrives from `googlevideo.com` after retries
/// (e.g. Russian ISP DPI blocks/throttles `googlevideo.com` while InnerTube resolves OK),
/// forces a cross-provider substitute (SoundCloud / Bandcamp) and streams it immediately
/// on the SAME socket instead of returning `502 Bad Gateway`.
fn parse_content_range(val: &str) -> Option<(u64, u64, u64)> {
    let rest = val.trim().strip_prefix("bytes ")?.trim();
    let (span, total_str) = rest.split_once('/')?;
    let total = total_str.trim().parse::<u64>().ok()?;
    let (s_str, e_str) = span.split_once('-')?;
    let s = s_str.trim().parse::<u64>().ok()?;
    let e = e_str.trim().parse::<u64>().ok()?;
    (s <= e && e < total).then_some((s, e, total))
}

async fn serve_chunked(
    sock: TcpStream,
    source: &str,
    id: &str,
    orig_source: &str,
    orig_id: &str,
    range: Option<&str>,
    tee: Option<Tee>,
    head_only: bool,
) -> anyhow::Result<()> {
    let src_owned = source.to_string();
    let id_owned = id.to_string();
    let src_fb = source.to_string();
    let id_fb = id.to_string();
    let orig_src_fb = orig_source.to_string();
    let orig_id_fb = orig_id.to_string();
    let range_fb = range.map(str::to_string);
    serve_chunked_inner(
        sock,
        source,
        id,
        orig_source,
        orig_id,
        range,
        tee,
        head_only,
        Duration::from_secs(5),
        Duration::from_secs(5),
        Duration::from_secs(12),
        Duration::from_secs(15),
        move |fresh| {
            let s = src_owned.clone();
            let i = id_owned.clone();
            async move {
                match tokio::time::timeout(Duration::from_secs(6), resolve(&s, &i, fresh)).await {
                    Ok(Ok(r)) => Ok(r),
                    Ok(Err(e)) => Err(format_err_chain(e.as_ref())),
                    Err(_) => Err("resolve timed out".to_string()),
                }
            }
        },
        move |mut sock, tee, err_code, err_detail| {
            let s = src_fb.clone();
            let i = id_fb.clone();
            let os = orig_src_fb.clone();
            let oi = orig_id_fb.clone();
            let rg = range_fb.clone();
            async move {
                if let Some((alt_src, alt_id)) = substitute_force_for(&s, &i, &os, &oi).await {
                    return serve_direct_or_hls(sock, &alt_src, &alt_id, &os, &oi, rg.as_deref(), tee, head_only).await;
                }
                let (st_code, st_reason) = http_status_for_error_code(err_code);
                write_proxy_error(&mut sock, st_code, st_reason, &os, &oi, err_code, &err_detail).await
            }
        },
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn serve_chunked_inner<R, RFut, F, FFut>(
    mut sock: TcpStream,
    source: &str,
    id: &str,
    orig_source: &str,
    orig_id: &str,
    range: Option<&str>,
    mut tee: Option<Tee>,
    head_only: bool,
    first_head_timeout: Duration,
    first_byte_timeout: Duration,
    chunk_head_timeout: Duration,
    chunk_read_timeout: Duration,
    mut resolve_fn: R,
    fallback_fn: F,
) -> anyhow::Result<()>
where
    R: FnMut(bool) -> RFut,
    RFut: std::future::Future<Output = Result<Resolved, String>>,
    F: FnOnce(TcpStream, Option<Tee>, &'static str, String) -> FFut,
    FFut: std::future::Future<Output = anyhow::Result<()>>,
{
    const CHUNK: u64 = 1 << 20;
    const INITIAL_TRIES: u32 = 3;
    const TRIES: u32 = 4;
    const MAX_TOTAL_RETRIES: u32 = 16;

    enum ParsedRange {
        Span(u64, Option<u64>),
        Suffix(u64),
    }

    // "bytes=S-", "bytes=S-E", or "bytes=-N"; no header means the whole file.
    let parsed = match range {
        None => Some(ParsedRange::Span(0, None)),
        Some(rg) => rg
            .trim()
            .strip_prefix("bytes=")
            .and_then(|v| v.split(',').next())
            .and_then(|v| v.split_once('-'))
            .and_then(|(a, b)| {
                let a = a.trim();
                let b = b.trim();
                if a.is_empty() {
                    let n = b.parse::<u64>().ok()?;
                    return (n > 0).then_some(ParsedRange::Suffix(n));
                }
                let start = a.parse::<u64>().ok()?;
                let end = if b.is_empty() {
                    None
                } else {
                    let e = b.parse::<u64>().ok()?;
                    if e < start {
                        return None;
                    }
                    Some(e)
                };
                Some(ParsedRange::Span(start, end))
            }),
    };
    let Some(parsed_range) = parsed else {
        sock.write_all(b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    };
    let mut last_status: Option<u16> = None;
    let mut last_err = String::new();
    let mut had_byte0_stall = false;
    let mut r_opt = match resolve_fn(false).await {
        Ok(r) => Some(r),
        Err(e) => {
            last_err = e;
            None
        }
    };
    let (mut start, mut want_end, mut suffix_len) = match parsed_range {
        ParsedRange::Span(s, e) => (s, e, None),
        ParsedRange::Suffix(n) => {
            tee = None;
            (0, None, Some(n))
        }
    };
    let mut pos = start;
    let mut end = want_end;
    let mut file_size = None; // A bounded range can end before EOF.
    let mut head_sent = false;
    let mut fails = 0u32;
    let mut total_retries = 0u32;
    let mut refreshed_initial = false;

    if suffix_len.is_none() && pos == 0 {
        if let Some((total, ctype, cached)) = chunk0_get(&format!("{source}:{id}")) {
            if let Some(max_last) = total.checked_sub(1) {
                if start < total {
                    let last = want_end.map_or(max_last, |w| w.min(max_last));
                    if let Some(len) = last.checked_sub(start).and_then(|d| d.checked_add(1)) {
                        file_size = Some(total);
                        end = Some(last);
                        let head = if range.is_some() {
                            format!("HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nContent-Range: bytes {start}-{last}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
                        } else {
                            format!("HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
                        };
                        sock.write_all(head.as_bytes()).await?;
                        head_sent = true;
                        clear_proxy_err(orig_source, orig_id);
                        if head_only {
                            return Ok(());
                        }
                        let take_n = cached.len().min(usize::try_from(len).unwrap_or(usize::MAX));
                        if sock.write_all(&cached[..take_n]).await.is_err() {
                            return Ok(());
                        }
                        pos = pos.saturating_add(take_n as u64);
                        if let Some(t) = tee.as_mut() {
                            t.write(&cached[..take_n]);
                        }
                    }
                }
            }
        }
    }

    while end.is_none_or(|e| pos <= e) {
        let max_tries = if head_sent { TRIES } else { INITIAL_TRIES };
        if fails >= max_tries || total_retries >= MAX_TOTAL_RETRIES {
            break;
        }
        let Some(r) = r_opt.as_ref() else {
            if !refreshed_initial {
                refreshed_initial = true;
                match resolve_fn(true).await {
                    Ok(fresh) => {
                        r_opt = Some(fresh);
                        continue;
                    }
                    Err(e) => {
                        if !e.is_empty() {
                            last_err = e;
                            last_status = None;
                        }
                    }
                }
            }
            break;
        };
        let (req_from, to) = if suffix_len.is_some() && !head_sent {
            (0u64, 0u64) // probe total length first via bytes=0-0
        } else {
            let chunk_end = pos.saturating_add(CHUNK - 1);
            (pos, end.map_or(chunk_end, |e| e.min(chunk_end)))
        };
        let client = if is_loopback_url(&r.url) { &*LOCAL_HTTP } else { &*HTTP };
        let mut req = client
            .get(&r.url)
            .header(reqwest::header::RANGE, format!("bytes={req_from}-{to}"));
        if let Some(ua) = &r.user_agent {
            req = req.header(reqwest::header::USER_AGENT, ua);
        }
        let send_budget = if head_sent { chunk_head_timeout } else { first_head_timeout };
        let up = match tokio::time::timeout(send_budget, req.send()).await {
            Ok(Ok(up)) => up,
            Ok(Err(e)) => {
                fails += 1;
                total_retries += 1;
                last_status = None;
                last_err = format_err_chain(&e);
                if !head_sent && !refreshed_initial {
                    refreshed_initial = true;
                    match resolve_fn(true).await {
                        Ok(fresh) => r_opt = Some(fresh),
                        Err(re) if !re.is_empty() => last_err = re,
                        Err(_) => {}
                    }
                }
                continue;
            }
            Err(_) => {
                fails += 1;
                total_retries += 1;
                last_status = None;
                last_err = "upstream request timed out before headers".to_string();
                if !head_sent {
                    had_byte0_stall = true;
                }
                if !head_sent && !refreshed_initial {
                    refreshed_initial = true;
                    match resolve_fn(true).await {
                        Ok(fresh) => r_opt = Some(fresh),
                        Err(re) if !re.is_empty() => last_err = re,
                        Err(_) => {}
                    }
                }
                continue;
            }
        };
        let code = up.status().as_u16();
        if code == 403
            || code == 410
            || code == 429
            || up.status().is_server_error()
            || (!head_sent && code >= 400 && code != 416)
        {
            fails += 1;
            total_retries += 1;
            last_status = Some(code);
            let body = read_bounded_body_snippet(up, 256).await;
            last_err = if body.is_empty() {
                format!("upstream HTTP {code}")
            } else {
                format!("upstream HTTP {code}: {body}")
            };
            match resolve_fn(true).await {
                Ok(fresh) => r_opt = Some(fresh),
                Err(re) if !re.is_empty() => {
                    last_err = re;
                }
                Err(_) => {}
            }
            continue;
        }
        if !head_sent {
            let parsed_cr = up
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .and_then(parse_content_range);
            if code == 416 {
                let mut headers = format!("HTTP/1.1 416 {}\r\n", up.status().canonical_reason().unwrap_or("Range Not Satisfiable"));
                if let Some(v) = up.headers().get("content-range").and_then(|v| v.to_str().ok()) {
                    headers.push_str(&format!("content-range: {v}\r\n"));
                }
                headers.push_str("Content-Length: 0\r\nConnection: close\r\n\r\n");
                sock.write_all(headers.as_bytes()).await?;
                return Ok(());
            }
            // Resolve suffix range `bytes=-N` once we learn `total` from the 206 probe.
            if let Some(n) = suffix_len {
                if let (206, Some((_, _, total))) = (code, parsed_cr) {
                    let Some(max_last) = total.checked_sub(1) else {
                        sock.write_all(b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
                        return Ok(());
                    };
                    start = total.saturating_sub(n);
                    want_end = Some(max_last);
                    pos = start;
                    end = Some(max_last);
                    suffix_len = None;
                    continue;
                }
            }
            let (Some((cr_start, _, total)), 206) = (parsed_cr, code) else {
                if code == 200 {
                    // Range ignored (200 OK): verify byte 0 arrives before committing headers so
                    // a DPI stall on byte 0 can still fall back cleanly on the same socket.
                    let up_total = up.content_length();
                    let (skip_bytes, limit_bytes, synth_206, headers) =
                        if let (Some(rg), Some(total)) = (range, up_total) {
                            if let Some((from, to_end)) = byte_range(Some(rg), total) {
                                let count = to_end.saturating_sub(from).saturating_add(1);
                                let ctype = up
                                    .headers()
                                    .get("content-type")
                                    .and_then(|v| v.to_str().ok())
                                    .unwrap_or("audio/mp4");
                                let h = format!(
                                    "HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {count}\r\nContent-Range: bytes {from}-{to_end}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                                );
                                (from, Some(count), true, h)
                            } else {
                                sock.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await?;
                                return Ok(());
                            }
                        } else {
                            let mut h = String::from("HTTP/1.1 200 OK\r\n");
                            for name in ["content-type", "content-length", "content-range"] {
                                if let Some(v) = up.headers().get(name).and_then(|v| v.to_str().ok()) {
                                    h.push_str(&format!("{name}: {v}\r\n"));
                                }
                            }
                            h.push_str("Accept-Ranges: bytes\r\nConnection: close\r\n\r\n");
                            (0u64, None, false, h)
                        };
                    if synth_206 && (skip_bytes > 0 || limit_bytes != up_total) {
                        tee = None;
                    }
                    let mut body = up.bytes_stream();
                    let first_res = match tokio::time::timeout(first_byte_timeout, async {
                            while let Some(item) = body.next().await {
                                match item {
                                    Ok(b) if b.is_empty() => continue,
                                    Ok(b) => return Ok(Some(b)),
                                    Err(e) => return Err(format_err_chain(&e)),
                                }
                            }
                            Ok(None)
                        })
                        .await
                        {
                            Ok(inner) => inner,
                            Err(_) => Err("stream failed before first byte (timeout)".to_string()),
                        };
                    let first_chunk = match first_res {
                        Ok(Some(b)) => Some(b),
                        Ok(None) => {
                            last_err = "stream failed before first byte (empty body)".to_string();
                            None
                        }
                        Err(e) => {
                            last_err = e;
                            None
                        }
                    };
                    let Some(first_chunk) = first_chunk else {
                        fails += 1;
                        total_retries += 1;
                        had_byte0_stall = true;
                        last_status = None;
                        if !refreshed_initial {
                            refreshed_initial = true;
                            if let Ok(fresh) = resolve_fn(true).await {
                                r_opt = Some(fresh);
                            }
                        }
                        continue;
                    };
                    sock.write_all(headers.as_bytes()).await?;
                    clear_proxy_err(orig_source, orig_id);
                    if head_only {
                        return Ok(());
                    }
                    let mut skip = skip_bytes;
                    let mut sent = 0u64;
                    let mut got = 0u64;
                    let mut handle_chunk = |chunk: &[u8]| -> Option<(usize, usize)> {
                        got = got.saturating_add(chunk.len() as u64);
                        let mut lo = 0usize;
                        if skip > 0 {
                            let n = chunk.len() as u64;
                            if n <= skip {
                                skip -= n;
                                return Some((0, 0));
                            }
                            lo = skip as usize;
                            skip = 0;
                        }
                        let mut hi = chunk.len();
                        if let Some(lim) = limit_bytes {
                            let rem = lim.saturating_sub(sent);
                            if rem == 0 {
                                return None;
                            }
                            if ((hi - lo) as u64) > rem {
                                hi = lo + rem as usize;
                            }
                        }
                        sent = sent.saturating_add((hi - lo) as u64);
                        Some((lo, hi))
                    };
                    if let Some((lo, hi)) = handle_chunk(&first_chunk) {
                        if lo < hi && sock.write_all(&first_chunk[lo..hi]).await.is_err() {
                            return Ok(());
                        }
                        if let Some(t) = tee.as_mut() {
                            t.write(&first_chunk);
                        }
                    }
                    while let Ok(Some(Ok(chunk))) = tokio::time::timeout(chunk_read_timeout, body.next()).await {
                        let Some((lo, hi)) = handle_chunk(&chunk) else {
                            break;
                        };
                        if lo < hi && sock.write_all(&chunk[lo..hi]).await.is_err() {
                            return Ok(());
                        }
                        if let Some(t) = tee.as_mut() {
                            t.write(&chunk);
                        }
                    }
                    if let Some(t) = tee.take() {
                        let full_from_zero =
                            skip_bytes == 0 && (!synth_206 || limit_bytes == up_total);
                        t.finish(full_from_zero && up_total.is_some_and(|n| n == got && n > 0));
                    }
                    return Ok(());
                }
                fails += 1;
                total_retries += 1;
                last_status = Some(code);
                last_err = format!("unexpected upstream HTTP {code}");
                if !refreshed_initial {
                    refreshed_initial = true;
                    if let Ok(fresh) = resolve_fn(true).await {
                        r_opt = Some(fresh);
                    }
                }
                continue;
            };
            if cr_start != pos {
                fails += 1;
                total_retries += 1;
                last_status = Some(code);
                last_err = format!("upstream Content-Range start mismatch ({cr_start} != {pos})");
                continue;
            }
            let Some(max_last) = total.checked_sub(1) else {
                sock.write_all(b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
                return Ok(());
            };
            if start >= total {
                sock.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await?;
                return Ok(());
            }
            let last = want_end.map_or(max_last, |w| w.min(max_last));
            let Some(len) = last.checked_sub(start).and_then(|d| d.checked_add(1)) else {
                sock.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await?;
                return Ok(());
            };
            let ctype = up.headers().get("content-type").and_then(|v| v.to_str().ok()).unwrap_or("audio/mp4").to_string();
            let head = if range.is_some() {
                format!("HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nContent-Range: bytes {start}-{last}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
            } else {
                format!("HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
            };
            let mut body = up.bytes_stream();
            // Verify byte 0 actually arrives before writing HTTP headers to `sock` so a
            // DPI throttle/drop right after 206 headers can still fall back cleanly.
            let first_res = match tokio::time::timeout(first_byte_timeout, async {
                while let Some(item) = body.next().await {
                    match item {
                        Ok(b) if b.is_empty() => continue,
                        Ok(b) => return Ok(Some(b)),
                        Err(e) => return Err(format_err_chain(&e)),
                    }
                }
                Ok(None)
            })
            .await
            {
                Ok(inner) => inner,
                Err(_) => Err("stream failed before first byte (timeout)".to_string()),
            };
            let first_chunk = match first_res {
                Ok(Some(b)) => Some(b),
                Ok(None) => {
                    last_err = "stream failed before first byte (empty body)".to_string();
                    None
                }
                Err(e) => {
                    last_err = e;
                    None
                }
            };
            let Some(first_chunk) = first_chunk else {
                fails += 1;
                total_retries += 1;
                had_byte0_stall = true;
                last_status = None;
                if !refreshed_initial {
                    refreshed_initial = true;
                    if let Ok(fresh) = resolve_fn(true).await {
                        r_opt = Some(fresh);
                    }
                }
                continue;
            };
            file_size = Some(total);
            end = Some(last);
            sock.write_all(head.as_bytes()).await?;
            head_sent = true;
            clear_proxy_err(orig_source, orig_id);
            if head_only {
                return Ok(());
            }
            let rem0 = last.saturating_add(1).saturating_sub(pos);
            let take0 = (first_chunk.len() as u64).min(rem0) as usize;
            if take0 > 0 {
                if sock.write_all(&first_chunk[..take0]).await.is_err() {
                    return Ok(());
                }
                pos = pos.saturating_add(take0 as u64);
                if let Some(t) = tee.as_mut() {
                    t.write(&first_chunk[..take0]);
                }
            }
            let before = pos;
            while pos <= last {
                let Ok(Some(item)) = tokio::time::timeout(chunk_read_timeout, body.next()).await else {
                    break;
                };
                let Ok(chunk) = item else { break };
                let rem = last.saturating_add(1).saturating_sub(pos);
                let take = (chunk.len() as u64).min(rem) as usize;
                if take == 0 {
                    break;
                }
                if sock.write_all(&chunk[..take]).await.is_err() {
                    return Ok(());
                }
                pos = pos.saturating_add(take as u64);
                if let Some(t) = tee.as_mut() {
                    t.write(&chunk[..take]);
                }
            }
            let target_to = to.min(last);
            if pos > target_to {
                fails = 0;
            } else {
                total_retries += 1;
                if pos == before {
                    fails += 1;
                }
            }
            continue;
        }
        // Once headers have been sent to the player, strictly require 206 Partial Content
        // whose Content-Range begins at `pos` so 200 OK / 404 / error HTML can never be
        // spliced into the active audio stream or Tee cache.
        let cr_ok = code == 206
            && up
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .and_then(parse_content_range)
                .is_some_and(|(cr_start, _, _)| cr_start == pos);
        if !cr_ok {
            fails += 1;
            total_retries += 1;
            last_status = Some(code);
            last_err = format!("unexpected continuation HTTP {code} at offset {pos}");
            if let Ok(fresh) = resolve_fn(true).await {
                r_opt = Some(fresh);
            }
            continue;
        }
        let Some(last) = end else {
            break;
        };
        let mut body = up.bytes_stream();
        let before = pos;
        while pos <= last {
            let Ok(Some(item)) = tokio::time::timeout(chunk_read_timeout, body.next()).await else {
                break;
            };
            let Ok(chunk) = item else { break }; // dropped mid-piece: re-request from `pos`
            let rem = last.saturating_add(1).saturating_sub(pos);
            let take = (chunk.len() as u64).min(rem) as usize;
            if take == 0 {
                break;
            }
            if sock.write_all(&chunk[..take]).await.is_err() {
                return Ok(()); // the player hung up (seek / stop)
            }
            pos = pos.saturating_add(take as u64);
            if let Some(t) = tee.as_mut() {
                t.write(&chunk[..take]);
            }
        }
        let target_to = to.min(last);
        if pos > target_to {
            fails = 0;
        } else {
            total_retries += 1;
            if pos == before {
                fails += 1;
            }
        }
    }
    if !head_sent {
        let err_code = classify_error_code(source, last_status, &last_err, had_byte0_stall);
        let err_detail = if last_err.is_empty() {
            "stream failed before first byte".to_string()
        } else {
            last_err
        };
        return fallback_fn(sock, tee, err_code, err_detail).await;
    }
    if let Some(t) = tee.take() {
        t.finish(start == 0 && head_sent && file_size == Some(pos));
    }
    Ok(())
}

/// SoundCloud's trending chart — the home screen's «Моя волна» carousel until the
/// real wave moves into the core.
pub async fn trending() -> anyhow::Result<Vec<Track>> {
    let list = RT.spawn(async { with_timeout(polyhrome_provider_soundcloud::trending()).await }).await??;
    Ok(list.into_iter().map(to_track).collect())
}

/// Search-box autocomplete (SoundCloud's query suggestions).
pub async fn suggest(prefix: String) -> anyhow::Result<Vec<String>> {
    Ok(RT.spawn(async move { polyhrome_provider_soundcloud::suggest(&prefix).await }).await??)
}

/// A source that never answers must not hang a screen (the home page waited forever
/// on «Моя волна» when one related-tracks request stalled): give up after 12 s.
async fn with_timeout<T, E: Into<anyhow::Error>>(f: impl std::future::Future<Output = Result<T, E>>) -> anyhow::Result<T> {
    match tokio::time::timeout(std::time::Duration::from_secs(12), f).await {
        Ok(r) => r.map_err(Into::into),
        Err(_) => Err(anyhow::anyhow!("source timed out")),
    }
}

async fn related_on(source: &str, id: &str) -> anyhow::Result<Vec<Track>> {
    let id2 = id.to_string();
    let list = match source {
        "youtube" => RT.spawn(async move { with_timeout(polyhrome_provider_youtube::radio(&id2)).await }).await??,
        "soundcloud" => RT.spawn(async move { with_timeout(polyhrome_provider_soundcloud::related_tracks(&id2)).await }).await??,
        _ => anyhow::bail!("no related on {source}"),
    };
    Ok(list.into_iter().map(to_track).filter(|t| t.id != id).collect())
}

/// Tracks similar to this one: SoundCloud "related" / YouTube radio. Some tracks have
/// none (a removed video, a tiny upload, Bandcamp, a file from the phone): then the same
/// song's on the other service, then more by the artist — «Похожие» is never empty
/// while the song exists somewhere.
pub async fn related(source: String, id: String) -> anyhow::Result<Vec<Track>> {
    let direct = related_on(&source, &id).await;
    if direct.as_ref().is_ok_and(|l| l.len() >= 5) {
        return direct;
    }
    let meta = META.lock().unwrap_or_else(|p| p.into_inner()).get(&format!("{source}:{id}")).cloned();
    if let Some((title, artist, dur)) = meta {
        let (s2, i2) = (source.clone(), id.clone());
        let alts = RT.spawn(async move { super::import::alternatives(&title, &artist, dur, (&s2, &i2)).await }).await.unwrap_or_default();
        for t in alts.iter().take(2) {
            if let Ok(l) = related_on(&t.source, &t.id).await {
                if l.len() >= 5 {
                    return Ok(l);
                }
            }
        }
        let artist = META.lock().unwrap_or_else(|p| p.into_inner()).get(&format!("{source}:{id}")).map(|m| m.1.clone()).unwrap_or_default();
        if !artist.trim().is_empty() {
            if let Ok(l) = search_in(artist, "all".into()).await {
                let l: Vec<Track> = l.into_iter().filter(|t| !(t.source == source && t.id == id)).collect();
                if !l.is_empty() {
                    return Ok(l);
                }
            }
        }
    }
    direct
}

/// An artist's page on one source.
#[derive(Debug, Clone)]
pub struct Artist {
    pub name: String,
    pub avatar: Option<String>,
    /// Subscribers / followers as the source gives them ("3445351" or "10,1 млн").
    pub followers: Option<String>,
    pub tracks: Vec<Track>,
}

/// The artist's real profile: their SoundCloud account (pinned by `seed_id` when that
/// track was uploaded by them) or their YouTube Music artist page. Exact name match only.
pub async fn artist(source: String, name: String, seed_id: Option<String>) -> anyhow::Result<Artist> {
    let p = RT
        .spawn(async move {
            match source.as_str() {
                "youtube" => polyhrome_provider_youtube::artist_profile(&name).await,
                "spotify" => polyhrome_provider_spotify::artist_profile(&name).await,
                _ => polyhrome_provider_soundcloud::artist_profile(seed_id.as_deref(), &name).await,
            }
        })
        .await??;
    Ok(Artist {
        name: p.name,
        avatar: p.avatar_url,
        followers: p.subtitle,
        tracks: p.tracks.into_iter().map(to_track).collect(),
    })
}

// ───────────────────────── offline downloads
// A downloaded track is the exact byte stream the proxy serves, saved under
// `<offline dir>/<hex source:id>.audio`; the proxy then plays it from disk.

static OFFLINE_DIR: OnceLock<std::path::PathBuf> = OnceLock::new();

/// Where downloads live (call once at start-up, e.g. app support dir + "/offline").
pub fn set_offline_dir(dir: String) -> anyhow::Result<()> {
    let d = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&d)?;
    let _ = OFFLINE_DIR.set(d);
    load_subst_disk();
    Ok(())
}

fn offline_path_in(dir: &std::path::Path, source: &str, id: &str) -> std::path::PathBuf {
    dir.join(format!("{}.audio", disk_stem(source, id)))
}

fn legacy_offline_path_in(dir: &std::path::Path, source: &str, id: &str) -> Option<std::path::PathBuf> {
    Some(dir.join(format!("{}.audio", legacy_disk_stem(source, id)?)))
}

fn non_empty_file(p: std::path::PathBuf) -> Option<std::path::PathBuf> {
    p.metadata().map(|m| m.is_file() && m.len() > 0).unwrap_or(false).then_some(p)
}

fn offline_file_in(dir: &std::path::Path, source: &str, id: &str) -> Option<std::path::PathBuf> {
    non_empty_file(offline_path_in(dir, source, id))
        .or_else(|| legacy_offline_path_in(dir, source, id).and_then(non_empty_file))
}

fn offline_path(source: &str, id: &str) -> Option<std::path::PathBuf> {
    Some(offline_path_in(OFFLINE_DIR.get()?, source, id))
}

fn offline_file(source: &str, id: &str) -> Option<std::path::PathBuf> {
    offline_file_in(OFFLINE_DIR.get()?, source, id)
}

pub fn is_downloaded(source: String, id: String) -> bool {
    offline_file(&source, &id).is_some()
}

struct TempFileGuard(Option<std::path::PathBuf>);
impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if let Some(p) = self.0.take() {
            let _ = std::fs::remove_file(p);
        }
    }
}

/// Downloads the whole track for offline listening (through the proxy itself, so
/// HLS / YouTube are handled the same way playback does).
pub async fn download(source: String, id: String) -> anyhow::Result<()> {
    let path = offline_path(&source, &id).ok_or_else(|| anyhow::anyhow!("папка загрузок не задана"))?;
    if offline_file(&source, &id).is_some() {
        return Ok(());
    }
    if let Some(cached) = cache_file(&source, &id) {
        if std::fs::rename(&cached, &path).is_ok() {
            return Ok(());
        }
    }
    let url = proxy_url(&source, &id);
    let seq = DOWNLOAD_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = sibling_temp_path(&path, "part", seq);
    RT.spawn(async move {
        let mut guard = TempFileGuard(Some(tmp.clone()));
        let resp = LOCAL_HTTP.get(&url).header("X-Poly-NoCache", "1").send().await?;
        if !resp.status().is_success() {
            let status = resp.status();
            let code = resp
                .headers()
                .get("x-poly-error-code")
                .and_then(|v| v.to_str().ok())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let snippet = read_bounded_body_snippet(resp, 512).await;
            if let Some(c) = code {
                let clean = snippet
                    .strip_prefix(&format!("[poly:{c}]"))
                    .map(str::trim)
                    .unwrap_or(snippet.as_str());
                if clean.is_empty() {
                    anyhow::bail!("[poly:{c}] HTTP {status}");
                }
                anyhow::bail!("[poly:{c}] HTTP {status}: {clean}");
            }
            anyhow::bail!("HTTP {status}");
        }
        let mut f = tokio::fs::File::create(&tmp).await?;
        let mut body = resp.bytes_stream();
        let mut written = 0u64;
        while let Some(chunk) = body.next().await {
            let chunk = chunk?;
            f.write_all(&chunk).await?;
            written = written.saturating_add(chunk.len() as u64);
        }
        f.flush().await?;
        drop(f);
        if written == 0 {
            anyhow::bail!("empty audio download");
        }
        tokio::fs::rename(&tmp, &path).await?;
        guard.0 = None;
        Ok(())
    })
    .await?
}

pub fn remove_download(source: String, id: String) {
    if let Some(dir) = OFFLINE_DIR.get() {
        let _ = std::fs::remove_file(offline_path_in(dir, &source, &id));
        if let Some(legacy) = legacy_offline_path_in(dir, &source, &id) {
            let _ = std::fs::remove_file(legacy);
        }
    }
}

/// (number of downloaded tracks, total megabytes)
pub fn downloads_size() -> (u32, f64) {
    let Some(dir) = OFFLINE_DIR.get() else { return (0, 0.0) };
    let mut n = 0;
    let mut bytes = 0u64;
    if let Ok(rd) = std::fs::read_dir(dir) {
        for e in rd.flatten() {
            if e.path().extension().is_some_and(|x| x == "audio") {
                n += 1;
                bytes += e.metadata().map(|m| m.len()).unwrap_or(0);
            }
        }
    }
    (n, bytes as f64 / 1_048_576.0)
}

pub fn clear_downloads() {
    if let Some(dir) = OFFLINE_DIR.get() {
        let _ = std::fs::remove_dir_all(dir);
        let _ = std::fs::create_dir_all(dir);
    }
}

// ───────────────────────── listening cache
// A track played from the start to the end is kept as `<support>/cache/<hex>.audio`
// and served from disk next time. Least recently played files go first once the
// cache is over its limit (0 = no limit).

static CACHE_LIMIT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(2048 * 1024 * 1024);
static TEE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static CACHE_ON: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(true);

/// Off: nothing new is cached (what is already cached still plays until cleared).
pub fn set_cache_enabled(on: bool) {
    CACHE_ON.store(on, std::sync::atomic::Ordering::Relaxed);
}

fn cache_dir() -> Option<std::path::PathBuf> {
    Some(OFFLINE_DIR.get()?.parent()?.join("cache"))
}

fn cache_path_in(dir: &std::path::Path, source: &str, id: &str) -> std::path::PathBuf {
    dir.join(format!("{}.audio", disk_stem(source, id)))
}

fn legacy_cache_path_in(dir: &std::path::Path, source: &str, id: &str) -> Option<std::path::PathBuf> {
    Some(dir.join(format!("{}.audio", legacy_disk_stem(source, id)?)))
}

fn cache_path(source: &str, id: &str) -> Option<std::path::PathBuf> {
    Some(cache_path_in(&cache_dir()?, source, id))
}

fn mp4_desc_len(b: &[u8], at: usize) -> Option<(u8, usize, usize)> {
    let tag = *b.get(at)?;
    let mut len = 0usize;
    let mut i = at.checked_add(1)?;
    for _ in 0..4 {
        let c = *b.get(i)?;
        i = i.checked_add(1)?;
        len = (len << 7) | (c & 0x7f) as usize;
        if c & 0x80 == 0 {
            break;
        }
    }
    let end = i.checked_add(len)?;
    (end <= b.len()).then_some((tag, i, end))
}

fn mp4_esds_is_sbr_he_aac(b: &[u8], s: usize, e: usize) -> bool {
    if e > b.len() || s.saturating_add(4) > e {
        return false;
    }
    let Some((tag, es, es_end)) = mp4_desc_len(&b[..e], s + 4) else { return false };
    if tag != 3 || es_end > e {
        return false;
    }
    let es_buf = &b[..es_end];
    let Some(flags_off) = es.checked_add(2) else { return false };
    let Some(&flags) = es_buf.get(flags_off) else { return false };
    let Some(mut at) = es.checked_add(3) else { return false };
    if flags & 0x80 != 0 {
        at = at.saturating_add(2);
    }
    if flags & 0x40 != 0 {
        let Some(&url_len) = es_buf.get(at) else { return false };
        at = at.saturating_add(1 + url_len as usize);
    }
    if flags & 0x20 != 0 {
        at = at.saturating_add(2);
    }
    let Some((tag, dc, dc_end)) = mp4_desc_len(es_buf, at) else { return false };
    if tag != 4 || dc_end > es_end {
        return false;
    }
    let Some(dc_off) = dc.checked_add(13) else { return false };
    let Some((tag, asc, asc_end)) = mp4_desc_len(&b[..dc_end], dc_off) else { return false };
    if tag != 5 || asc_end > dc_end {
        return false;
    }
    let asc_buf = &b[..asc_end];
    let Some(asc_next) = asc.checked_add(1) else { return false };
    let (Some(&a), Some(&c)) = (asc_buf.get(asc), asc_buf.get(asc_next)) else { return false };
    let object_type = a >> 3;
    let freq_index = ((a & 7) << 1) | (c >> 7);
    // Explicit HE-AAC (5 = SBR, 29 = SBR+PS) or implicit-SBR half-rate core (<= 24 kHz: idx 6..=12).
    object_type == 5 || object_type == 29 || (6..=12).contains(&freq_index)
}

fn mp4_walk_is_sbr_he_aac(b: &[u8], mut at: usize, end: usize, depth: usize) -> bool {
    if depth > 16 || end > b.len() {
        return false;
    }
    while at.checked_add(8).is_some_and(|n| n <= end) {
        let size = u32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]) as usize;
        let kind = &b[at + 4..at + 8];
        let (head, box_end) = match size {
            0 => (8usize, end),
            1 => {
                if at.checked_add(16).is_none_or(|n| n > end) {
                    break;
                }
                let ext_u64 = u64::from_be_bytes(b[at + 8..at + 16].try_into().unwrap_or([0; 8]));
                let Ok(ext) = usize::try_from(ext_u64) else {
                    break;
                };
                (16usize, at.saturating_add(ext).min(end))
            }
            s => (8usize, at.saturating_add(s).min(end)),
        };
        let Some(s) = at.checked_add(head) else {
            break;
        };
        if box_end <= s {
            break;
        }
        if kind == b"esds" {
            if mp4_esds_is_sbr_he_aac(b, s, box_end) {
                return true;
            }
        } else if kind == b"mp4a" {
            if s.checked_add(26).is_some_and(|n| n <= box_end) {
                let sr = u16::from_be_bytes([b[s + 24], b[s + 25]]);
                if (1..=24_000).contains(&sr) {
                    return true;
                }
            }
            if s.checked_add(28).is_some_and(|n| n < box_end)
                && mp4_walk_is_sbr_he_aac(b, s + 28, box_end, depth + 1)
            {
                return true;
            }
        } else if kind == b"stsd" {
            if s.checked_add(8).is_some_and(|n| n < box_end)
                && mp4_walk_is_sbr_he_aac(b, s + 8, box_end, depth + 1)
            {
                return true;
            }
        } else if matches!(kind, b"moov" | b"trak" | b"mdia" | b"minf" | b"stbl") {
            if mp4_walk_is_sbr_he_aac(b, s, box_end, depth + 1) {
                return true;
            }
        }
        at = box_end;
    }
    false
}

/// Detects cached ISO-MP4 files containing HE-AAC / SBR (<= 24 kHz core, e.g. YouTube `itag 139`).
/// Symphonia on desktop drops SBR (> 8 kHz), so evicting these on lookup self-heals previously
/// cached tracks without wiping good cache entries.
fn is_sbr_he_aac_mp4_bytes(head: &[u8]) -> bool {
    head.len() >= 16 && &head[4..8] == b"ftyp" && mp4_walk_is_sbr_he_aac(head, 0, head.len(), 0)
}

#[cfg(any(windows, target_os = "linux"))]
fn is_sbr_he_aac_mp4_file(path: &std::path::Path) -> bool {
    use std::io::Read;
    let Ok(mut f) = std::fs::File::open(path) else { return false };
    let mut buf = vec![0u8; 64 * 1024];
    let Ok(n) = f.read(&mut buf) else { return false };
    buf.truncate(n);
    is_sbr_he_aac_mp4_bytes(&buf)
}

fn cache_file_in(dir: &std::path::Path, source: &str, id: &str) -> Option<std::path::PathBuf> {
    let path = non_empty_file(cache_path_in(dir, source, id))
        .or_else(|| legacy_cache_path_in(dir, source, id).and_then(non_empty_file))?;
    #[cfg(any(windows, target_os = "linux"))]
    if is_sbr_he_aac_mp4_file(&path) {
        let _ = std::fs::remove_file(&path);
        return None;
    }
    Some(path)
}

fn cache_file(source: &str, id: &str) -> Option<std::path::PathBuf> {
    cache_file_in(&cache_dir()?, source, id)
}

/// Marks a cached file as just played (its mtime is the LRU clock).
fn touch(p: &std::path::Path) {
    if let Ok(f) = std::fs::File::options().append(true).open(p) {
        let _ = f.set_modified(std::time::SystemTime::now());
    }
}

/// Copies a stream into a private temp file while the player receives it; the copy
/// becomes the cached track only if the whole file arrived. Dropped unfinished
/// (seek, stop, error) → the temp file is removed.
struct Tee {
    file: Option<std::fs::File>,
    tmp: std::path::PathBuf,
    dst: std::path::PathBuf,
}

impl Tee {
    fn open(source: &str, id: &str) -> Option<Tee> {
        if !CACHE_ON.load(std::sync::atomic::Ordering::Relaxed) {
            return None;
        }
        let dst = cache_path(source, id)?;
        std::fs::create_dir_all(dst.parent()?).ok()?;
        let n = TEE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let tmp = sibling_temp_path(&dst, "part", n);
        let file = std::fs::File::create(&tmp).ok()?;
        Some(Tee { file: Some(file), tmp, dst })
    }

    fn write(&mut self, b: &[u8]) {
        use std::io::Write;
        if let Some(f) = self.file.as_mut() {
            if f.write_all(b).is_err() {
                self.file = None; // disk full etc.: keep playing, just don't cache
            }
        }
    }

    fn finish(mut self, complete: bool) {
        if let Some(f) = self.file.take() {
            drop(f);
            if complete && std::fs::rename(&self.tmp, &self.dst).is_ok() {
                schedule_evict_cache();
            }
        }
    }
}

impl Drop for Tee {
    fn drop(&mut self) {
        self.file = None;
        let _ = std::fs::remove_file(&self.tmp);
    }
}

fn schedule_evict_cache() {
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        handle.spawn_blocking(evict_cache);
    } else {
        std::thread::spawn(evict_cache);
    }
}

fn cache_entries() -> Vec<(std::path::PathBuf, u64, std::time::SystemTime)> {
    let Some(dir) = cache_dir() else { return Vec::new() };
    let Ok(rd) = std::fs::read_dir(dir) else { return Vec::new() };
    rd.flatten()
        .filter(|e| e.path().extension().is_some_and(|x| x == "audio"))
        .filter_map(|e| {
            let m = e.metadata().ok()?;
            Some((e.path(), m.len(), m.modified().ok()?))
        })
        .collect()
}

fn prune_stale_temp_files(dir: &std::path::Path, min_age: Option<Duration>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    let now = std::time::SystemTime::now();
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(name_str) = name.to_str() else { continue };
        if !is_temp_cache_file(name_str) {
            continue;
        }
        if let Some(age) = min_age {
            let old_enough = e
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| now.duration_since(t).ok())
                .is_some_and(|d| d >= age);
            if !old_enough {
                continue;
            }
        }
        let _ = std::fs::remove_file(e.path());
    }
}

fn evict_cache() {
    let _guard = EVICT_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(dir) = cache_dir() {
        prune_stale_temp_files(&dir, Some(Duration::from_secs(10 * 60)));
    }
    let limit = CACHE_LIMIT.load(std::sync::atomic::Ordering::Relaxed);
    if limit == 0 {
        return;
    }
    let mut files = cache_entries();
    let mut total: u64 = files.iter().map(|f| f.1).sum();
    files.sort_by_key(|f| f.2); // oldest first
    for (path, len, _) in files {
        if total <= limit {
            break;
        }
        if std::fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(len);
        }
    }
}

/// Cache size limit in megabytes (0 = no limit); trims the cache right away.
pub fn set_cache_limit_mb(mb: u64) {
    CACHE_LIMIT.store(mb.saturating_mul(1024 * 1024), std::sync::atomic::Ordering::Relaxed);
    schedule_evict_cache(); // walks the whole cache folder: not on the start path
}

/// (number of cached tracks, total megabytes)
pub fn cache_size() -> (u32, f64) {
    let files = cache_entries();
    (files.len() as u32, files.iter().map(|f| f.1).sum::<u64>() as f64 / 1_048_576.0)
}

pub fn clear_cache() {
    let _guard = EVICT_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    for (path, _, _) in cache_entries() {
        let _ = std::fs::remove_file(path);
    }
    if let Some(dir) = cache_dir() {
        prune_stale_temp_files(&dir, None);
    }
}

static LAST_STREAM_QUALITY: std::sync::atomic::AtomicU32 =
    std::sync::atomic::AtomicU32::new(u32::MAX);

/// Stream quality cap in kbit/s (0 = best available). Applies to YouTube (the only
/// source offering several bitrates); already resolved URLs are dropped and, when
/// changing quality mid-session, the disk playback cache is cleared so old low-bitrate
/// cached files never stick.
pub fn set_stream_quality(max_kbps: u32) {
    let prev = LAST_STREAM_QUALITY.swap(max_kbps, std::sync::atomic::Ordering::Relaxed);
    polyhrome_provider_youtube::set_max_audio_kbps(max_kbps);
    RESOLVED
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .retain(|k, _| !k.starts_with("youtube:") && !k.starts_with("spotify:"));
    CHUNK0_CACHE
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .clear();
    if prev != u32::MAX && prev != max_kbps {
        clear_cache();
    }
}

/// Detects the real audio container MIME type from leading magic bytes (plus bytes
/// after any leading ID3v2 tag) so Android Media3/ExoPlayer chooses the right extractor
/// (`AdtsExtractor`, `Mp4Extractor`, etc.) instead of forcing `Mp3Extractor`.
fn detect_audio_mime_with_audio_head(head: &[u8], after_id3: &[u8]) -> &'static str {
    if head.len() >= 8 && &head[4..8] == b"ftyp" {
        return "audio/mp4";
    }
    if head.len() >= 4 && head[0..4] == [0x1A, 0x45, 0xDF, 0xA3] {
        return "audio/webm";
    }
    if head.len() >= 4 && &head[0..4] == b"fLaC" {
        return "audio/flac";
    }
    if head.len() >= 4 && &head[0..4] == b"OggS" {
        return "audio/ogg";
    }
    if head.len() >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"WAVE" {
        return "audio/wav";
    }
    // ADTS sync word: 12 bits of 1s (0xFFF), layer bits == 00 ((b[1] & 0x06) == 0).
    // MP3 frames have layer != 00 (Layer III has (b[1] & 0x06) == 0x02).
    if (head.len() >= 2 && head[0] == 0xFF && (head[1] & 0xF6) == 0xF0)
        || (after_id3.len() >= 2 && after_id3[0] == 0xFF && (after_id3[1] & 0xF6) == 0xF0)
    {
        return "audio/aac";
    }
    "audio/mpeg"
}

#[allow(dead_code)]
fn detect_audio_mime(head: &[u8]) -> &'static str {
    detect_audio_mime_with_audio_head(head, strip_leading_id3(head))
}

fn id3v2_tag_len(buf: &[u8]) -> Option<usize> {
    if buf.len() < 10 || &buf[0..3] != b"ID3" {
        return None;
    }
    if (buf[6] | buf[7] | buf[8] | buf[9]) & 0x80 != 0 {
        return None;
    }
    let sz = (((buf[6] & 0x7F) as usize) << 21)
        | (((buf[7] & 0x7F) as usize) << 14)
        | (((buf[8] & 0x7F) as usize) << 7)
        | ((buf[9] & 0x7F) as usize);
    let footer = if (buf[5] & 0x10) != 0 { 10 } else { 0 };
    Some(10usize.saturating_add(sz).saturating_add(footer))
}

/// Returns the byte length of valid leading non-HLS ID3v2 tags to preserve when
/// repairing an MP3's seek table (so embedded album art / title / artist tags stay intact).
fn preservable_id3_prefix_len(raw: &[u8]) -> usize {
    let mut off = 0usize;
    while off + 10 <= raw.len() {
        let slice = &raw[off..];
        if has_hls_id3_timestamp(slice) {
            return 0;
        }
        let Some(tag_len) = id3v2_tag_len(slice) else {
            break;
        };
        if off.saturating_add(tag_len) > raw.len() {
            break;
        }
        off += tag_len;
    }
    off
}

fn has_hls_id3_timestamp(buf: &[u8]) -> bool {
    if buf.len() < 10 || &buf[0..3] != b"ID3" {
        return false;
    }
    let sz = (((buf[6] & 0x7F) as usize) << 21)
        | (((buf[7] & 0x7F) as usize) << 14)
        | (((buf[8] & 0x7F) as usize) << 7)
        | ((buf[9] & 0x7F) as usize);
    let end = (10usize.saturating_add(sz)).min(buf.len()).min(512);
    const NEEDLE: &[u8] = b"transportStreamTimestamp";
    buf[..end].windows(NEEDLE.len()).any(|w| w == NEEDLE)
}

fn strip_leading_id3(mut seg: &[u8]) -> &[u8] {
    while seg.len() >= 10 && &seg[0..3] == b"ID3" {
        let sz = (((seg[6] & 0x7F) as usize) << 21)
            | (((seg[7] & 0x7F) as usize) << 14)
            | (((seg[8] & 0x7F) as usize) << 7)
            | ((seg[9] & 0x7F) as usize);
        let footer = if (seg[5] & 0x10) != 0 { 10 } else { 0 };
        let end = 10usize.saturating_add(sz).saturating_add(footer);
        if end > seg.len() {
            break;
        }
        seg = &seg[end..];
    }
    if seg.len() >= 128 && &seg[seg.len() - 128..seg.len() - 125] == b"TAG" {
        seg = &seg[..seg.len() - 128];
    }
    seg
}

#[derive(Clone, Copy)]
struct Mp3L3Frame {
    ver_bits: u8,
    sr_idx: u8,
    chan_mode: u8,
    frame_len: usize,
    side_info_len: usize,
}

fn parse_mp3_l3_header(hdr: u32) -> Option<Mp3L3Frame> {
    if (hdr & 0xFFE0_0000) != 0xFFE0_0000 {
        return None;
    }
    let ver_bits = ((hdr >> 19) & 3) as u8;
    let layer_bits = ((hdr >> 17) & 3) as u8;
    if ver_bits == 1 || layer_bits != 1 {
        return None;
    }
    let bitrate_idx = ((hdr >> 12) & 0xF) as u8;
    let sr_idx = ((hdr >> 10) & 3) as u8;
    if bitrate_idx == 0 || bitrate_idx == 15 || sr_idx == 3 {
        return None;
    }
    let padding = ((hdr >> 9) & 1) as usize;
    let chan_mode = ((hdr >> 6) & 3) as u8;

    const BR_V1: [usize; 16] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0];
    const BR_V2: [usize; 16] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0];
    const SR_V1: [usize; 3] = [44100, 48000, 32000];
    const SR_V2: [usize; 3] = [22050, 24000, 16000];
    const SR_V25: [usize; 3] = [11025, 12000, 8000];

    let (kbps, sr, coeff, side_info_len) = match ver_bits {
        3 => (BR_V1[bitrate_idx as usize], SR_V1[sr_idx as usize], 144usize, if chan_mode == 3 { 17 } else { 32 }),
        2 => (BR_V2[bitrate_idx as usize], SR_V2[sr_idx as usize], 72usize, if chan_mode == 3 { 9 } else { 17 }),
        0 => (BR_V2[bitrate_idx as usize], SR_V25[sr_idx as usize], 72usize, if chan_mode == 3 { 9 } else { 17 }),
        _ => return None,
    };
    let frame_len = (coeff * kbps * 1000) / sr + padding;
    if frame_len < 4 + side_info_len {
        return None;
    }
    Some(Mp3L3Frame { ver_bits, sr_idx, chan_mode, frame_len, side_info_len })
}

/// Verifies that at least `min_frames` consecutive valid MPEG Layer III frames matching
/// `(first.ver_bits, first.sr_idx)` begin at `start` (skipping up to 4 valid embedded
/// ID3v2 tags between frames, as found in legacy HLS MP3 streams). Prevents misclassifying
/// non-MP3 containers (WMA, AIFF, APE, WavPack) or leading junk with accidental sync bytes.
fn has_consecutive_mp3_frames(
    buf: &[u8],
    start: usize,
    first: Mp3L3Frame,
    min_frames: usize,
    remaining_file_len: u64,
) -> bool {
    let Some(mut cur) = start.checked_add(first.frame_len) else {
        return false;
    };
    if cur > buf.len() || (cur as u64) > remaining_file_len {
        return false;
    }
    let mut count = 1usize;
    let mut id3_skips = 0usize;
    while count < min_frames {
        while id3_skips < 4 && cur + 10 <= buf.len() && &buf[cur..cur + 3] == b"ID3" {
            let Some(tag_len) = id3v2_tag_len(&buf[cur..]) else {
                break;
            };
            let Some(next_cur) = cur.checked_add(tag_len) else {
                return false;
            };
            if next_cur > buf.len() {
                return false;
            }
            cur = next_cur;
            id3_skips += 1;
        }
        if cur + 4 > buf.len() {
            return false;
        }
        let hdr = u32::from_be_bytes([buf[cur], buf[cur + 1], buf[cur + 2], buf[cur + 3]]);
        let Some(next) = parse_mp3_l3_header(hdr) else {
            return false;
        };
        if next.ver_bits != first.ver_bits || next.sr_idx != first.sr_idx {
            return false;
        }
        let Some(next_end) = cur.checked_add(next.frame_len) else {
            return false;
        };
        if (next_end as u64) > remaining_file_len {
            return false;
        }
        count += 1;
        if count < min_frames && next_end > buf.len() {
            return false;
        }
        cur = next_end;
    }
    true
}

/// Checks whether the first MPEG Layer III frame after any ID3v2 tag already has a
/// healthy `Xing` seek header (`FRAMES | BYTES | TOC`, accurate `total_bytes`, and a
/// monotonic non-zero 100-entry TOC). Returns `true` for non-MP3 data or healthy MP3s,
/// and `false` when the MP3 is missing a seek table or has a broken/zeroed `Xing`/`VBRI`
/// header (which causes Android Media3 `XingSeeker` to snap seeks back to `0:00`).
fn has_healthy_mp3_xing(after_id3: &[u8], remaining_file_len: u64) -> bool {
    let mut pos = 0usize;
    let scan_end = after_id3.len().min(4096);
    while pos + 4 <= scan_end {
        if after_id3[pos] == 0x00 {
            pos += 1;
            continue;
        }
        let hdr = u32::from_be_bytes([
            after_id3[pos],
            after_id3[pos + 1],
            after_id3[pos + 2],
            after_id3[pos + 3],
        ]);
        let Some(info) = parse_mp3_l3_header(hdr) else {
            pos += 1;
            continue;
        };
        if !has_consecutive_mp3_frames(after_id3, pos, info, 3, remaining_file_len) {
            pos += 1;
            continue;
        }
        let has_crc = ((hdr >> 16) & 1) == 0;
        let tag_off = pos + 4 + if has_crc { 2 } else { 0 } + info.side_info_len;
        if tag_off + 116 > pos + info.frame_len {
            return false;
        }
        if &after_id3[tag_off..tag_off + 4] != b"Xing" {
            return false;
        }
        let flags = u32::from_be_bytes([
            after_id3[tag_off + 4],
            after_id3[tag_off + 5],
            after_id3[tag_off + 6],
            after_id3[tag_off + 7],
        ]);
        if (flags & 0x07) != 0x07 {
            return false;
        }
        let total_frames = u32::from_be_bytes([
            after_id3[tag_off + 8],
            after_id3[tag_off + 9],
            after_id3[tag_off + 10],
            after_id3[tag_off + 11],
        ]);
        let total_bytes = u32::from_be_bytes([
            after_id3[tag_off + 12],
            after_id3[tag_off + 13],
            after_id3[tag_off + 14],
            after_id3[tag_off + 15],
        ]) as u64;
        if total_frames == 0 || total_bytes == 0 {
            return false;
        }
        let expected_bytes = remaining_file_len.saturating_sub(pos as u64);
        let tol = (expected_bytes / 50).max(4096);
        if total_bytes.abs_diff(expected_bytes) > tol {
            return false;
        }
        let toc = &after_id3[tag_off + 16..tag_off + 116];
        if toc[0] > 12 || toc[99] < 180 || !toc.windows(2).all(|w| w[0] <= w[1]) {
            return false;
        }
        return true;
    }
    // Not an MPEG Layer III stream — leave untouched.
    true
}

/// Walks raw MP3 bytes, optionally preserving clean leading non-HLS ID3v2 tags, strips any
/// embedded HLS `ID3` transport tags and broken/stale `Xing`/`Info`/`VBRI` headers, and
/// prepends a single exact `Xing` TOC frame covering the entire track so Android Media3
/// `XingSeeker` & desktop decoders seek cleanly everywhere.
fn repair_mp3_bytes_inner(raw: &[u8], preserve_id3: bool) -> Vec<u8> {
    let prefix_len = if preserve_id3 { preservable_id3_prefix_len(raw) } else { 0 };
    let id3_prefix = &raw[..prefix_len];
    let body = &raw[prefix_len..];

    let mut clean_frames = Vec::with_capacity(body.len());
    let mut offsets: Vec<usize> = Vec::new();
    let mut first_info: Option<Mp3L3Frame> = None;
    let mut pos = 0usize;

    while pos < body.len() {
        while pos < body.len() && body[pos] == 0x00 {
            pos += 1;
        }
        if pos + 10 <= body.len() && &body[pos..pos + 3] == b"ID3" {
            if let Some(tag_len) = id3v2_tag_len(&body[pos..]) {
                let end = pos.saturating_add(tag_len);
                if end <= body.len() {
                    pos = end;
                    continue;
                }
            }
            // Invalid or truncated mid-stream "ID3" bytes during resync: advance 1 byte
            // rather than truncating the rest of the track.
            pos += 1;
            continue;
        }
        if pos + 128 == body.len() && &body[pos..pos + 3] == b"TAG" {
            break; // trailing ID3v1 tag
        }
        if pos + 4 > body.len() {
            break;
        }
        let hdr = u32::from_be_bytes([body[pos], body[pos + 1], body[pos + 2], body[pos + 3]]);
        let Some(info) = parse_mp3_l3_header(hdr) else {
            pos += 1;
            continue;
        };
        if pos + info.frame_len > body.len() {
            if first_info.is_none() {
                pos += 1;
                continue;
            }
            break;
        }
        // Require >= 3 consecutive matching MPEG Layer III frames before locking `first_info`
        // (or treating a candidate frame as a Xing/Info/VBRI header).
        if first_info.is_none()
            && !has_consecutive_mp3_frames(body, pos, info, 3, body.len() as u64)
        {
            pos += 1;
            continue;
        }
        // Skip any stale/broken Xing/Info/VBRI header frames (checking CRC offset too).
        let has_crc = ((hdr >> 16) & 1) == 0;
        let tag_off = pos + 4 + if has_crc { 2 } else { 0 } + info.side_info_len;
        if tag_off + 4 <= pos + info.frame_len {
            let tag = &body[tag_off..tag_off + 4];
            if tag == b"Xing" || tag == b"Info" {
                pos += info.frame_len;
                continue;
            }
        }
        let vbri_off = pos + 36;
        if vbri_off + 4 <= pos + info.frame_len && &body[vbri_off..vbri_off + 4] == b"VBRI" {
            pos += info.frame_len;
            continue;
        }
        if let Some(f0) = first_info {
            if info.ver_bits != f0.ver_bits || info.sr_idx != f0.sr_idx {
                pos += 1;
                continue;
            }
        } else {
            first_info = Some(info);
        }
        offsets.push(clean_frames.len());
        clean_frames.extend_from_slice(&body[pos..pos + info.frame_len]);
        pos += info.frame_len;
    }

    let Some(f0) = first_info else {
        return raw.to_vec();
    };
    // Abort repair and return original bytes untouched if fewer than 3 valid frames
    // were recovered or recovered frames cover less than half of `body`.
    if offsets.len() < 3
        || clean_frames.len() < body.len() / 2
        || clean_frames.len() > u32::MAX as usize - 1024
    {
        return raw.to_vec();
    }

    let xing_br_idx: u8 = if f0.ver_bits == 3 { 9 } else { 11 }; // 128 kbps MPEG1 / 112 kbps MPEG2
    let xing_hdr: u32 = 0xFFE0_0000
        | ((u32::from(f0.ver_bits) & 3) << 19)
        | (1u32 << 17) // Layer III
        | (1u32 << 16) // no CRC
        | ((u32::from(xing_br_idx) & 0xF) << 12)
        | ((u32::from(f0.sr_idx) & 3) << 10)
        | ((u32::from(f0.chan_mode) & 3) << 6);
    let Some(xing_meta) = parse_mp3_l3_header(xing_hdr) else {
        return raw.to_vec();
    };
    if xing_meta.frame_len < 4 + xing_meta.side_info_len + 116 {
        return raw.to_vec();
    }

    let total_frames = offsets.len() as u32;
    let total_bytes = (xing_meta.frame_len + clean_frames.len()) as u32;
    let mut xing_frame = vec![0u8; xing_meta.frame_len];
    xing_frame[0..4].copy_from_slice(&xing_hdr.to_be_bytes());
    let mut tp = 4 + xing_meta.side_info_len;
    // Always write "Xing" with full FRAMES|BYTES|TOC flags so Media3 uses exact XingSeeker
    // TOC lookups for both CBR and VBR MP3s without falling back or resetting to 0:00.
    xing_frame[tp..tp + 4].copy_from_slice(b"Xing");
    tp += 4;
    xing_frame[tp..tp + 4].copy_from_slice(&0x0000_0007u32.to_be_bytes()); // FRAMES | BYTES | TOC
    tp += 4;
    xing_frame[tp..tp + 4].copy_from_slice(&total_frames.to_be_bytes());
    tp += 4;
    xing_frame[tp..tp + 4].copy_from_slice(&total_bytes.to_be_bytes());
    tp += 4;
    for i in 0..100usize {
        let idx = ((i * offsets.len()) / 100).min(offsets.len() - 1);
        let byte_pos = (xing_meta.frame_len + offsets[idx]) as u64;
        xing_frame[tp + i] = ((byte_pos * 256) / u64::from(total_bytes)).min(255) as u8;
    }

    let mut out = Vec::with_capacity(id3_prefix.len() + total_bytes as usize);
    out.extend_from_slice(id3_prefix);
    out.extend_from_slice(&xing_frame);
    out.extend_from_slice(&clean_frames);
    out
}

fn repair_hls_mp3_bytes(raw: &[u8]) -> Vec<u8> {
    repair_mp3_bytes_inner(raw, false)
}

fn repair_mp3_preserving_id3(raw: &[u8]) -> Vec<u8> {
    repair_mp3_bytes_inner(raw, true)
}

static VERIFIED_AUDIO_FILES: LazyLock<Mutex<std::collections::HashSet<(std::path::PathBuf, u64, u64)>>> =
    LazyLock::new(|| Mutex::new(std::collections::HashSet::new()));

async fn hls_mp3_assemble(playlist_url: &str, segments: &[String]) -> Option<std::sync::Arc<Vec<u8>>> {
    if let Some(hit) = HLS_MP3_CACHE
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .iter()
        .find(|(k, _, at)| k == playlist_url && at.elapsed() < FRESH_FOR)
        .map(|(_, v, _)| v.clone())
    {
        return Some(hit);
    }
    if segments.is_empty() || segments.len() > MAX_HLS_SEGMENTS {
        return None;
    }
    if !segments.iter().all(|u| is_allowed_hls_url(u)) {
        return None;
    }
    // Download in ordered batches of 8 and enforce the 25 MiB cap DURING download so we
    // never buffer an entire long mix in `parts` before checking the size budget.
    let mut raw = Vec::new();
    'batches: for batch in segments.chunks(8) {
        let futs = batch.iter().map(|u| {
            let u = u.clone();
            async move {
                let resp = HLS_HTTP.get(&u).send().await.ok()?;
                if !resp.status().is_success() {
                    return None;
                }
                read_response_bounded(resp, 4 * 1024 * 1024).await
            }
        });
        let results = futures_util::future::join_all(futs).await;
        for part in results {
            let p = part?;
            let stripped = strip_leading_id3(&p);
            if raw.len().saturating_add(stripped.len()) > MAX_HLS_MP3_ASSEMBLE_BYTES {
                break 'batches;
            }
            raw.extend_from_slice(stripped);
        }
    }
    if raw.is_empty() {
        return None;
    }
    let clean = std::sync::Arc::new(repair_hls_mp3_bytes(&raw));
    let mut cache = HLS_MP3_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    cache.retain(|(k, _, at)| k != playlist_url && at.elapsed() < FRESH_FOR);
    let mut total_bytes: usize = cache.iter().map(|(_, v, _)| v.len()).sum();
    while cache.len() >= MAX_HLS_MP3_ITEMS || (total_bytes + clean.len() > MAX_HLS_MP3_BYTES && !cache.is_empty()) {
        if let Some((_, old, _)) = cache.pop_front() {
            total_bytes = total_bytes.saturating_sub(old.len());
        }
    }
    cache.push_back((playlist_url.to_string(), clean.clone(), Instant::now()));
    Some(clean)
}

async fn serve_bytes(
    mut sock: TcpStream,
    data: &[u8],
    ctype: &str,
    range: Option<&str>,
    head_only: bool,
) -> anyhow::Result<()> {
    let len = data.len() as u64;
    if len == 0 {
        if range.is_some() {
            sock.write_all(b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        } else {
            let head = format!("HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: 0\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n");
            sock.write_all(head.as_bytes()).await?;
        }
        return Ok(());
    }
    let Some((start, end)) = byte_range(range, len) else {
        sock.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{len}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await?;
        return Ok(());
    };
    let count = end - start + 1;
    let head = if range.is_some() {
        format!("HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {count}\r\nContent-Range: bytes {start}-{end}/{len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    } else {
        format!("HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    };
    sock.write_all(head.as_bytes()).await?;
    if !head_only {
        let _ = sock.write_all(&data[start as usize..=end as usize]).await;
    }
    Ok(())
}

async fn serve_file(
    mut sock: TcpStream,
    file: &std::path::Path,
    range: Option<&str>,
    head_only: bool,
) -> anyhow::Result<()> {
    use tokio::io::AsyncSeekExt;
    let mut f = tokio::fs::File::open(file).await?;
    let meta = f.metadata().await?;
    let len = meta.len();
    let mtime_secs = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0);
    if len == 0 {
        if range.is_some() {
            sock.write_all(b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        } else {
            sock.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: 0\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n").await?;
        }
        return Ok(());
    }
    let mut probe = [0u8; 512];
    let probe_n = f.read(&mut probe).await.unwrap_or(0);
    let head_slice = &probe[..probe_n];

    // Skip past any leading ID3v2 tag(s) (even large embedded cover art > 100 KB) so we
    // can inspect the real audio frame header and validate/repair MP3 seek tables.
    let mut audio_off = 0u64;
    let mut hls_ts = has_hls_id3_timestamp(head_slice);
    {
        let mut hdr10 = [0u8; 10];
        while audio_off + 10 <= len {
            let chunk: &[u8] = if (audio_off as usize) + 10 <= probe_n {
                &probe[audio_off as usize..audio_off as usize + 10]
            } else {
                f.seek(std::io::SeekFrom::Start(audio_off)).await?;
                let n = f.read(&mut hdr10).await.unwrap_or(0);
                if n < 10 {
                    break;
                }
                &hdr10
            };
            let Some(tag_len) = id3v2_tag_len(chunk) else {
                break;
            };
            if audio_off.saturating_add(tag_len as u64) > len {
                break;
            }
            if audio_off == 0 && !hls_ts && tag_len <= 512 && (tag_len <= probe_n) {
                hls_ts = has_hls_id3_timestamp(&probe[..tag_len]);
            }
            audio_off += tag_len as u64;
        }
    }

    // 10 KiB covers `scan_end` (4 KiB) + 3 consecutive max-bitrate MPEG L3 frames (3 * 1441 B).
    let mut after_id3 = vec![0u8; 10 * 1024];
    let after_n = if audio_off < len {
        f.seek(std::io::SeekFrom::Start(audio_off)).await?;
        f.read(&mut after_id3).await.unwrap_or(0)
    } else {
        0
    };
    let after_slice = &after_id3[..after_n];
    let ctype = detect_audio_mime_with_audio_head(head_slice, after_slice);

    // Auto-heal downloaded, cached, AND imported local MP3 files that lack a valid Xing
    // TOC (or have zeroed/corrupt Xing/VBRI headers or HLS ID3 timestamps, which cause
    // Android Media3 ExoPlayer seeks to snap back to 0:00). Runs only on initial byte-0
    // open so byte offsets never shift mid-playback, and caches verified files in memory.
    let is_start_req = !head_only && (range.is_none() || range.is_some_and(|r| r.trim() == "bytes=0-"));
    let cache_key = (file.to_path_buf(), len, mtime_secs);
    let already_ok = VERIFIED_AUDIO_FILES
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .contains(&cache_key);
    if is_start_req && !already_ok && len <= 40 * 1024 * 1024 {
        let needs_repair = hls_ts
            || (ctype == "audio/mpeg"
                && !has_healthy_mp3_xing(after_slice, len.saturating_sub(audio_off)));
        if needs_repair {
            if let Ok(raw) = tokio::fs::read(file).await {
                let repaired = if hls_ts {
                    repair_hls_mp3_bytes(&raw)
                } else {
                    repair_mp3_preserving_id3(&raw)
                };
                if !repaired.is_empty() && repaired != raw {
                    let seq = REPAIR_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let tmp = sibling_temp_path(file, "repair", seq);
                    // Close our open read handle BEFORE renaming: on Windows NTFS,
                    // MoveFileExW(MOVEFILE_REPLACE_EXISTING) fails with ERROR_ACCESS_DENIED
                    // if any handle to `file` remains open.
                    drop(f);
                    let renamed = if tokio::fs::write(&tmp, &repaired).await.is_ok() {
                        if tokio::fs::rename(&tmp, file).await.is_ok() {
                            true
                        } else {
                            let _ = tokio::fs::remove_file(&tmp).await;
                            false
                        }
                    } else {
                        let _ = tokio::fs::remove_file(&tmp).await;
                        false
                    };
                    if renamed {
                        if let Ok(new_meta) = tokio::fs::metadata(file).await {
                            let new_mtime = new_meta
                                .modified()
                                .ok()
                                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                                .map(|d| d.as_secs())
                                .unwrap_or(0);
                            let mut set = VERIFIED_AUDIO_FILES.lock().unwrap_or_else(|p| p.into_inner());
                            if set.len() > 2048 {
                                set.clear();
                            }
                            set.insert((file.to_path_buf(), new_meta.len(), new_mtime));
                        }
                        return serve_bytes(sock, &repaired, "audio/mpeg", range, head_only).await;
                    }
                    // Rename failed (e.g. another reader holds `file` open on Windows):
                    // serve the original unmodified bytes so byte-0 and subsequent Range
                    // seeks read identical offsets on disk.
                    return serve_bytes(sock, &raw, ctype, range, head_only).await;
                }
            }
        }
        let mut set = VERIFIED_AUDIO_FILES.lock().unwrap_or_else(|p| p.into_inner());
        if set.len() > 2048 {
            set.clear();
        }
        set.insert(cache_key);
    }
    let Some((start, end)) = byte_range(range, len) else {
        sock.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{len}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await?;
        return Ok(());
    };
    let count = end - start + 1;
    let head = if range.is_some() {
        format!("HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {count}\r\nContent-Range: bytes {start}-{end}/{len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    } else {
        format!("HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    };
    sock.write_all(head.as_bytes()).await?;
    if head_only {
        return Ok(());
    }
    f.seek(std::io::SeekFrom::Start(start)).await?;
    let mut left = count;
    let mut buf = vec![0u8; 64 * 1024];
    while left > 0 {
        let want = left.min(buf.len() as u64) as usize;
        let n = f.read(&mut buf[..want]).await?;
        if n == 0 || sock.write_all(&buf[..n]).await.is_err() {
            break;
        }
        left -= n as u64;
    }
    Ok(())
}

// ───────────────────────── snippet: the part people come back to
#[derive(Debug, Clone)]
pub struct Snippet {
    /// 0..1 heat per bin (100 bins over the track), for drawing.
    pub bins: Vec<f32>,
    pub start_sec: f64,
    pub end_sec: f64,
    pub label: String,
}

const BINS: usize = 100;

/// YouTube's "most replayed" curve, or the density of SoundCloud's timed comments;
/// the snippet is the hottest 30 s window (the first 8 % — where everyone starts —
/// never decides it).
pub async fn snippet(source: String, id: String, duration_sec: f64) -> Option<Snippet> {
    if duration_sec < 45.0 {
        return None;
    }
    let (bins, label) = RT
        .spawn(async move {
            match source.as_str() {
                "youtube" => {
                    let pts = polyhrome_provider_youtube::most_replayed(&id).await.ok()?;
                    if pts.is_empty() {
                        return None;
                    }
                    let mut b = vec![0f32; BINS];
                    for (i, v) in b.iter_mut().enumerate() {
                        let mid = (i as f64 + 0.5) / BINS as f64 * duration_sec;
                        *v = pts
                            .iter()
                            .find(|p| mid >= p.start_sec && mid < p.start_sec + p.dur_sec)
                            .map(|p| p.intensity as f32)
                            .unwrap_or(0.0);
                    }
                    Some((b, "чаще всего переслушивают на YouTube"))
                }
                "soundcloud" => {
                    let times = polyhrome_provider_soundcloud::comment_times(&id).await.ok()?;
                    let mut hist = vec![0f32; BINS];
                    let mut n = 0;
                    for t in times.iter().filter(|t| **t >= 0.0 && **t < duration_sec) {
                        hist[((t / duration_sec * BINS as f64) as usize).min(BINS - 1)] += 1.0;
                        n += 1;
                    }
                    if n < 12 {
                        return None;
                    }
                    let k: Vec<f32> = (-5i32..=5).map(|d| (-(d * d) as f32 / 8.0).exp()).collect();
                    let s: Vec<f32> = (0..BINS)
                        .map(|i| {
                            k.iter()
                                .enumerate()
                                .filter_map(|(j, w)| {
                                    let x = i as i32 + j as i32 - 5;
                                    (0..BINS as i32).contains(&x).then(|| hist[x as usize] * w)
                                })
                                .sum()
                        })
                        .collect();
                    Some((s, "больше всего комментариев на SoundCloud"))
                }
                _ => None,
            }
        })
        .await
        .ok()??;
    let max = bins.iter().copied().fold(0.0, f32::max).max(1e-6);
    let bins: Vec<f32> = bins.iter().map(|v| v / max).collect();
    let win = ((30.0 / duration_sec * BINS as f64).round() as usize).clamp(3, BINS);
    let skip = 8;
    let (mut best, mut at) = (f32::MIN, skip);
    for s in skip..=BINS.saturating_sub(win) {
        let sum: f32 = bins[s..s + win].iter().sum();
        if sum > best {
            best = sum;
            at = s;
        }
    }
    let start = at as f64 / BINS as f64 * duration_sec;
    Some(Snippet { bins, start_sec: start, end_sec: (start + 30.0).min(duration_sec), label: label.to_string() })
}

/// Bandcamp's provider futures aren't `Send` (the shared `Provider` trait is
/// `?Send`): run them on their own single-threaded runtime on a blocking thread.
pub(crate) async fn on_local<T, F, Fut>(f: F) -> Option<T>
where
    T: Send + 'static,
    F: FnOnce() -> Fut + Send + 'static,
    Fut: std::future::Future<Output = T>,
{
    tokio::task::spawn_blocking(move || {
        tokio::runtime::Builder::new_current_thread().enable_all().build().ok().map(|rt| rt.block_on(f()))
    })
    .await
    .ok()
    .flatten()
}

fn is_allowed_art_host(host: &str) -> bool {
    const ART_HOSTS: [&str; 15] = [
        "ytimg.com",
        "googleusercontent.com",
        "sndcdn.com",
        "bcbits.com",
        "ggpht.com",
        "mzstatic.com",
        "dzcdn.net",
        "scdn.co",
        "spotifycdn.com",
        "archive.org",
        "audius.co",
        "hearthis.at",
        "hearthis.app",
        "hdslb.com",
        "bilivideo.com",
    ];
    // Explicit allowlist matching `provider-external`'s curated Piped instances
    // (never allow arbitrary `pipedproxy.*` attacker-controlled domains).
    const PIPED_PROXY_HOSTS: [&str; 5] = [
        "pipedproxy.kavin.rocks",
        "pipedproxy.adminforge.de",
        "proxy.piped.private.coffee",
        "pipedproxy.private.coffee",
        "pipedproxy.drgns.space",
    ];
    ART_HOSTS.iter().any(|d| host_is(host, d))
        || PIPED_PROXY_HOSTS.iter().any(|h| host == *h)
}

pub(crate) fn is_valid_spotify_id(id: &str) -> bool {
    id.len() == 22 && id.chars().all(|c| c.is_ascii_alphanumeric())
}

pub(crate) fn is_valid_track_id(source: &str, id: &str) -> bool {
    match source {
        "youtube" => (6..=20).contains(&id.len()) && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'),
        "soundcloud" => {
            https_host(id).is_some_and(|h| h == "soundcloud.com" || h == "m.soundcloud.com")
                || (!id.is_empty() && id.len() <= 20 && id.chars().all(|c| c.is_ascii_digit()))
        }
        "bandcamp" => https_host(id).is_some_and(|h| host_is(&h, "bandcamp.com")),
        "spotify" => is_valid_spotify_id(id),
        "external" => polyhrome_provider_external::id_ok(id),
        _ => false,
    }
}

/// A playable track from a shared link (source + id + what the link showed).
/// The link comes from anyone, and SoundCloud/Bandcamp ids are URLs the core fetches,
/// so only real ids of the supported services pass (no requests to arbitrary hosts or the
/// local network); the cover only from the services' image CDNs.
pub fn track_from_link(source: String, id: String, title: String, artist: String, artwork: Option<String>) -> anyhow::Result<Track> {
    anyhow::ensure!(is_valid_track_id(&source, &id), "bad track link");
    let artwork = artwork.filter(|a| https_host(a).is_some_and(|h| is_allowed_art_host(&h)));
    let clip = |s: String| s.chars().filter(|c| !c.is_control()).take(200).collect::<String>();
    Ok(to_track(polyhrome_shared::SearchCandidate {
        provider_id: source,
        external_id: id,
        title: clip(title),
        artist: Some(clip(artist)).filter(|a| !a.is_empty()),
        thumbnail_url: artwork,
        duration_sec: None,
        channel_or_uploader: None,
        is_live: false,
        bitrate_kbps: None,
        codec: None,
        description: None,
    }))
}

/// Host of an `https://` URL (no userinfo, no port), lowercase; None otherwise.
pub(crate) fn https_host(url: &str) -> Option<String> {
    let rest = url.strip_prefix("https://")?;
    let host = rest.split(['/', '?', '#']).next()?;
    if host.is_empty() || host.contains(['@', ':', '\\']) {
        return None;
    }
    Some(host.to_ascii_lowercase())
}

pub(crate) fn host_is(host: &str, domain: &str) -> bool {
    host == domain || host.ends_with(&format!(".{domain}"))
}

/// Search results carry small covers (SoundCloud 100 px, YouTube Music ~120 px):
/// ask each CDN for the large size instead.
pub(crate) fn hires_art(url: &str) -> String {
    let host = https_host(url).unwrap_or_default();
    if host_is(&host, "sndcdn.com") {
        for small in ["-large.", "-t300x300.", "-t200x200.", "-badge.", "-small.", "-t67x67."] {
            if url.contains(small) {
                return url.replacen(small, "-t500x500.", 1);
            }
        }
    }
    if host_is(&host, "googleusercontent.com") || host_is(&host, "ggpht.com") {
        // ".../abc=w120-h120-l90-rj" → "=w800-h800-l90-rj"
        if let Some(i) = url.rfind('=') {
            let opts = &url[i + 1..];
            if opts.starts_with('w') || opts.starts_with('s') {
                return format!("{}=w800-h800-l90-rj", &url[..i]);
            }
        }
    }
    if host_is(&host, "ytimg.com") {
        for small in ["/default.jpg", "/mqdefault.jpg", "/sddefault.jpg"] {
            if url.contains(small) {
                return url.replacen(small, "/hqdefault.jpg", 1);
            }
        }
    }
    if host_is(&host, "bcbits.com") {
        // ".../a123_7.jpg" (size code) → "_16" (700 px)
        if let Some((head, tail)) = url.rsplit_once('_') {
            if let Some((num, ext)) = tail.split_once('.') {
                if !num.is_empty() && num.chars().all(|c| c.is_ascii_digit()) {
                    return format!("{head}_16.{ext}");
                }
            }
        }
    }
    if let Some(rest) = url.strip_prefix("https://i.scdn.co/image/") {
        return format!("https://image-cdn-ak.spotifycdn.com/image/{rest}");
    }
    url.to_string()
}

#[cfg(test)]
mod art_tests {
    use super::{
        byte_range, detect_audio_mime, detect_audio_mime_with_audio_head, has_healthy_mp3_xing,
        has_hls_id3_timestamp, hires_art, repair_hls_mp3_bytes, repair_mp3_preserving_id3,
    };

    #[test]
    fn detects_audio_mime_and_repairs_hls_mp3() {
        assert_eq!(detect_audio_mime(&[0xFF, 0xF1, 0x50, 0x80]), "audio/aac");
        assert_eq!(detect_audio_mime(&[0xFF, 0xF9, 0x50, 0x80]), "audio/aac");
        assert_eq!(detect_audio_mime(&[0xFF, 0xFB, 0x90, 0x64]), "audio/mpeg");
        assert_eq!(detect_audio_mime(b"\x00\x00\x00\x18ftypM4A "), "audio/mp4");
        assert_eq!(detect_audio_mime(&[0x1A, 0x45, 0xDF, 0xA3]), "audio/webm");
        assert_eq!(detect_audio_mime(b"fLaC\x00\x00"), "audio/flac");
        assert_eq!(detect_audio_mime(b"OggS\x00\x02"), "audio/ogg");

        // Build a synthetic legacy HLS MP3 file: ID3 transportStreamTimestamp + 3 valid 128kbps 44.1kHz frames.
        let priv_body = b"PRIV\x00\x00\x00\x35\x00\x00com.apple.streaming.transportStreamTimestamp\x00\x00\x00\x00\x00\x00\x00\x00\x00";
        let mut id3 = vec![b'I', b'D', b'3', 4, 0, 0, 0, 0, 0, priv_body.len() as u8];
        id3.extend_from_slice(priv_body);
        assert!(has_hls_id3_timestamp(&id3));

        // MPEG1 Layer III 128kbps 44100Hz stereo (frame_len = 417 bytes): 0xFF FB 90 00
        let mut frame = vec![0u8; 417];
        frame[0..4].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]);
        let mut legacy = Vec::new();
        for _ in 0..3 {
            legacy.extend_from_slice(&id3);
            legacy.extend_from_slice(&frame);
        }

        let repaired = repair_hls_mp3_bytes(&legacy);
        assert!(!has_hls_id3_timestamp(&repaired));
        // Prepended Xing frame (417) + 3 audio frames (1251) = 1668 bytes.
        assert_eq!(repaired.len(), 417 * 4);
        assert_eq!(&repaired[4 + 32..4 + 36], b"Xing");
        assert_eq!(u32::from_be_bytes(repaired[4 + 40..4 + 44].try_into().unwrap()), 3);

        // Simulate a local/downloaded MP3 with a 32 KB ID3v2 APIC cover and a corrupt
        // all-zero Xing TOC (causes Android Media3 XingSeeker to snap seeks back to 0:00).
        let cover_payload_len = 32 * 1024usize;
        let mut cover_id3 = vec![
            b'I', b'D', b'3', 3, 0, 0,
            ((cover_payload_len >> 21) & 0x7F) as u8,
            ((cover_payload_len >> 14) & 0x7F) as u8,
            ((cover_payload_len >> 7) & 0x7F) as u8,
            (cover_payload_len & 0x7F) as u8,
        ];
        cover_id3.resize(10 + cover_payload_len, 0xAB);

        let mut bad_xing = vec![0u8; 417];
        bad_xing[0..4].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]);
        bad_xing[36..40].copy_from_slice(b"Xing");
        bad_xing[40..44].copy_from_slice(&0x0000_0007u32.to_be_bytes());
        bad_xing[44..48].copy_from_slice(&20u32.to_be_bytes());
        bad_xing[48..52].copy_from_slice(&((417 * 21) as u32).to_be_bytes());
        // TOC left all zeros [0..0]!

        let mut broken_local = Vec::new();
        broken_local.extend_from_slice(&cover_id3);
        broken_local.extend_from_slice(&bad_xing);
        for _ in 0..20 {
            broken_local.extend_from_slice(&frame);
        }
        assert!(!has_healthy_mp3_xing(
            &broken_local[cover_id3.len()..],
            (broken_local.len() - cover_id3.len()) as u64
        ));

        let fixed_local = repair_mp3_preserving_id3(&broken_local);
        // Preserves the entire 32 KB ID3v2 cover intact!
        assert_eq!(&fixed_local[..cover_id3.len()], &cover_id3[..]);
        assert!(has_healthy_mp3_xing(
            &fixed_local[cover_id3.len()..],
            (fixed_local.len() - cover_id3.len()) as u64
        ));
        let toc_end = fixed_local[cover_id3.len() + 36 + 16 + 99];
        assert!(toc_end >= 230, "expected valid monotonic TOC tail, got {toc_end}");

        // ID3v2 followed by ADTS AAC must still detect as audio/aac.
        assert_eq!(
            detect_audio_mime_with_audio_head(&cover_id3[..512], &[0xFF, 0xF1, 0x50, 0x80]),
            "audio/aac"
        );
    }

    #[test]
    fn upgrades_cdn_sizes() {
        assert_eq!(hires_art("https://i1.sndcdn.com/artworks-abc-large.jpg"), "https://i1.sndcdn.com/artworks-abc-t500x500.jpg");
        assert_eq!(byte_range(None, 100), Some((0, 99)));
        assert_eq!(byte_range(Some("bytes=0-"), 100), Some((0, 99)));
        assert_eq!(byte_range(Some("bytes=40-"), 100), Some((40, 99)));
        assert_eq!(byte_range(Some("bytes=40-59"), 100), Some((40, 59)));
        assert_eq!(byte_range(Some("bytes=90-500"), 100), Some((90, 99)));
        assert_eq!(byte_range(Some("bytes=-10"), 100), Some((90, 99)));
        assert_eq!(byte_range(Some("bytes=-0"), 100), None);
        assert_eq!(byte_range(Some("bytes=100-"), 100), None);
        assert_eq!(byte_range(Some("bytes=50-10"), 100), None);
        assert_eq!(byte_range(None, 0), None);
        assert_eq!(byte_range(Some("bytes=0-"), 0), None);
        assert_eq!(byte_range(Some("bytes=-10"), 0), None);
        assert_eq!(byte_range(Some("bytes=0-0"), 1), Some((0, 0)));
        assert_eq!(hires_art("https://lh3.googleusercontent.com/xyz=w120-h120-l90-rj"), "https://lh3.googleusercontent.com/xyz=w800-h800-l90-rj");
        assert_eq!(hires_art("https://i.ytimg.com/vi/abc/mqdefault.jpg"), "https://i.ytimg.com/vi/abc/hqdefault.jpg");
        assert_eq!(hires_art("https://f4.bcbits.com/img/a123_7.jpg"), "https://f4.bcbits.com/img/a123_16.jpg");
        assert_eq!(hires_art("https://example.com/a-large.jpg"), "https://example.com/a-large.jpg");
    }

    #[test]
    fn detects_sbr_he_aac_mp4_cache_headers_for_desktop_self_healing() {
        fn mk_box(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
            let mut out = Vec::with_capacity(8 + payload.len());
            out.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
            out.extend_from_slice(kind);
            out.extend_from_slice(payload);
            out
        }
        fn mk_mp4(mp4a_sr: u16, asc: [u8; 2]) -> Vec<u8> {
            // Minimal esds: version/flags(4) + tag3(ES) + tag4(DecCfg, 13 bytes) + tag5(ASC, 2 bytes)
            let mut asc_d = vec![5u8, 2, asc[0], asc[1]];
            let mut dc_d = vec![4u8, (13 + asc_d.len()) as u8];
            dc_d.extend_from_slice(&[0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
            dc_d.append(&mut asc_d);
            let mut es_d = vec![3u8, (3 + dc_d.len()) as u8, 0, 1, 0];
            es_d.append(&mut dc_d);
            let mut esds_body = vec![0u8; 4];
            esds_body.append(&mut es_d);
            let esds = mk_box(b"esds", &esds_body);

            let mut mp4a_body = vec![0u8; 28];
            mp4a_body[24..26].copy_from_slice(&mp4a_sr.to_be_bytes());
            mp4a_body.extend_from_slice(&esds);
            let mp4a = mk_box(b"mp4a", &mp4a_body);

            let mut stsd_body = vec![0u8; 8];
            stsd_body[7] = 1;
            stsd_body.extend_from_slice(&mp4a);
            let stsd = mk_box(b"stsd", &stsd_body);
            let moov = mk_box(b"moov", &mk_box(b"trak", &mk_box(b"mdia", &mk_box(b"minf", &mk_box(b"stbl", &stsd)))));
            let mut file = mk_box(b"ftyp", b"M4A \x00\x00\x00\x00M4A ");
            file.extend_from_slice(&moov);
            file
        }

        // Standard 44.1 kHz AAC-LC (object_type=2, freq_idx=4 -> 0x12, 0x10): healthy!
        assert!(!super::is_sbr_he_aac_mp4_bytes(&mk_mp4(44_100, [0x12, 0x10])));
        // Standard 48 kHz AAC-LC (object_type=2, freq_idx=3 -> 0x11, 0x90): healthy!
        assert!(!super::is_sbr_he_aac_mp4_bytes(&mk_mp4(48_000, [0x11, 0x90])));
        // Implicit-SBR YouTube itag 139 (22.05 kHz core, ot=2, freq_idx=7 -> 0x13, 0x90): evicted!
        assert!(super::is_sbr_he_aac_mp4_bytes(&mk_mp4(22_050, [0x13, 0x90])));
        // Explicit HE-AAC (ot=5, freq_idx=4 -> 0x2A, 0x10) even with 44100 mp4a header: evicted!
        assert!(super::is_sbr_he_aac_mp4_bytes(&mk_mp4(44_100, [0x2A, 0x10])));
        // Non-MP4 (MP3/FLAC): never touched.
        assert!(!super::is_sbr_he_aac_mp4_bytes(b"fLaC\x00\x00\x00\x22hello world audio"));
        assert!(!super::is_sbr_he_aac_mp4_bytes(b"ID3\x03\x00\x00\x00\x00\x00\x00\xff\xfb\x90\x00\x00\x00"));
    }
}

#[cfg(test)]
mod spotify_tests {
    #[test]
    fn accepts_spotify_track_links_only_with_real_ids() {
        let track = super::track_from_link(
            "spotify".into(),
            "abcdefghijklmnopqrstuv".into(),
            "Song".into(),
            "Artist".into(),
            Some("https://i.scdn.co/image/ab67616d0000b273demo".into()),
        )
        .unwrap();
        assert_eq!(track.source, "spotify");
        assert_eq!(track.id, "abcdefghijklmnopqrstuv");
        assert_eq!(
            track.artwork.as_deref(),
            Some("https://image-cdn-ak.spotifycdn.com/image/ab67616d0000b273demo")
        );
        let stripped = super::track_from_link(
            "spotify".into(),
            "abcdefghijklmnopqrstuv".into(),
            "Song".into(),
            "Artist".into(),
            Some("https://evil.example/x.jpg".into()),
        )
        .unwrap();
        assert!(stripped.artwork.is_none());
        assert!(super::track_from_link(
            "spotify".into(),
            "bad".into(),
            "Song".into(),
            "Artist".into(),
            None,
        )
        .is_err());

        // Verify all Spotify image CDN mirrors are allowed and preserve crisp artwork.
        for (input, expected) in [
            (
                "https://image-cdn-ak.spotifycdn.com/image/ab67616d0000b273ak",
                "https://image-cdn-ak.spotifycdn.com/image/ab67616d0000b273ak",
            ),
            (
                "https://image-cdn-fa.spotifycdn.com/image/ab67616d0000b273fa",
                "https://image-cdn-fa.spotifycdn.com/image/ab67616d0000b273fa",
            ),
            (
                "https://i.scdn.co/image/ab67616d0000b273scdn",
                "https://image-cdn-ak.spotifycdn.com/image/ab67616d0000b273scdn",
            ),
            (
                "https://mosaic.scdn.co/640/ab67616d0000b273mosaic",
                "https://mosaic.scdn.co/640/ab67616d0000b273mosaic",
            ),
        ] {
            let t = super::track_from_link(
                "spotify".into(),
                "abcdefghijklmnopqrstuv".into(),
                "Song".into(),
                "Artist".into(),
                Some(input.into()),
            )
            .unwrap();
            assert_eq!(t.artwork.as_deref(), Some(expected));
        }
    }

    #[test]
    fn search_outcome_propagates_real_provider_errors_when_all_fail() {
        // Single provider error (e.g. Spotify 429) must NOT be replaced with "ничего не нашлось".
        let err = super::finalize_search_outcome(
            Vec::new(),
            0,
            Some("network error: Spotify: слишком много запросов (429)".into()),
        )
        .unwrap_err();
        assert!(err.to_string().contains("429"));
        assert!(!err.to_string().contains("ничего не нашлось"));

        // When at least one provider returned Ok(vec![]) cleanly, keep "ничего не нашлось".
        let empty = super::finalize_search_outcome(
            Vec::new(),
            1,
            Some("network error: Spotify: временно пропущен".into()),
        )
        .unwrap_err();
        assert_eq!(empty.to_string(), "ничего не нашлось");

        // When tracks exist, errors from other providers are ignored and tracks returned.
        let sample = super::track_from_link(
            "spotify".into(),
            "abcdefghijklmnopqrstuv".into(),
            "Song".into(),
            "Artist".into(),
            None,
        )
        .unwrap();
        let ok = super::finalize_search_outcome(
            vec![sample],
            1,
            Some("network error: YouTube timed out".into()),
        )
        .unwrap();
        assert_eq!(ok.len(), 1);
    }
}

#[cfg(test)]
mod external_tests {
    use std::sync::{Arc, Mutex};
    use std::time::Instant;

    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    use super::{serve_direct_or_hls, track_from_link, Resolved, RESOLVED};

    #[test]
    fn track_from_link_accepts_valid_external_ids_and_art_hosts() {
        let valid_cases = [
            (
                "archive-flac:gd1977-05-08.sbd/gd77-05-08d1t03.flac",
                Some("https://archive.org/services/img/gd1977-05-08.sbd"),
                Some("https://archive.org/services/img/gd1977-05-08.sbd"),
            ),
            (
                "archive-flac:item_1/Disc%201/01%20Song.flac",
                Some("https://ia800100.us.archive.org/1/items/item_1/cover.jpg"),
                Some("https://ia800100.us.archive.org/1/items/item_1/cover.jpg"),
            ),
            (
                "audius-flac:D7KyD",
                Some("https://creatornode2.audius.co/content/QmCover123"),
                Some("https://creatornode2.audius.co/content/QmCover123"),
            ),
            (
                "audius:eJ4kR_9-x",
                Some("https://creatornode.audius.co/img.jpg"),
                Some("https://creatornode.audius.co/img.jpg"),
            ),
            (
                "hearthis-flac:dj-artist/deep-mix-2025",
                Some("https://img.hearthis.at/1/2/3.jpg"),
                Some("https://img.hearthis.at/1/2/3.jpg"),
            ),
            (
                "hearthis:user.one/track_2",
                Some("https://cdn.hearthis.app/art/1.jpg"),
                Some("https://cdn.hearthis.app/art/1.jpg"),
            ),
            (
                "bilibili:BV1xx411c7mD",
                Some("https://i0.hdslb.com/bfs/archive/cover.jpg"),
                Some("https://i0.hdslb.com/bfs/archive/cover.jpg"),
            ),
            (
                "bilibili:BV1ab411c7mZ",
                Some("https://upos-sz-mirrorcos.bilivideo.com/cover.jpg"),
                Some("https://upos-sz-mirrorcos.bilivideo.com/cover.jpg"),
            ),
            (
                "piped:dQw4w9WgXcQ",
                Some("https://pipedproxy.kavin.rocks/vi/dQw4w9WgXcQ/hqdefault.jpg"),
                Some("https://pipedproxy.kavin.rocks/vi/dQw4w9WgXcQ/hqdefault.jpg"),
            ),
        ];

        for (id, art_in, art_expected) in valid_cases {
            let t = track_from_link(
                "external".into(),
                id.into(),
                "Loser".into(),
                "Tame Impala".into(),
                art_in.map(str::to_string),
            )
            .unwrap_or_else(|e| panic!("expected valid external id {id:?}: {e}"));
            assert_eq!(t.source, "external");
            assert_eq!(t.id, id);
            assert_eq!(t.artwork.as_deref(), art_expected);
        }

        // Untrusted / SSRF artwork URLs must be stripped cleanly while keeping the valid track.
        for bad_art in [
            "http://archive.org/services/img/item",
            "https://127.0.0.1/secret.jpg",
            "https://evil.example/art.jpg",
            "https://pipedproxy.localhost/a.jpg",
            "https://pipedproxy.evil.local/a.jpg",
            "https://pipedproxy.metadata.internal/a.jpg",
            "https://pipedproxy.attacker.com/a.jpg",
            "https://pipedproxy.127.0.0.1.nip.io/a.jpg",
            "https://archive.org@127.0.0.1/a.jpg",
        ] {
            let t = track_from_link(
                "external".into(),
                "audius:D7KyD".into(),
                "Song".into(),
                "Artist".into(),
                Some(bad_art.into()),
            )
            .unwrap();
            assert!(t.artwork.is_none(), "expected artwork {bad_art:?} to be stripped");
        }
    }

    #[test]
    fn track_from_link_rejects_ssrf_and_invalid_external_ids() {
        let bad_ids = [
            "",
            "https://archive.org/download/item/file.flac",
            "http://127.0.0.1:8080/secret.flac",
            "http://169.254.169.254/latest/meta-data",
            "file:///etc/passwd",
            "archive-flac:../etc/passwd",
            "archive-flac:item/../../etc/passwd",
            "archive-flac:item/%2e%2e/secret.flac",
            "archive-flac:item/file.flac?x=1",
            "archive-flac:item/file.flac#frag",
            "audius:../admin",
            "audius-flac:D7KyD?evil=1",
            "bilibili:AV1234567890",
            "bilibili:BV1xx411c7mD?p=2",
            "piped:short",
            "unknown:12345",
        ];
        for bad in bad_ids {
            assert!(
                track_from_link("external".into(), bad.into(), "Song".into(), "Artist".into(), None).is_err(),
                "expected external id {bad:?} to be rejected"
            );
        }
    }

    #[test]
    fn serve_direct_or_hls_forwards_referer_and_user_agent_for_external() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let upstream = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = upstream.local_addr().unwrap().port();
            let captured = Arc::new(Mutex::new(String::new()));
            let captured_srv = captured.clone();

            tokio::spawn(async move {
                if let Ok((mut s, _)) = upstream.accept().await {
                    let mut buf = [0u8; 2048];
                    let n = s.read(&mut buf).await.unwrap_or(0);
                    *captured_srv.lock().unwrap() = String::from_utf8_lossy(&buf[..n]).to_string();
                    let body = b"BILI_DASH_AUDIO_OK";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: audio/mp4\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = s.write_all(resp.as_bytes()).await;
                    let _ = s.write_all(body).await;
                }
            });

            let id = "bilibili:BV1refererTest";
            let key = format!("external:{id}");
            RESOLVED.lock().unwrap().insert(
                key.clone(),
                Resolved {
                    url: format!("http://127.0.0.1:{up_port}/dash.m4s"),
                    user_agent: Some("PolyBiliUA/1.0".into()),
                    referer: Some("https://www.bilibili.com/".into()),
                    hls: false,
                    at: Instant::now(),
                },
            );

            let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy.accept().await.unwrap();
                serve_direct_or_hls(sock, "external", id, "external", id, None, None, false)
                    .await
                    .unwrap();
            });

            let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
            let mut resp = Vec::new();
            client.read_to_end(&mut resp).await.unwrap();
            srv.await.unwrap();
            RESOLVED.lock().unwrap().remove(&key);

            let text = String::from_utf8_lossy(&resp);
            assert!(text.starts_with("HTTP/1.1 200 OK"), "unexpected response: {text}");
            assert!(text.ends_with("BILI_DASH_AUDIO_OK"), "missing body: {text}");
            let req_lower = captured.lock().unwrap().to_ascii_lowercase();
            assert!(
                req_lower.contains("referer: https://www.bilibili.com/"),
                "missing Referer header in upstream request: {req_lower}"
            );
            assert!(
                req_lower.contains("user-agent: polybiliua/1.0"),
                "missing User-Agent header in upstream request: {req_lower}"
            );
        });
    }
}

#[cfg(test)]
mod dpi_fallback_tests {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    use super::{
        classify_error_code, clear_proxy_err, hex, http_status_for_error_code, is_loopback_url,
        local_http, parse_path_and_meta_query, record_proxy_err, remember_meta,
        select_substitute_from_candidates, serve, serve_bytes, serve_chunked_inner, subst_get,
        write_proxy_error, Resolved, Track, META, PROXY_TOKEN,
    };

    #[test]
    fn bounded_ranges_only_cache_complete_tracks_for_lyrics() {
        assert!(!super::cache_candidate(Some("bytes=2-")));
        assert!(super::cache_candidate(Some("bytes=0-")));
        tokio::runtime::Runtime::new().unwrap().block_on(async {
            let id = "lyrics_range_test";
            super::chunk0_put(format!("youtube:{id}"), 6, "audio/mp4".into(), b"abcdef".to_vec());
            for (range, complete) in [("bytes=0-1", false), ("bytes=0-5", true)] {
                assert!(super::cache_candidate(Some(range)));
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let _client = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
                let (sock, _) = listener.accept().await.unwrap();
                let dst = std::env::temp_dir().join(format!("{id}-{}", listener.local_addr().unwrap().port()));
                let tmp = dst.with_extension("part");
                let tee = super::Tee {
                    file: Some(std::fs::File::create_new(&tmp).unwrap()),
                    tmp,
                    dst: dst.clone(),
                };
                let timeout = Duration::from_secs(1);
                serve_chunked_inner(
                    sock, "youtube", id, "youtube", id, Some(range), Some(tee), false,
                    timeout, timeout, timeout, timeout,
                    |_| async { Err("cached".to_string()) },
                    |_, _, _, _| async { panic!("unexpected fallback") },
                ).await.unwrap();
                assert_eq!(dst.exists(), complete);
                if complete {
                    assert_eq!(std::fs::read(&dst).unwrap(), b"abcdef");
                    std::fs::remove_file(dst).unwrap();
                }
            }
        });
    }

    #[test]
    fn remembers_meta_and_decodes_query_without_clobbering_duration() {
        let (clean, parsed) = parse_path_and_meta_query(
            "/m/tok/youtube/616263?t=%D0%9F%D0%B5%D1%81%D0%BD%D1%8F+1&a=Artist%20Name&d=215.5",
        );
        assert_eq!(clean, "/m/tok/youtube/616263");
        let (t, a, d) = parsed.expect("meta query parsed");
        assert_eq!(t, "Песня 1");
        assert_eq!(a, "Artist Name");
        assert!((d - 215.5).abs() < 0.01);

        let key = "youtube:meta_unit_test_1";
        remember_meta("youtube", "meta_unit_test_1", "Song One", "Main Artist", 215.5);
        // Re-registering without artist/duration (e.g. track_from_link) must keep existing info.
        remember_meta("youtube", "meta_unit_test_1", "Song One", "", 0.0);
        let got = META.lock().unwrap().get(key).cloned().expect("stored");
        assert_eq!(got.0, "Song One");
        assert_eq!(got.1, "Main Artist");
        assert!((got.2 - 215.5).abs() < 0.01);
    }

    #[test]
    fn forced_cross_provider_substitute_skips_same_provider_and_caches() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let make = |src: &str, id: &str| Track {
            source: src.into(),
            id: id.into(),
            title: "Bad Guy".into(),
            artist: "Billie Eilish".into(),
            artwork: None,
            duration_sec: 194.0,
            url: String::new(),
        };

        // Even when another YouTube video resolves OK, cross_provider_only MUST skip it
        // and pick SoundCloud (or Bandcamp if SoundCloud fails).
        let candidates = vec![
            make("youtube", "other_yt_ok"),
            make("soundcloud", "sc_dead_1"),
            make("bandcamp", "https://artist.bandcamp.com/track/bad-guy"),
        ];
        let probed = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let p2 = probed.clone();
        let chosen = rt.block_on(select_substitute_from_candidates(
            "youtube",
            "dpi_blocked_yt_1",
            candidates,
            true,
            move |s, i| {
                let p = p2.clone();
                async move {
                    p.lock().unwrap().push(format!("{s}:{i}"));
                    s == "bandcamp"
                }
            },
        ));
        assert_eq!(
            chosen,
            Some(("bandcamp".into(), "https://artist.bandcamp.com/track/bad-guy".into()))
        );
        // Must NEVER have probed another youtube candidate!
        assert!(!probed.lock().unwrap().iter().any(|k| k.starts_with("youtube:")));
        // Must be cached in SUBST for subsequent seeks/replays.
        assert_eq!(
            subst_get("youtube:dpi_blocked_yt_1"),
            Some(("bandcamp".into(), "https://artist.bandcamp.com/track/bad-guy".into()))
        );
    }

    #[test]
    fn serve_chunked_falls_back_on_same_socket_when_upstream_dpi_fails_or_stalls() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // Case 1: Mock upstream returns 502 (simulating DPI reset/block on googlevideo.com).
            let dead_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let dead_port = dead_listener.local_addr().unwrap().port();
            let dead_hits = Arc::new(AtomicUsize::new(0));
            let dead_hits_bg = dead_hits.clone();
            tokio::spawn(async move {
                while let Ok((mut s, _)) = dead_listener.accept().await {
                    dead_hits_bg.fetch_add(1, Ordering::SeqCst);
                    let mut req = [0u8; 512];
                    let _ = s.read(&mut req).await;
                    let _ = s
                        .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        .await;
                }
            });

            let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy_listener.local_addr().unwrap().port();
            let refreshed = Arc::new(AtomicBool::new(false));
            let refreshed_srv = refreshed.clone();
            let fallback_called = Arc::new(AtomicBool::new(false));
            let fallback_srv = fallback_called.clone();

            let srv = tokio::spawn(async move {
                let (sock, _) = proxy_listener.accept().await.unwrap();
                serve_chunked_inner(
                    sock,
                    "youtube",
                    "dpi_reset_test_1",
                    "youtube",
                    "dpi_reset_test_1",
                    Some("bytes=0-"),
                    None,
                    false,
                    Duration::from_millis(400),
                    Duration::from_millis(400),
                    Duration::from_millis(400),
                    Duration::from_millis(400),
                    move |fresh| {
                        let rf = refreshed_srv.clone();
                        async move {
                            if fresh {
                                rf.store(true, Ordering::SeqCst);
                            }
                            Ok(Resolved {
                                url: format!("http://127.0.0.1:{dead_port}/videoplayback"),
                                user_agent: None,
                                referer: None,
                                hls: false,
                                at: Instant::now(),
                            })
                        }
                    },
                    move |sock, _tee, err_code, _err_detail| {
                        let fb = fallback_srv.clone();
                        async move {
                            assert_eq!(err_code, "source_down");
                            fb.store(true, Ordering::SeqCst);
                            serve_bytes(sock, b"SOUNDCLOUD_FALLBACK_AUDIO", "audio/mpeg", Some("bytes=0-"), false).await
                        }
                    },
                )
                .await
                .unwrap();
            });

            let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
            let mut resp = Vec::new();
            client.read_to_end(&mut resp).await.unwrap();
            srv.await.unwrap();
            let text = String::from_utf8_lossy(&resp);
            assert!(text.starts_with("HTTP/1.1 206 Partial Content"), "expected fallback 206, got: {text}");
            assert!(text.ends_with("SOUNDCLOUD_FALLBACK_AUDIO"), "missing fallback payload: {text}");
            assert!(refreshed.load(Ordering::SeqCst), "should retry fresh resolve before fallback");
            assert!(fallback_called.load(Ordering::SeqCst), "fallback should run");
            assert!(dead_hits.load(Ordering::SeqCst) >= 2);

            // Case 2: Mock upstream sends 206 headers then stalls indefinitely on byte 0 (DPI throttle).
            let stall_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let stall_port = stall_listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((mut s, _)) = stall_listener.accept().await {
                    tokio::spawn(async move {
                        let mut req = [0u8; 512];
                        let _ = s.read(&mut req).await;
                        let _ = s
                            .write_all(
                                b"HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nContent-Length: 100\r\nContent-Range: bytes 0-99/100\r\n\r\n",
                            )
                            .await;
                        // Hold connection open sending 0 body bytes to simulate DPI blackhole.
                        tokio::time::sleep(Duration::from_secs(5)).await;
                    });
                }
            });

            let proxy_listener2 = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port2 = proxy_listener2.local_addr().unwrap().port();
            let srv2 = tokio::spawn(async move {
                let (sock, _) = proxy_listener2.accept().await.unwrap();
                serve_chunked_inner(
                    sock,
                    "youtube",
                    "dpi_stall_test_2",
                    "youtube",
                    "dpi_stall_test_2",
                    None,
                    None,
                    false,
                    Duration::from_millis(300),
                    Duration::from_millis(200),
                    Duration::from_millis(300),
                    Duration::from_millis(300),
                    move |_fresh| async move {
                        Ok(Resolved {
                            url: format!("http://127.0.0.1:{stall_port}/stalled"),
                            user_agent: None,
                            referer: None,
                            hls: false,
                            at: Instant::now(),
                        })
                    },
                    move |sock, _tee, err_code, _err_detail| async move {
                        assert_eq!(err_code, "dpi_blocked");
                        serve_bytes(sock, b"STALL_FALLBACK_OK", "audio/mpeg", None, false).await
                    },
                )
                .await
                .unwrap();
            });

            let mut client2 = TcpStream::connect(("127.0.0.1", proxy_port2)).await.unwrap();
            let mut resp2 = Vec::new();
            client2.read_to_end(&mut resp2).await.unwrap();
            srv2.await.unwrap();
            let text2 = String::from_utf8_lossy(&resp2);
            assert!(text2.starts_with("HTTP/1.1 200 OK"), "expected fallback 200 on byte-0 stall, got: {text2}");
            assert!(text2.ends_with("STALL_FALLBACK_OK"), "missing fallback payload: {text2}");

            // Case 3: Expired URL returns 403 -> fresh resolve succeeds -> serves YouTube without fallback!
            let ok_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let ok_port = ok_listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((mut s, _)) = ok_listener.accept().await {
                    let mut req = [0u8; 512];
                    let n = s.read(&mut req).await.unwrap_or(0);
                    let req_str = String::from_utf8_lossy(&req[..n]);
                    if req_str.contains("/expired") {
                        let _ = s
                            .write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                            .await;
                    } else {
                        let body = b"FRESH_YT_AUDIO_BYTES";
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nContent-Length: {}\r\nContent-Range: bytes 0-{}/{}\r\nConnection: close\r\n\r\n",
                            body.len(),
                            body.len() - 1,
                            body.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(body).await;
                    }
                }
            });

            let proxy_listener3 = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port3 = proxy_listener3.local_addr().unwrap().port();
            let fb3_called = Arc::new(AtomicBool::new(false));
            let fb3_srv = fb3_called.clone();
            let srv3 = tokio::spawn(async move {
                let (sock, _) = proxy_listener3.accept().await.unwrap();
                serve_chunked_inner(
                    sock,
                    "youtube",
                    "yt_refresh_ok_3",
                    "youtube",
                    "yt_refresh_ok_3",
                    Some("bytes=0-"),
                    None,
                    false,
                    Duration::from_millis(500),
                    Duration::from_millis(500),
                    Duration::from_millis(500),
                    Duration::from_millis(500),
                    move |fresh| async move {
                        let path = if fresh { "/fresh" } else { "/expired" };
                        Ok(Resolved {
                            url: format!("http://127.0.0.1:{ok_port}{path}"),
                            user_agent: None,
                            referer: None,
                            hls: false,
                            at: Instant::now(),
                        })
                    },
                    move |sock, _tee, _err_code, _err_detail| {
                        let fb = fb3_srv.clone();
                        async move {
                            fb.store(true, Ordering::SeqCst);
                            serve_bytes(sock, b"SHOULD_NOT_RUN", "audio/mpeg", None, false).await
                        }
                    },
                )
                .await
                .unwrap();
            });

            let mut client3 = TcpStream::connect(("127.0.0.1", proxy_port3)).await.unwrap();
            let mut resp3 = Vec::new();
            client3.read_to_end(&mut resp3).await.unwrap();
            srv3.await.unwrap();
            let text3 = String::from_utf8_lossy(&resp3);
            assert!(text3.starts_with("HTTP/1.1 206 Partial Content"), "expected fresh YT 206, got: {text3}");
            assert!(text3.ends_with("FRESH_YT_AUDIO_BYTES"), "missing fresh YT payload: {text3}");
            assert!(!fb3_called.load(Ordering::SeqCst), "fallback must NOT run when fresh YT succeeds");
        });
    }

    #[test]
    fn classify_error_code_covers_all_categories() {
        assert_eq!(
            classify_error_code("youtube", None, "dns error: failed to lookup address information: os error 11001", false),
            "no_internet"
        );
        assert_eq!(
            classify_error_code("soundcloud", None, "Network is unreachable (os error 10051)", false),
            "no_internet"
        );
        assert_eq!(
            classify_error_code("youtube", Some(407), "Proxy Authentication Required", false),
            "proxy_error"
        );
        assert_eq!(
            classify_error_code("soundcloud", None, "error trying to connect: socks5 tunnel failed", false),
            "proxy_error"
        );
        assert_eq!(
            classify_error_code("youtube", None, "Sign in to confirm you're not a bot", false),
            "vpn_blocked"
        );
        assert_eq!(
            classify_error_code(
                "youtube",
                None,
                "YouTube просит войти (антибот-проверка для этой сети, клиент ANDROID)",
                false
            ),
            "vpn_blocked"
        );
        assert_eq!(classify_error_code("youtube", Some(403), "upstream HTTP 403", false), "vpn_blocked");
        assert_eq!(classify_error_code("youtube", Some(429), "upstream HTTP 429", false), "vpn_blocked");
        assert_eq!(
            classify_error_code("youtube", None, "stream failed before first byte", true),
            "dpi_blocked"
        );
        assert_eq!(
            classify_error_code("youtube", None, "connection reset by peer (os error 10054)", false),
            "dpi_blocked"
        );
        assert_eq!(
            classify_error_code("youtube", None, "connection closed before message completed", false),
            "dpi_blocked"
        );
        assert_eq!(
            classify_error_code("soundcloud", Some(404), "upstream HTTP 404", false),
            "geo_or_unavailable"
        );
        assert_eq!(
            classify_error_code("youtube", None, "Video unavailable in your country", false),
            "geo_or_unavailable"
        );
        assert_eq!(
            classify_error_code("soundcloud", Some(502), "upstream HTTP 502", false),
            "source_down"
        );
        assert_eq!(
            classify_error_code("soundcloud", Some(503), "HTTP 503 Service Unavailable", false),
            "source_down"
        );
        assert_eq!(
            classify_error_code("soundcloud", None, "HTTP 503 Service Unavailable", false),
            "source_down"
        );
        assert_eq!(
            classify_error_code("soundcloud", Some(522), "Cloudflare 522", false),
            "source_down"
        );
        assert_eq!(
            classify_error_code("soundcloud", None, "request timed out", false),
            "timeout"
        );
        // Ensure "message" does NOT false-match "age" -> geo_or_unavailable.
        assert_eq!(
            classify_error_code("soundcloud", None, "unexpected error message from peer", false),
            "unknown"
        );
        assert_eq!(
            classify_error_code("soundcloud", None, "something strange happened", false),
            "unknown"
        );
    }

    #[test]
    fn error_route_and_local_http_loopback_bypass_work() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // Verify loopback host detection.
            assert!(is_loopback_url("http://127.0.0.1:45123/t/abc/youtube/3132"));
            assert!(is_loopback_url("http://localhost:8080/e/tok/youtube/3132"));
            assert!(!is_loopback_url("https://rr1.googlevideo.com/videoplayback"));

            // Spin up a local `serve()` listener and exercise `/e/` + `write_proxy_error`
            // using `local_http()` (which has `.no_proxy()`).
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((sock, _)) = listener.accept().await {
                    tokio::spawn(async move {
                        let _ = serve(sock).await;
                    });
                }
            });

            let tok = PROXY_TOKEN.as_str();
            let test_id = "err_route_vid_99";
            let hex_id = hex(test_id);
            clear_proxy_err("youtube", test_id);

            // Empty -> 204 No Content
            let e_url = format!("http://127.0.0.1:{port}/e/{tok}/youtube/{hex_id}");
            let r_empty = local_http().get(&e_url).send().await.unwrap();
            assert_eq!(r_empty.status().as_u16(), 204);

            // Record an error -> 200 OK JSON {"code":"vpn_blocked","detail":"..."}
            record_proxy_err("youtube", test_id, "vpn_blocked", "Sign in to confirm you're not a bot");
            let r_hit = local_http().get(&e_url).send().await.unwrap();
            assert_eq!(r_hit.status().as_u16(), 200);
            let v: serde_json::Value = r_hit.json().await.unwrap();
            assert_eq!(v["code"], "vpn_blocked");
            assert_eq!(v["detail"], "Sign in to confirm you're not a bot");

            // Missing local file emits X-Poly-Error-Code: geo_or_unavailable and populates `/e/`
            let missing_local_id = "nonexistent_file_for_test.mp3";
            let t_local_url = format!("http://127.0.0.1:{port}/t/{tok}/local/{}", hex(missing_local_id));
            let r_local = local_http().get(&t_local_url).send().await.unwrap();
            assert_eq!(r_local.status().as_u16(), 404);
            assert_eq!(
                r_local.headers().get("x-poly-error-code").and_then(|v| v.to_str().ok()),
                Some("geo_or_unavailable")
            );
            let body_local = r_local.text().await.unwrap();
            assert!(body_local.starts_with("[poly:geo_or_unavailable]"));
            let r_local_e = local_http()
                .get(format!("http://127.0.0.1:{port}/e/{tok}/local/{}", hex(missing_local_id)))
                .send()
                .await
                .unwrap();
            assert_eq!(r_local_e.status().as_u16(), 200);
            let v_local: serde_json::Value = r_local_e.json().await.unwrap();
            assert_eq!(v_local["code"], "geo_or_unavailable");

            // Case: serve_chunked_inner resolve bot-check -> vpn_blocked header & /e/ entry.
            let bot_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let bot_port = bot_listener.local_addr().unwrap().port();
            let bot_vid = "bot_blocked_vid_7";
            clear_proxy_err("youtube", bot_vid);
            let bot_srv = tokio::spawn(async move {
                let (sock, _) = bot_listener.accept().await.unwrap();
                serve_chunked_inner(
                    sock,
                    "youtube",
                    bot_vid,
                    "youtube",
                    bot_vid,
                    None,
                    None,
                    false,
                    Duration::from_millis(300),
                    Duration::from_millis(300),
                    Duration::from_millis(300),
                    Duration::from_millis(300),
                    move |_fresh| async move {
                        Err("YouTube просит войти (антибот-проверка для этой сети, клиент ANDROID)".to_string())
                    },
                    move |mut sock, _tee, err_code, err_detail| async move {
                        let (sc, sr) = http_status_for_error_code(err_code);
                        write_proxy_error(&mut sock, sc, sr, "youtube", bot_vid, err_code, &err_detail).await
                    },
                )
                .await
                .unwrap();
            });
            let mut bot_client = TcpStream::connect(("127.0.0.1", bot_port)).await.unwrap();
            let mut bot_resp = Vec::new();
            bot_client.read_to_end(&mut bot_resp).await.unwrap();
            bot_srv.await.unwrap();
            let bot_text = String::from_utf8_lossy(&bot_resp);
            assert!(bot_text.starts_with("HTTP/1.1 403 Forbidden"), "got: {bot_text}");
            assert!(bot_text.contains("X-Poly-Error-Code: vpn_blocked"), "got: {bot_text}");
            assert!(bot_text.contains("[poly:vpn_blocked]"), "got: {bot_text}");
            let bot_e = local_http()
                .get(format!("http://127.0.0.1:{port}/e/{tok}/youtube/{}", hex(bot_vid)))
                .send()
                .await
                .unwrap();
            assert_eq!(bot_e.status().as_u16(), 200);
            let bot_json: serde_json::Value = bot_e.json().await.unwrap();
            assert_eq!(bot_json["code"], "vpn_blocked");
        });
    }

    #[test]
    fn subst_disk_cache_validates_and_s_route_registers_substitutions() {
        use super::{
            flush_subst_to_path, is_valid_spotify_id, is_valid_track_id, load_subst_from_path,
            make_spotify_track, remember_substitution, subst_remove,
        };

        assert!(is_valid_spotify_id("4cOdK2wGLETKBW3PvgPWqT"));
        assert!(!is_valid_spotify_id("short"));
        assert!(!is_valid_spotify_id("4cOdK2wGLETKBW3PvgPWq!"));
        assert!(is_valid_track_id("spotify", "4cOdK2wGLETKBW3PvgPWqT"));
        assert!(is_valid_track_id("youtube", "dQw4w9WgXcQ"));
        assert!(is_valid_track_id("soundcloud", "https://soundcloud.com/rick/never"));
        assert!(!is_valid_track_id("soundcloud", "https://evil.example/a/b"));

        let sp_id = "11dFghVXANMlKmJXsNCbNl";
        let sp_track = make_spotify_track(
            sp_id.into(),
            "Cut To The Feeling".into(),
            "Carly Rae Jepsen".into(),
            Some("https://i.scdn.co/image/ab67616d0000b273demo1".into()),
            207.9,
        );
        assert_eq!(sp_track.source, "spotify");
        assert_eq!(sp_track.id, sp_id);
        assert_eq!(
            sp_track.artwork.as_deref(),
            Some("https://image-cdn-ak.spotifycdn.com/image/ab67616d0000b273demo1")
        );
        assert!((sp_track.duration_sec - 207.9).abs() < 0.01);
        assert!(sp_track.url.contains("/t/"));
        let meta = META
            .lock()
            .unwrap()
            .get(&format!("spotify:{sp_id}"))
            .cloned()
            .expect("spotify META registered");
        assert_eq!(meta.0, "Cut To The Feeling");
        assert_eq!(meta.1, "Carly Rae Jepsen");

        // Self-mapping and spotify-as-target are rejected.
        let sp_self = "22dFghVXANMlKmJXsNCbNl";
        subst_remove(&format!("spotify:{sp_self}"));
        remember_substitution("spotify", sp_self, "spotify", sp_self);
        remember_substitution("spotify", sp_self, "spotify", sp_id);
        assert!(subst_get(&format!("spotify:{sp_self}")).is_none());

        // Disk flush & reload validates every entry and drops corrupt/bad records.
        let tmp_dir = std::env::temp_dir().join(format!(
            "poly_subst_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&tmp_dir).unwrap();
        let cache_file = tmp_dir.join("subst_cache.json");

        let sp_disk = "33dFghVXANMlKmJXsNCbNl";
        subst_remove(&format!("spotify:{sp_disk}"));
        remember_substitution("spotify", sp_disk, "youtube", "dQw4w9WgXcQ");
        flush_subst_to_path(&cache_file);
        subst_remove(&format!("spotify:{sp_disk}"));
        assert!(subst_get(&format!("spotify:{sp_disk}")).is_none());

        load_subst_from_path(&cache_file);
        assert_eq!(
            subst_get(&format!("spotify:{sp_disk}")),
            Some(("youtube".into(), "dQw4w9WgXcQ".into()))
        );

        // Tampered file with invalid target/self-map ignores bad entries.
        let bad_sp = "44dFghVXANMlKmJXsNCbNl";
        let poisoned = serde_json::json!([
            [format!("spotify:{bad_sp}"), ["soundcloud", "https://evil.example/ssrf"]],
            [format!("spotify:{bad_sp}"), ["spotify", bad_sp]],
            [format!("spotify:{sp_disk}"), ["youtube", "abcDEF12345"]]
        ]);
        std::fs::write(&cache_file, serde_json::to_vec(&poisoned).unwrap()).unwrap();
        subst_remove(&format!("spotify:{bad_sp}"));
        subst_remove(&format!("spotify:{sp_disk}"));
        load_subst_from_path(&cache_file);
        assert!(subst_get(&format!("spotify:{bad_sp}")).is_none());
        assert_eq!(
            subst_get(&format!("spotify:{sp_disk}")),
            Some(("youtube".into(), "abcDEF12345".into()))
        );

        // Corrupt JSON is silently ignored.
        std::fs::write(&cache_file, b"{not json").unwrap();
        load_subst_from_path(&cache_file);
        let _ = std::fs::remove_dir_all(&tmp_dir);

        // Authenticated /s/ proxy route test.
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((sock, _)) = listener.accept().await {
                    tokio::spawn(async move {
                        let _ = serve(sock).await;
                    });
                }
            });

            let tok = PROXY_TOKEN.as_str();
            let sp_route = "55dFghVXANMlKmJXsNCbNl";
            subst_remove(&format!("spotify:{sp_route}"));

            // Wrong token -> 403
            let r403 = local_http()
                .get(format!(
                    "http://127.0.0.1:{port}/s/badtoken/spotify/{}?ts=youtube&ti={}",
                    hex(sp_route),
                    hex("dQw4w9WgXcQ")
                ))
                .send()
                .await
                .unwrap();
            assert_eq!(r403.status().as_u16(), 403);

            // Self-mapping -> 400
            let r400 = local_http()
                .get(format!(
                    "http://127.0.0.1:{port}/s/{tok}/youtube/{}?ts=youtube&ti={}",
                    hex("dQw4w9WgXcQ"),
                    hex("dQw4w9WgXcQ")
                ))
                .send()
                .await
                .unwrap();
            assert_eq!(r400.status().as_u16(), 400);

            // Valid mapping -> 204 & persisted in SUBST
            let r204 = local_http()
                .get(format!(
                    "http://127.0.0.1:{port}/s/{tok}/spotify/{}?ts=youtube&ti={}",
                    hex(sp_route),
                    hex("dQw4w9WgXcQ")
                ))
                .send()
                .await
                .unwrap();
            assert_eq!(r204.status().as_u16(), 204);
            assert_eq!(
                subst_get(&format!("spotify:{sp_route}")),
                Some(("youtube".into(), "dQw4w9WgXcQ".into()))
            );
        });
    }
}

#[cfg(test)]
mod security_hardening_tests {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    use super::*;

    #[test]
    fn sha256_matches_nist_vectors_and_disk_paths_fit_max_path_with_legacy_fallback() {
        // NIST FIPS 180-4 test vectors.
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );

        let dir = std::env::temp_dir().join(format!(
            "poly-sha256-cache-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();

        // Extremely long external/bandcamp ID (500 bytes) stays fixed 75-char filename.
        let long_id = format!("archive-flac:item_long/{}.flac", "a".repeat(460));
        let new_p = offline_path_in(&dir, "external", &long_id);
        let fname = new_p.file_name().unwrap().to_str().unwrap();
        assert_eq!(fname.len(), 5 + 64 + 6); // s256_<64hex>.audio
        std::fs::write(&new_p, b"FLAC_DATA").unwrap();
        assert_eq!(offline_file_in(&dir, "external", &long_id), Some(new_p.clone()));
        assert_eq!(cache_file_in(&dir, "external", &long_id), Some(new_p));

        // Legacy hex()-named file is still discovered via read-only fallback.
        let legacy_p = legacy_offline_path_in(&dir, "youtube", "dQw4w9WgXcQ").unwrap();
        std::fs::write(&legacy_p, b"LEGACY_AUDIO").unwrap();
        assert_eq!(
            offline_file_in(&dir, "youtube", "dQw4w9WgXcQ"),
            Some(legacy_p.clone())
        );
        assert_eq!(
            cache_file_in(&dir, "youtube", "dQw4w9WgXcQ"),
            Some(legacy_p.clone())
        );

        // Once a new SHA-256 file exists, it takes precedence over legacy.
        let fresh_p = offline_path_in(&dir, "youtube", "dQw4w9WgXcQ");
        std::fs::write(&fresh_p, b"NEW_AUDIO").unwrap();
        assert_eq!(
            offline_file_in(&dir, "youtube", "dQw4w9WgXcQ"),
            Some(fresh_p)
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn mp3_repair_3_frame_guard_non_mp3_preservation_and_windows_rename() {
        // Non-MP3 binary containing a single accidental MP3 sync word (0xFF FB 90 00)
        // plus invalid "ID3" bytes must NOT be misclassified or destroyed!
        let mut fake_wma = vec![0x30u8; 8192];
        fake_wma[120..124].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]); // single false sync
        fake_wma[600..603].copy_from_slice(b"ID3"); // invalid mid-stream ID3
        assert!(has_healthy_mp3_xing(&fake_wma, fake_wma.len() as u64));
        assert_eq!(repair_mp3_preserving_id3(&fake_wma), fake_wma);

        // Real MP3 with a bad mid-stream "ID3" inside leading junk + 6 valid frames:
        // resyncs past invalid ID3 and repairs cleanly instead of truncating!
        let mut frame = vec![0x22u8; 417];
        frame[0..4].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]);
        let mut mp3_with_bad_id3 = Vec::new();
        mp3_with_bad_id3.extend_from_slice(b"ID3\x03\x00\x00\xFF\xFF\xFF\xFF"); // invalid syncsafe
        for _ in 0..6 {
            mp3_with_bad_id3.extend_from_slice(&frame);
        }
        let repaired = repair_mp3_preserving_id3(&mp3_with_bad_id3);
        assert_eq!(repaired.len(), 417 * 7);
        assert_eq!(&repaired[36..40], b"Xing");
        assert_eq!(u32::from_be_bytes(repaired[44..48].try_into().unwrap()), 6);

        // Windows NTFS test: `serve_file` must `drop(f)` before `rename`, replacing the
        // file on disk cleanly without ERROR_ACCESS_DENIED and keeping disk/response in sync!
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let dir = std::env::temp_dir().join(format!(
                "poly-mp3-rename-test-{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            std::fs::create_dir_all(&dir).unwrap();
            let mp3_file = dir.join("track.audio");
            let mut raw = Vec::new();
            for _ in 0..10 {
                raw.extend_from_slice(&frame);
            }
            std::fs::write(&mp3_file, &raw).unwrap();

            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let path_srv = mp3_file.clone();
            let srv = tokio::spawn(async move {
                let (sock, _) = listener.accept().await.unwrap();
                serve_file(sock, &path_srv, Some("bytes=0-"), false).await.unwrap();
            });
            let mut client = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            let mut resp = Vec::new();
            client.read_to_end(&mut resp).await.unwrap();
            srv.await.unwrap();

            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let body = &resp[hdr_end + 4..];
            let on_disk = std::fs::read(&mp3_file).unwrap();
            // Disk file MUST be repaired (11 frames = Xing + 10) AND match served body 1:1!
            assert_eq!(on_disk.len(), 417 * 11);
            assert_eq!(&on_disk[36..40], b"Xing");
            assert_eq!(body, on_disk.as_slice());
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn loopback_and_hls_url_validators_block_ssrf_and_127_domain_spoof() {
        assert!(is_loopback_url("http://127.0.0.1:45123/t/tok/youtube/61"));
        assert!(is_loopback_url("http://127.0.0.2:8080/x"));
        assert!(is_loopback_url("http://127.1/x"));
        assert!(is_loopback_url("http://localhost:8080/x"));
        assert!(is_loopback_url("http://[::1]:8080/x"));
        assert!(!is_loopback_url("https://127.evil.com/videoplayback"));
        assert!(!is_loopback_url("https://127.0.0.1.nip.io/x"));
        assert!(!is_loopback_url("https://localhost.attacker.test/x"));

        assert!(is_allowed_hls_url("https://cf-hls-media.sndcdn.com/media/0/100/seg.m4s"));
        assert!(is_allowed_hls_url("https://media.soundcloud.com/playlist.m3u8"));
        assert!(is_allowed_hls_url("https://playback.media-streaming.soundcloud.cloud/playlist.m3u8"));
        assert!(is_allowed_hls_url("https://soundcloud.cloud/media/seg.m4s"));
        assert!(is_allowed_hls_url("https://d1234.cloudfront.net/seg.mp3"));
        for bad in [
            "http://cf-hls-media.sndcdn.com/seg.m4s",
            "http://playback.media-streaming.soundcloud.cloud/playlist.m3u8",
            "https://evil-soundcloud.cloud/seg.m4s",
            "https://127.0.0.1/seg.m4s",
            "https://169.254.169.254/latest/meta-data",
            "https://evil.example/seg.m4s",
            "https://cf-hls-media.sndcdn.com:8443/seg.m4s",
            "https://sndcdn.com@127.0.0.1/seg.m4s",
        ] {
            assert!(!is_allowed_hls_url(bad), "expected HLS URL {bad:?} to be rejected");
        }

        // UNC/device/mixed-slash/traversal paths rejected before canonicalize.
        for bad_path in [
            r"\\attacker\share\x.mp3",
            "//attacker/share/x.mp3",
            r"\/attacker\share\x.mp3",
            r"/\attacker/share/x.mp3",
            r"\??\C:\Windows\win.ini",
            "/??/C:/Windows/win.ini",
            r"\\?\UNC\attacker\share\x.mp3",
            r"\\.\pipe\secret",
            r"C:\Users\Alice\imported\..\secret.mp3",
            "/data/user/0/app/imported/../secret.mp3",
            r"C:..\secret.mp3",
            "",
        ] {
            assert!(is_unsafe_local_path(bad_path), "expected path {bad_path:?} to be rejected");
        }
        assert!(!is_unsafe_local_path(r"C:\Users\Alice\imported\song.mp3"));
        assert!(!is_unsafe_local_path(r"C:\Users\Alice\imported\Wait...mp3"));
        assert!(!is_unsafe_local_path("/data/user/0/app/imported/song.mp3"));
    }

    #[test]
    fn mp4_walk_handles_deep_nesting_and_truncated_esds_without_crash() {
        // 8192 repeated zero-size `moov` boxes would previously overflow a 1 MB stack!
        let mut deep = Vec::with_capacity(16 + 8 * 8192);
        deep.extend_from_slice(&16u32.to_be_bytes());
        deep.extend_from_slice(b"ftypM4A \x00\x00\x00\x00");
        for _ in 0..8192 {
            deep.extend_from_slice(&0u32.to_be_bytes());
            deep.extend_from_slice(b"moov");
        }
        assert!(!is_sbr_he_aac_mp4_bytes(&deep));

        // Truncated esds descriptor followed by adjacent box bytes must NOT read past es_end.
        let mut trunc = Vec::new();
        trunc.extend_from_slice(&16u32.to_be_bytes());
        trunc.extend_from_slice(b"ftypM4A \x00\x00\x00\x00");
        // esds box of 16 bytes with ES tag length 1 (truncated) followed by SBR-like bytes in next box
        trunc.extend_from_slice(&16u32.to_be_bytes());
        trunc.extend_from_slice(b"esds");
        trunc.extend_from_slice(&[0, 0, 0, 0, 3, 1, 0, 0]);
        trunc.extend_from_slice(&[0x2A, 0x10, 0x2A, 0x10, 0x2A, 0x10]);
        assert!(!is_sbr_he_aac_mp4_bytes(&trunc));
    }

    #[test]
    fn proxy_enforces_method_host_header_and_token_redaction() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((sock, _)) = listener.accept().await {
                    tokio::spawn(async move {
                        let _ = serve(sock).await;
                    });
                }
            });

            let tok = PROXY_TOKEN.as_str();
            assert_eq!(
                redact_proxy_token(&format!("error for url (http://127.0.0.1:{port}/t/{tok}/yt/61)")),
                format!("error for url (http://127.0.0.1:{port}/t/<redacted>/yt/61)")
            );

            // POST rejected with 405 Method Not Allowed.
            let mut s1 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s1.write_all(
                format!("POST /m/{tok}/youtube/61 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n").as_bytes(),
            )
            .await
            .unwrap();
            let mut r1 = Vec::new();
            s1.read_to_end(&mut r1).await.unwrap();
            assert!(String::from_utf8_lossy(&r1).starts_with("HTTP/1.1 405"));

            // DNS rebinding Host header rejected with 403 Forbidden.
            let mut s2 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s2.write_all(
                format!("GET /m/{tok}/youtube/61 HTTP/1.1\r\nHost: rebind.attacker.test:{port}\r\n\r\n").as_bytes(),
            )
            .await
            .unwrap();
            let mut r2 = Vec::new();
            s2.read_to_end(&mut r2).await.unwrap();
            assert!(String::from_utf8_lossy(&r2).starts_with("HTTP/1.1 403"));

            // HEAD returns headers without body.
            let mut s3 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s3.write_all(
                format!("HEAD /m/{tok}/youtube/61 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n").as_bytes(),
            )
            .await
            .unwrap();
            let mut r3 = Vec::new();
            s3.read_to_end(&mut r3).await.unwrap();
            assert!(String::from_utf8_lossy(&r3).starts_with("HTTP/1.1 204"));

            // HEAD /s/... MUST be rejected with 405 and NEVER mutate SUBST state.
            let sp_id = "0123456789abcdef012345";
            let yt_id = "dQw4w9WgXcQ";
            let sp_hex = hex(sp_id);
            let yt_hex = hex(yt_id);
            let mut s4 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s4.write_all(
                format!(
                    "HEAD /s/{tok}/spotify/{sp_hex}?ts=youtube&ti={yt_hex} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r4 = Vec::new();
            s4.read_to_end(&mut r4).await.unwrap();
            assert!(
                String::from_utf8_lossy(&r4).starts_with("HTTP/1.1 405"),
                "HEAD /s/ should return 405, got: {}",
                String::from_utf8_lossy(&r4)
            );
            assert!(
                subst_get(&format!("spotify:{sp_id}")).is_none(),
                "HEAD /s/ must not mutate SUBST"
            );
        });

        // Concurrent start() calls must return the exact same bound port.
        let handles: Vec<_> = (0..4)
            .map(|_| std::thread::spawn(|| start().unwrap()))
            .collect();
        let ports: Vec<u16> = handles.into_iter().map(|h| h.join().unwrap()).collect();
        assert!(ports[0] > 0);
        assert!(ports.iter().all(|&p| p == ports[0]));
    }

    #[test]
    fn serve_chunked_rejects_midstream_200_splice_and_clears_orig_error() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // Upstream serves chunk 0 (1 MiB) as valid 206, then misbehaves with 200 OK
            // HTML on chunk 1: proxy must NOT splice HTML into the active audio stream.
            let total = (1usize << 20) + 16;
            let up_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = up_listener.local_addr().unwrap().port();
            let req_count = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let req_count_bg = req_count.clone();
            tokio::spawn(async move {
                while let Ok((mut s, _)) = up_listener.accept().await {
                    let n = req_count_bg.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    let mut req = [0u8; 512];
                    let _ = s.read(&mut req).await;
                    if n == 0 {
                        let chunk = vec![0x41u8; 1 << 20];
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nContent-Length: {}\r\nContent-Range: bytes 0-{}/{}\r\nConnection: close\r\n\r\n",
                            chunk.len(),
                            chunk.len() - 1,
                            total
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(&chunk).await;
                    } else {
                        let html = b"<html>BAD_ERROR_PAGE</html>";
                        let hdr = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            html.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(html).await;
                    }
                }
            });

            // Record an error on original substituted spotify key: must be cleared on chunk 0.
            record_proxy_err("spotify", "orig_sp_err_clear_1", "timeout", "old err");
            let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy_listener.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy_listener.accept().await.unwrap();
                serve_chunked_inner(
                    sock,
                    "youtube",
                    "sub_yt_clean_1",
                    "spotify",
                    "orig_sp_err_clear_1",
                    None,
                    None,
                    false,
                    Duration::from_millis(500),
                    Duration::from_millis(500),
                    Duration::from_millis(500),
                    Duration::from_millis(500),
                    move |_fresh| async move {
                        Ok(Resolved {
                            url: format!("http://127.0.0.1:{up_port}/videoplayback"),
                            user_agent: None,
                            referer: None,
                            hls: false,
                            at: Instant::now(),
                        })
                    },
                    move |sock, _tee, _code, _detail| async move {
                        drop(sock);
                        Ok(())
                    },
                )
                .await
                .unwrap();
            });

            let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
            let mut resp = Vec::new();
            client.read_to_end(&mut resp).await.unwrap();
            srv.await.unwrap();

            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let body = &resp[hdr_end + 4..];
            assert_eq!(body.len(), 1 << 20);
            assert!(!body.windows(4).any(|w| w == b"<htm"));
            assert!(get_proxy_err("spotify", "orig_sp_err_clear_1").is_none());
        });
    }
}

#[cfg(test)]
mod live_art {
    /// Network: prints the covers search returns (cargo test live_art -- --ignored --nocapture).
    #[test]
    #[ignore]
    fn bad_guy_covers() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        for src in ["youtube", "soundcloud"] {
            let r = rt.block_on(super::search_in("bad guy falling in reverse".into(), src.into()));
            for t in r.unwrap_or_default().into_iter().take(3) {
                println!("{src} | {} — {} | {:?}", t.artist, t.title, t.artwork);
            }
        }
    }
}

/// The shared HTTP client (for external upstream requests; honors OS/VPN system proxy).
pub(crate) fn http() -> &'static reqwest::Client {
    &HTTP
}

/// Loopback-only HTTP client built with `.no_proxy()` so OS/VPN system proxies
/// never hijack `127.0.0.1` / `localhost` traffic (Ticket #40).
pub(crate) fn local_http() -> &'static reqwest::Client {
    &LOCAL_HTTP
}

#[cfg(test)]
mod live_subst {
    /// Network: a dead video id with a real song's name plays the song from elsewhere,
    /// and «Похожие» for it isn't empty (cargo test live_subst -- --ignored --nocapture).
    #[test]
    #[ignore]
    fn dead_track_gets_a_copy_and_similar() {
        super::META.lock().unwrap().insert("youtube:zzzzzzzzzz0".into(), ("Bad Guy".into(), "Billie Eilish".into(), 194.0));
        let s = super::RT.block_on(super::substitute("youtube", "zzzzzzzzzz0"));
        println!("substitute: {s:?}");
        assert!(s.is_some());
        let r = super::RT.block_on(super::related("youtube".into(), "zzzzzzzzzz0".into())).unwrap();
        println!("related: {}", r.len());
        assert!(r.len() >= 5);
    }
}
