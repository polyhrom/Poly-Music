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
        .max_blocking_threads(64)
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
static DNS_SEM: LazyLock<std::sync::Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| std::sync::Arc::new(tokio::sync::Semaphore::new(16)));
static DNS_CACHE: LazyLock<Mutex<HashMap<String, (Vec<std::net::SocketAddr>, Instant)>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
const DNS_CACHE_TTL: Duration = Duration::from_secs(120);
const DNS_CACHE_MAX: usize = 256;
const DNS_TIMEOUT: Duration = Duration::from_secs(6);

fn dns_cache_get(host: &str) -> Option<Vec<std::net::SocketAddr>> {
    let mut map = DNS_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    if let Some((addrs, at)) = map.get(host) {
        if at.elapsed() < DNS_CACHE_TTL && !addrs.is_empty() {
            return Some(addrs.clone());
        }
        map.remove(host);
    }
    None
}

fn dns_cache_put(host: String, addrs: Vec<std::net::SocketAddr>) {
    if addrs.is_empty() {
        return;
    }
    let mut map = DNS_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    map.retain(|_, (_, at)| at.elapsed() < DNS_CACHE_TTL);
    while map.len() >= DNS_CACHE_MAX {
        if let Some(oldest) = map.iter().min_by_key(|(_, (_, at))| *at).map(|(k, _)| k.clone()) {
            map.remove(&oldest);
        } else {
            break;
        }
    }
    map.insert(host, (addrs, Instant::now()));
}

/// Shared DNS-rebinding guard blocking non-global resolved IPs (private, loopback,
/// link-local, Tailscale `100.64.0.0/10`, ULA, NAT64, IPv4-compat, reserved, etc.).
pub(crate) struct SafePublicDnsResolver;

impl reqwest::dns::Resolve for SafePublicDnsResolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().to_ascii_lowercase();
        Box::pin(async move {
            if let Some(cached) = dns_cache_get(&host) {
                let addrs: reqwest::dns::Addrs = Box::new(cached.into_iter());
                return Ok(addrs);
            }
            let permit = tokio::time::timeout(
                DNS_TIMEOUT,
                std::sync::Arc::clone(&DNS_SEM).acquire_owned(),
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
            let host_lookup = host.clone();
            let resolved = tokio::time::timeout(
                DNS_TIMEOUT,
                tokio::task::spawn_blocking(move || {
                    let _p = permit;
                    polyhrome_shared::net_guard::resolve_client_addrs_blocking(&host_lookup)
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
            dns_cache_put(host, resolved.clone());
            let addrs: reqwest::dns::Addrs = Box::new(resolved.into_iter());
            Ok(addrs)
        })
    }
}

fn build_http_client() -> reqwest::Client {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .read_timeout(Duration::from_secs(30))
        .tcp_keepalive(Duration::from_secs(15))
        .pool_idle_timeout(Duration::from_secs(20))
        .dns_resolver(std::sync::Arc::new(SafePublicDnsResolver))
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
}

fn build_hls_http_client() -> reqwest::Client {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .read_timeout(Duration::from_secs(30))
        .tcp_keepalive(Duration::from_secs(15))
        .pool_idle_timeout(Duration::from_secs(20))
        .dns_resolver(std::sync::Arc::new(SafePublicDnsResolver))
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
}

static HTTP_POOL: LazyLock<std::sync::RwLock<reqwest::Client>> =
    LazyLock::new(|| std::sync::RwLock::new(build_http_client()));
static HLS_HTTP_POOL: LazyLock<std::sync::RwLock<reqwest::Client>> =
    LazyLock::new(|| std::sync::RwLock::new(build_hls_http_client()));
static NET_RESET_GEN: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn hls_http() -> reqwest::Client {
    HLS_HTTP_POOL
        .read()
        .unwrap_or_else(|p| p.into_inner())
        .clone()
}

/// Flushes in-memory DNS caches and swaps `HTTP`/`HLS_HTTP` connection pools cleanly
/// (invoked by `POST /net-reset/<tok>` on mobile interface switches and desktop resume).
pub(crate) fn reset_network_pools() {
    DNS_CACHE.lock().unwrap_or_else(|p| p.into_inner()).clear();
    polyhrome_shared::net_guard::clear_dns_caches();
    *HTTP_POOL.write().unwrap_or_else(|p| p.into_inner()) = build_http_client();
    *HLS_HTTP_POOL.write().unwrap_or_else(|p| p.into_inner()) = build_hls_http_client();
    NET_RESET_GEN.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
}
static LOCAL_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(5))
        .read_timeout(Duration::from_secs(30))
        .build()
        .expect("local http client")
});
static PROXY_CONN_LIMIT: LazyLock<std::sync::Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| std::sync::Arc::new(tokio::sync::Semaphore::new(64)));
static BUFFER_WORK_SEM: LazyLock<std::sync::Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| std::sync::Arc::new(tokio::sync::Semaphore::new(2)));
const MAX_PROXY_FILE_BYTES: u64 = 256 * 1024 * 1024;
const PREFETCH_DEFAULT_MAX_BYTES: u64 = 35 * 1024 * 1024;
const PREFETCH_MIN_MAX_BYTES: u64 = 2 * 1024 * 1024;
const PREFETCH_MAX_MAX_BYTES: u64 = 64 * 1024 * 1024;
const PREFETCH_CHUNK_BUF_BYTES: usize = 64 * 1024;
static DOWNLOAD_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static REPAIR_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static PREFETCH_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static PREFETCH_SEM: LazyLock<std::sync::Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| std::sync::Arc::new(tokio::sync::Semaphore::new(1)));
static PREFETCH_INFLIGHT: LazyLock<Mutex<HashMap<String, std::sync::Arc<PrefetchState>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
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
type ResolveWaiter = tokio::sync::watch::Receiver<Option<Result<Resolved, String>>>;
type SubstWaiter = tokio::sync::watch::Receiver<Option<Option<(String, String)>>>;
static RESOLVE_INFLIGHT: LazyLock<Mutex<HashMap<String, ResolveWaiter>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static SUBST_INFLIGHT: LazyLock<Mutex<HashMap<String, SubstWaiter>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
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
/// Small LRU caches populated by `X-Poly-Prewarm: 1` for instant track transitions (10m TTL).
static SEG0_CACHE: LazyLock<Mutex<VecDeque<(String, Vec<u8>, Instant)>>> =
    LazyLock::new(|| Mutex::new(VecDeque::new()));
/// `(key, resolved_url, total_len, content_type, head_bytes, cached_at)`
static CHUNK0_CACHE: LazyLock<Mutex<VecDeque<(String, Option<String>, u64, String, Vec<u8>, Instant)>>> =
    LazyLock::new(|| Mutex::new(VecDeque::new()));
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
    polyhrome_shared::net_guard::is_blocked_ip_literal(ip)
}

fn parse_ip_host_str(host: &str) -> Option<std::net::IpAddr> {
    polyhrome_shared::net_guard::parse_ip_host_str(host)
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
        || h.ends_with(".localdomain")
        || h.ends_with(".internal")
        || h.ends_with(".arpa")
        || h.ends_with(".ts.net")
        || h.ends_with(".lan")
        || h.ends_with(".home")
        || h.ends_with(".intranet")
    {
        return false;
    }
    if let Some(ip) = parse_ip_host_str(&h) {
        return !is_non_global_ip(ip);
    }
    if polyhrome_shared::net_guard::looks_numeric_or_hex_ip_host(&h) {
        return false;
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
}

/// Returns `true` only if `url` points strictly at this process's own embedded
/// localhost audio proxy (`http://127.0.0.1:<PORT>/t/<PROXY_TOKEN>/...`).
pub(crate) fn is_own_proxy_track_url(url: &str) -> bool {
    let Some(&port) = PORT.get() else {
        return false;
    };
    let Ok(parsed) = reqwest::Url::parse(url) else {
        return false;
    };
    if parsed.scheme() != "http"
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.host_str() != Some("127.0.0.1")
        || parsed.port() != Some(port)
    {
        return false;
    }
    let Some(rest) = parsed.path().strip_prefix("/t/") else {
        return false;
    };
    let Some((tok, _)) = rest.split_once('/') else {
        return false;
    };
    ct_eq(tok.as_bytes(), PROXY_TOKEN.as_bytes())
}

fn parse_proxy_track_url_for(
    url: &str,
    expected_port: u16,
    expected_token: &str,
) -> Option<(String, String)> {
    let parsed = reqwest::Url::parse(url).ok()?;
    if parsed.scheme() != "http"
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.host_str() != Some("127.0.0.1")
        || parsed.port() != Some(expected_port)
    {
        return None;
    }
    let rest = parsed.path().strip_prefix("/t/")?;
    let mut parts = rest.split('/');
    let tok = parts.next()?;
    let source = parts.next()?;
    let hex_id = parts.next()?;
    if parts.next().is_some() || source.is_empty() || hex_id.is_empty() {
        return None;
    }
    if !ct_eq(tok.as_bytes(), expected_token.as_bytes()) {
        return None;
    }
    let id = unhex(hex_id)?;
    if id.is_empty() {
        return None;
    }
    Some((source.to_string(), id))
}

fn strip_windows_local_drive_verbatim_prefix(
    path: std::path::PathBuf,
) -> Option<std::path::PathBuf> {
    #[cfg(windows)]
    {
        let s = path.to_str()?;
        if let Some(rest) = s.strip_prefix(r"\\?\") {
            let b = rest.as_bytes();
            // Strictly allow ONLY local drive letters (`X:\...`), NEVER `\\?\UNC\...`
            // or `\\?\Volume{...}\...`.
            if b.len() >= 3
                && b[0].is_ascii_alphabetic()
                && b[1] == b':'
                && b[2] == b'\\'
                && !is_unsafe_local_path(rest)
            {
                return Some(std::path::PathBuf::from(rest));
            }
            return None;
        }
        if is_unsafe_local_path(s) {
            return None;
        }
        Some(path)
    }
    #[cfg(not(windows))]
    {
        let s = path.to_str()?;
        if is_unsafe_local_path(s) {
            return None;
        }
        Some(path)
    }
}

fn local_imported_path_in(
    imported_root: &std::path::Path,
    id: &str,
) -> Option<std::path::PathBuf> {
    if is_unsafe_local_path(id) {
        return None;
    }
    let canon = std::fs::canonicalize(imported_root)
        .ok()
        .zip(std::fs::canonicalize(id).ok())
        .filter(|(root, path)| path.starts_with(root) && path.is_file())
        .map(|(_, path)| path)?;
    strip_windows_local_drive_verbatim_prefix(canon)
}

#[cfg(test)]
pub(crate) fn local_ready_file_for_proxy_url_in(
    url: &str,
    expected_port: u16,
    expected_token: &str,
    offline_dir: Option<&std::path::Path>,
    cache_dir: Option<&std::path::Path>,
) -> Option<std::path::PathBuf> {
    local_ready_file_for_proxy_url_in_impl(url, expected_port, expected_token, offline_dir, cache_dir)
}

#[cfg(not(test))]
fn local_ready_file_for_proxy_url_in(
    url: &str,
    expected_port: u16,
    expected_token: &str,
    offline_dir: Option<&std::path::Path>,
    cache_dir: Option<&std::path::Path>,
) -> Option<std::path::PathBuf> {
    local_ready_file_for_proxy_url_in_impl(url, expected_port, expected_token, offline_dir, cache_dir)
}

fn local_ready_file_for_proxy_url_in_impl(
    url: &str,
    expected_port: u16,
    expected_token: &str,
    offline_dir: Option<&std::path::Path>,
    cache_dir: Option<&std::path::Path>,
) -> Option<std::path::PathBuf> {
    let (source, id) = parse_proxy_track_url_for(url, expected_port, expected_token)?;
    if source == "local" {
        let imported_root = offline_dir?.parent()?.join("imported");
        return local_imported_path_in(&imported_root, &id);
    }
    if let Some(dir) = offline_dir {
        if let Some(file) = offline_file_in(dir, &source, &id) {
            return Some(file);
        }
    }
    if let Some(dir) = cache_dir {
        if let Some(file) = cache_file_in(dir, &source, &id) {
            touch(&file);
            return Some(file);
        }
    }
    None
}

/// If `url` is a valid, authenticated track URL pointing at this process's own embedded
/// proxy (`is_own_proxy_track_url`) AND the file is already ready on disk (`local`,
/// `offline`, or `cache`), touches its LRU mtime (for cache hits) and returns the local
/// disk path so desktop playback can open it directly without a loopback HTTP copy.
pub(crate) fn local_ready_file_for_proxy_url(url: &str) -> Option<std::path::PathBuf> {
    if !is_own_proxy_track_url(url) {
        return None;
    }
    let port = *PORT.get()?;
    let off = OFFLINE_DIR.get().map(std::path::PathBuf::as_path);
    let cdir_owned = cache_dir();
    let cdir = cdir_owned.as_deref();
    local_ready_file_for_proxy_url_in(url, port, PROXY_TOKEN.as_str(), off, cdir)
}

pub(crate) fn parse_prefetch_max_bytes(raw: Option<&str>) -> u64 {
    raw.and_then(|s| s.trim().parse::<u64>().ok())
        .unwrap_or(PREFETCH_DEFAULT_MAX_BYTES)
        .clamp(PREFETCH_MIN_MAX_BYTES, PREFETCH_MAX_MAX_BYTES)
}

#[cfg(test)]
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

    // 7. General timeouts and transient transport drops on non-YouTube sources
    if status == Some(408)
        || had_byte0_stall
        || lower.contains("timeout")
        || lower.contains("timed out")
        || lower.contains("connection reset")
        || lower.contains("reset by peer")
        || lower.contains("early eof")
        || lower.contains("unexpected eof")
        || lower.contains("broken pipe")
        || lower.contains("connection aborted")
        || lower.contains("connection closed before message completed")
        || lower.contains("stream failed before first byte")
        || lower.contains("hls stream assembly failed")
        || lower.contains("hls aac layout assembly failed")
        || lower.contains("upstream connection failed")
        || lower.contains("error reading a body from connection")
        || lower.contains("10054")
        || lower.contains("10053")
        || lower.contains("10060")
    {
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
            || matches!(ts.as_str(), "spotify" | "catalog")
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
        || matches!(target_source, "spotify" | "catalog")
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
    let mut q = SEG0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(_, _, at)| at.elapsed() < FRESH_FOR);
    q.iter().find(|(k, _, _)| k == key).map(|(_, b, _)| b.clone())
}

fn seg0_put(key: String, data: Vec<u8>) {
    if data.is_empty() || data.len() > 2 * 1024 * 1024 {
        return;
    }
    let mut q = SEG0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _, at)| k != &key && at.elapsed() < FRESH_FOR);
    while q.len() >= 6 {
        q.pop_front();
    }
    q.push_back((key, data, Instant::now()));
}

fn chunk0_get(key: &str) -> Option<(u64, String, Vec<u8>)> {
    chunk0_get_validated(key, None)
}

fn chunk0_get_validated(key: &str, expected_url: Option<&str>) -> Option<(u64, String, Vec<u8>)> {
    let mut q = CHUNK0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(_, _, _, _, _, at)| at.elapsed() < FRESH_FOR);
    q.iter()
        .find(|(k, cached_url, _, _, _, _)| {
            k == key
                && match (expected_url, cached_url.as_deref()) {
                    (Some(exp), Some(cur)) => exp == cur,
                    _ => true,
                }
        })
        .map(|(_, _, total, ctype, b, _)| (*total, ctype.clone(), b.clone()))
}

fn chunk0_put_with_url(
    key: String,
    url: Option<String>,
    total: u64,
    ctype: String,
    data: Vec<u8>,
) {
    if data.is_empty() || data.len() > 1024 * 1024 || total == 0 {
        return;
    }
    let mut q = CHUNK0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _, _, _, _, at)| k != &key && at.elapsed() < FRESH_FOR);
    while q.len() >= 6 {
        q.pop_front();
    }
    q.push_back((key, url, total, ctype, data, Instant::now()));
}

fn chunk0_put(key: String, total: u64, ctype: String, data: Vec<u8>) {
    chunk0_put_with_url(key, None, total, ctype, data);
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
    use lofty::config::ParseOptions;
    use lofty::file::TaggedFileExt;
    use lofty::probe::Probe;
    let f = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        Probe::open(path)
            .ok()?
            .options(ParseOptions::new().read_properties(false).read_cover_art(false))
            .read()
            .ok()
    }))
    .ok()??;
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

fn is_prefetch_temp_file(name: &str) -> bool {
    if let Some((stem, ext)) = name.rsplit_once('.') {
        if ext == "prefetch" {
            return true;
        }
        if !ext.is_empty()
            && ext.bytes().all(|b| b.is_ascii_digit())
            && stem.ends_with(".prefetch")
        {
            return true;
        }
    }
    false
}

fn is_temp_cache_file(name: &str) -> bool {
    if is_prefetch_temp_file(name) {
        return true;
    }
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
                    let _ = sock.set_nodelay(true);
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

struct InflightWatchGuard<T: Clone + Send + Sync + 'static> {
    map: &'static Mutex<HashMap<String, tokio::sync::watch::Receiver<Option<T>>>>,
    key: String,
    tx: Option<tokio::sync::watch::Sender<Option<T>>>,
}

impl<T: Clone + Send + Sync + 'static> InflightWatchGuard<T> {
    fn publish(mut self, val: T) {
        self.map
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(&self.key);
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(Some(val));
        }
    }
}

impl<T: Clone + Send + Sync + 'static> Drop for InflightWatchGuard<T> {
    fn drop(&mut self) {
        if let Some(tx) = self.tx.take() {
            self.map
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .remove(&self.key);
            drop(tx);
        }
    }
}

async fn resolve_uncached(source: &str, id: &str, key: &str) -> anyhow::Result<Resolved> {
    let r = match source {
        "youtube" => {
            anyhow::ensure!(
                (6..=20).contains(&id.len())
                    && id
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'),
                "bad youtube id"
            );
            let (url, ua, _ext, loudness_db) =
                polyhrome_provider_youtube::stream_source_with_loudness(id).await?;
            let parsed =
                reqwest::Url::parse(&url).map_err(|_| anyhow::anyhow!("bad youtube stream url"))?;
            anyhow::ensure!(
                is_safe_redirect_url(&parsed)
                    && parsed
                        .host_str()
                        .is_some_and(|h| host_is(h, "googlevideo.com")),
                "blocked youtube stream host"
            );
            if let Some(ldb) = loudness_db {
                // InnerTube loudnessDb is how many dB the video sits ABOVE YouTube's target:
                // negate it to get the playback gain adjustment.
                put_loudness_gain(key.to_string(), -ldb);
            }
            Resolved {
                url,
                user_agent: Some(ua),
                referer: None,
                hls: false,
                at: Instant::now(),
            }
        }
        "spotify" | "catalog" => {
            anyhow::bail!("Catalog-only track; use the full-copy fallback");
        }
        "bandcamp" => {
            anyhow::ensure!(
                https_host(id).is_some_and(|h| host_is(&h, "bandcamp.com")),
                "bad bandcamp url"
            );
            use polyhrome_shared::Provider;
            let id2 = id.to_string();
            let s = on_local(move || async move {
                polyhrome_provider_bandcamp::BandcampProvider::new()
                    .get_stream_url(&id2)
                    .await
            })
            .await
            .ok_or_else(|| anyhow::anyhow!("Bandcamp недоступен"))??;
            let parsed = reqwest::Url::parse(&s.url)
                .map_err(|_| anyhow::anyhow!("bad bandcamp stream url"))?;
            anyhow::ensure!(
                is_safe_redirect_url(&parsed)
                    && parsed
                        .host_str()
                        .is_some_and(|h| host_is(h, "bcbits.com") || host_is(h, "bandcamp.com")),
                "blocked bandcamp stream host"
            );
            Resolved {
                url: s.url,
                user_agent: None,
                referer: None,
                hls: false,
                at: Instant::now(),
            }
        }
        "external" => {
            anyhow::ensure!(polyhrome_provider_external::id_ok(id), "bad external id");
            let s = polyhrome_provider_external::stream_source(id).await?;
            let parsed = reqwest::Url::parse(&s.url)
                .map_err(|_| anyhow::anyhow!("bad external stream url"))?;
            anyhow::ensure!(
                is_safe_redirect_url(&parsed),
                "blocked external stream host"
            );
            Resolved {
                url: s.url,
                user_agent: s.user_agent,
                referer: s.referer,
                hls: false,
                at: Instant::now(),
            }
        }
        _ => {
            anyhow::ensure!(
                https_host(id).is_some_and(|h| h == "soundcloud.com" || h == "m.soundcloud.com")
                    || (!id.is_empty()
                        && id.len() <= 20
                        && id.chars().all(|c| c.is_ascii_digit())),
                "bad soundcloud id"
            );
            let (url, hls) = polyhrome_provider_soundcloud::stream_source(id).await?;
            anyhow::ensure!(is_allowed_hls_url(&url), "blocked soundcloud stream host");
            Resolved {
                url,
                user_agent: None,
                referer: None,
                hls,
                at: Instant::now(),
            }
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
    map.insert(key.to_string(), r.clone());
    Ok(r)
}

enum SingleFlightRole<T: Clone + Send + Sync + 'static> {
    Leader(InflightWatchGuard<T>),
    Waiter(tokio::sync::watch::Receiver<Option<T>>),
}

fn enter_single_flight<T: Clone + Send + Sync + 'static>(
    map: &'static Mutex<HashMap<String, tokio::sync::watch::Receiver<Option<T>>>>,
    key: &str,
) -> SingleFlightRole<T> {
    let mut inflight = map.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(rx) = inflight.get(key) {
        SingleFlightRole::Waiter(rx.clone())
    } else {
        let (tx, rx) = tokio::sync::watch::channel(None);
        inflight.insert(key.to_string(), rx);
        SingleFlightRole::Leader(InflightWatchGuard {
            map,
            key: key.to_string(),
            tx: Some(tx),
        })
    }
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
        // Single-flight deduplication so concurrent `/t/` + `/l/` + prefetch calls
        // never duplicate upstream InnerTube / SoundCloud resolve work.
        match enter_single_flight(&RESOLVE_INFLIGHT, &key) {
            SingleFlightRole::Leader(guard) => {
                let res = resolve_uncached(source, id, &key).await;
                let wire = match &res {
                    Ok(r) => Ok(r.clone()),
                    Err(e) => Err(format_err_chain(e.as_ref())),
                };
                guard.publish(wire);
                return res;
            }
            SingleFlightRole::Waiter(mut rx) => {
                loop {
                    if let Some(val) = rx.borrow().clone() {
                        return val.map_err(|e| anyhow::anyhow!("{e}"));
                    }
                    if rx.changed().await.is_err() {
                        break;
                    }
                }
                // Leader was cancelled before publishing: check cache, else run fresh lookup.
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
        }
    }
    resolve_uncached(source, id, &key).await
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

#[cfg(test)]
fn hls_url_ok(url: &str) -> bool {
    is_allowed_hls_url(url) || is_loopback_url(url)
}

#[cfg(not(test))]
fn hls_url_ok(url: &str) -> bool {
    is_allowed_hls_url(url)
}

#[cfg(test)]
fn hls_client(url: &str) -> reqwest::Client {
    if is_loopback_url(url) {
        LOCAL_HTTP.clone()
    } else {
        hls_http()
    }
}

#[cfg(not(test))]
fn hls_client(_url: &str) -> reqwest::Client {
    hls_http()
}

enum HlsSegFetchErr {
    AuthExpired(u16),
    Failed(Option<u16>, String),
}

async fn fetch_hls_segment_with_retry(
    url: &str,
    max_bytes: usize,
) -> Result<Vec<u8>, HlsSegFetchErr> {
    let mut last_status: Option<u16> = None;
    let mut last_err = String::new();
    for attempt in 0..3u32 {
        if attempt > 0 {
            let ms = (180u64 << (attempt - 1)) + (rand::random::<u64>() % 100);
            tokio::time::sleep(Duration::from_millis(ms)).await;
        }
        let resp = match tokio::time::timeout(
            Duration::from_secs(12),
            hls_client(url).get(url).send(),
        )
        .await
        {
            Ok(Ok(r)) => r,
            Ok(Err(e)) => {
                last_status = None;
                last_err = format_err_chain(&e);
                continue;
            }
            Err(_) => {
                last_status = None;
                last_err = "HLS segment request timed out".to_string();
                continue;
            }
        };
        let sc = resp.status().as_u16();
        if matches!(sc, 403 | 410) {
            return Err(HlsSegFetchErr::AuthExpired(sc));
        }
        if !resp.status().is_success() {
            last_status = Some(sc);
            last_err = format!("HLS segment HTTP {sc}");
            if sc == 404 {
                return Err(HlsSegFetchErr::Failed(last_status, last_err));
            }
            continue;
        }
        match tokio::time::timeout(
            Duration::from_secs(20),
            read_response_bounded(resp, max_bytes),
        )
        .await
        {
            Ok(Some(bytes)) if !bytes.is_empty() => return Ok(bytes),
            Ok(Some(_)) => {
                last_status = Some(sc);
                last_err = "HLS segment body was empty".to_string();
            }
            Ok(None) => {
                last_status = None;
                last_err = "HLS segment body interrupted".to_string();
            }
            Err(_) => {
                last_status = None;
                last_err = "HLS segment body timed out".to_string();
            }
        }
    }
    Err(HlsSegFetchErr::Failed(last_status, last_err))
}

async fn refresh_hls_playlist_segments(source: &str, id: &str) -> Option<Vec<String>> {
    let r = tokio::time::timeout(Duration::from_secs(10), resolve(source, id, true))
        .await
        .ok()?
        .ok()?;
    if !r.hls || !hls_url_ok(&r.url) {
        return None;
    }
    let resp = tokio::time::timeout(
        Duration::from_secs(10),
        hls_client(&r.url).get(&r.url).send(),
    )
    .await
    .ok()?
    .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let playlist = read_response_bounded(resp, MAX_HLS_PLAYLIST_BYTES)
        .await
        .and_then(|b| String::from_utf8(b).ok())?;
    let (_init, segments) = polyhrome_provider_soundcloud::adts::playlist(&playlist, &r.url);
    let filtered: Vec<String> = segments
        .into_iter()
        .filter(|u| hls_url_ok(u))
        .take(MAX_HLS_SEGMENTS)
        .collect();
    (!filtered.is_empty()).then_some(filtered)
}

async fn aac_layout(
    playlist_url: &str,
    init: &str,
    segments: &[String],
) -> Option<std::sync::Arc<AacLayout>> {
    if let Some(l) = AAC_LAYOUTS
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(playlist_url)
        .filter(|l| l.at.elapsed() < FRESH_FOR)
    {
        return Some(l.clone());
    }
    if segments.is_empty() || segments.len() > MAX_HLS_SEGMENTS {
        return None;
    }
    if !hls_url_ok(init) || !segments.iter().all(|u| hls_url_ok(u)) {
        return None;
    }
    let init = fetch_hls_segment_with_retry(init, MAX_HLS_INIT_BYTES)
        .await
        .ok()?;
    let remux = polyhrome_provider_soundcloud::adts::Remux::new(&init)?;
    // Each segment's moof sits in its first KB: fetch with bounded concurrency and 3x
    // per-segment retry with jittered backoff so transient 5xx/packet loss doesn't fail the track.
    let head = |u: String, n: usize| async move {
        for attempt in 0..3u32 {
            if attempt > 0 {
                let ms = (140u64 << (attempt - 1)) + (rand::random::<u64>() % 80);
                tokio::time::sleep(Duration::from_millis(ms)).await;
            }
            let Ok(Ok(r)) = tokio::time::timeout(
                Duration::from_secs(10),
                hls_client(&u)
                    .get(&u)
                    .header(
                        reqwest::header::RANGE,
                        format!("bytes=0-{}", n.saturating_sub(1)),
                    )
                    .send(),
            )
            .await
            else {
                continue;
            };
            if !r.status().is_success() {
                if matches!(r.status().as_u16(), 403 | 404 | 410) {
                    return None;
                }
                continue;
            }
            if let Ok(Some(bytes)) =
                tokio::time::timeout(Duration::from_secs(10), read_response_prefix(r, n)).await
            {
                if !bytes.is_empty() {
                    return Some(bytes);
                }
            }
        }
        None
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
            len = head(u.clone(), 4 * 1024 * 1024)
                .await
                .as_deref()
                .and_then(|h| remux.segment_len(h));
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

#[allow(clippy::too_many_arguments)]
async fn serve_aac_inner<F, Fut>(
    mut sock: TcpStream,
    l: &AacLayout,
    range: Option<&str>,
    mut tee: Option<Tee>,
    head_only: bool,
    source: &str,
    orig_source: &str,
    orig_id: &str,
    mut refresh_segments: F,
) -> anyhow::Result<()>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = Option<Vec<String>>>,
{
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
    let mut cur_segments = l.segments.clone();
    let mut playlist_refreshes = 0u8;
    let mut complete = true;
    let mut last_status: Option<u16> = None;
    let mut last_err = String::new();

    for i in first..cur_segments.len() {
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
                let mut raw_opt = None;
                loop {
                    let seg_url = match cur_segments.get(i) {
                        Some(u) => u.clone(),
                        None => break,
                    };
                    match fetch_hls_segment_with_retry(&seg_url, 8 * 1024 * 1024).await {
                        Ok(raw) => {
                            raw_opt = Some(raw);
                            break;
                        }
                        Err(HlsSegFetchErr::AuthExpired(sc)) => {
                            last_status = Some(sc);
                            last_err = format!("HLS AAC segment HTTP {sc}");
                            if playlist_refreshes < 2 {
                                playlist_refreshes += 1;
                                AAC_LAYOUTS
                                    .lock()
                                    .unwrap_or_else(|p| p.into_inner())
                                    .remove(&l.playlist_url);
                                if let Some(new_segs) = refresh_segments().await {
                                    if new_segs.len() > i {
                                        cur_segments = new_segs;
                                        continue;
                                    }
                                }
                            }
                            break;
                        }
                        Err(HlsSegFetchErr::Failed(st, msg)) => {
                            last_status = st;
                            last_err = msg;
                            break;
                        }
                    }
                }
                let Some(raw) = raw_opt else {
                    complete = false;
                    break;
                };
                l.remux.segment(&raw)
            }
        };
        if adts.len() as u64 != e - s {
            complete = false; // the segment changed under us: stop rather than send garbage
            last_err = format!("HLS AAC segment {i} length mismatch");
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
    if !complete && !orig_source.is_empty() && !orig_id.is_empty() {
        let detail = if last_err.is_empty() {
            "HLS AAC stream interrupted mid-track".to_string()
        } else {
            last_err
        };
        let code = classify_error_code(source, last_status, &detail, false);
        record_proxy_err(orig_source, orig_id, code, &detail);
    }
    if let Some(t) = tee.take() {
        t.finish(complete);
    }
    Ok(())
}

async fn serve_aac(
    sock: TcpStream,
    l: &AacLayout,
    range: Option<&str>,
    tee: Option<Tee>,
    head_only: bool,
    source: &str,
    id: &str,
    orig_source: &str,
    orig_id: &str,
) -> anyhow::Result<()> {
    let src_owned = source.to_string();
    let id_owned = id.to_string();
    serve_aac_inner(
        sock,
        l,
        range,
        tee,
        head_only,
        source,
        orig_source,
        orig_id,
        move || {
            let s = src_owned.clone();
            let i = id_owned.clone();
            async move { refresh_hls_playlist_segments(&s, &i).await }
        },
    )
    .await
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

async fn substitute_inner(source: &str, id: &str) -> Option<(String, String)> {
    let key = format!("{source}:{id}");
    let is_catalog_source = matches!(source, "spotify" | "catalog");
    let mut subst_dirty = false;
    if let Some(s) = subst_get(&key) {
        let ok = tokio::time::timeout(Duration::from_secs(6), resolve(&s.0, &s.1, false))
            .await
            .ok()
            .is_some_and(|r| r.is_ok());
        if ok {
            return Some(s);
        }
        subst_remove(&key);
        subst_dirty = true;
    }
    if !is_catalog_source {
        let self_ok = tokio::time::timeout(Duration::from_secs(12), resolve(source, id, false))
            .await
            .ok()
            .is_some_and(|r| r.is_ok());
        if self_ok {
            return None;
        }
    }
    let Some((title, artist, dur)) = lookup_meta(source, id).await else {
        if subst_dirty && is_catalog_source {
            flush_subst_cache().await;
        }
        return None;
    };
    let alts = tokio::time::timeout(
        Duration::from_secs(9),
        super::import::alternatives(&title, &artist, dur, (source, id)),
    )
    .await
    .ok()
    .unwrap_or_default();
    let chosen = select_substitute_from_candidates(source, id, alts, false, |s, i| async move {
        tokio::time::timeout(Duration::from_secs(5), resolve(&s, &i, false))
            .await
            .ok()
            .is_some_and(|r| r.is_ok())
    })
    .await;
    if (chosen.is_some() || subst_dirty) && is_catalog_source {
        flush_subst_cache().await;
    }
    chosen
}

/// When the source won't give this track (SoundCloud Go+ preview only, a blocked or
/// removed video, or catalog-only Spotify/Deezer/iTunes/Yandex tracks), finds the same
/// song from another service with single-flight deduplication and bounded timeouts.
async fn substitute(source: &str, id: &str) -> Option<(String, String)> {
    let key = format!("{source}:{id}");
    match enter_single_flight(&SUBST_INFLIGHT, &key) {
        SingleFlightRole::Leader(guard) => {
            let res = substitute_inner(source, id).await;
            guard.publish(res.clone());
            return res;
        }
        SingleFlightRole::Waiter(mut rx) => {
            loop {
                if let Some(val) = rx.borrow().clone() {
                    return val;
                }
                if rx.changed().await.is_err() {
                    break;
                }
            }
        }
    }
    substitute_inner(source, id).await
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

const MAX_RPC_BODY_BYTES: usize = 8192;
const MAX_RPC_CHUNKED_WIRE_BYTES: usize = 16 * 1024;

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn is_json_content_type(ct: &str) -> bool {
    ct.split(';')
        .next()
        .unwrap_or("")
        .trim()
        .eq_ignore_ascii_case("application/json")
}

fn decode_chunked_body(raw: &[u8], max_decoded: usize) -> Result<Option<Vec<u8>>, u16> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    loop {
        let Some(rel_end) = raw[pos..].windows(2).position(|w| w == b"\r\n") else {
            return Ok(None);
        };
        let line = std::str::from_utf8(&raw[pos..pos + rel_end]).map_err(|_| 400u16)?;
        let size_hex = line.split(';').next().unwrap_or("").trim();
        if size_hex.is_empty() {
            return Err(400);
        }
        let chunk_len = usize::from_str_radix(size_hex, 16).map_err(|_| 400u16)?;
        pos += rel_end + 2;
        if chunk_len == 0 {
            if raw[pos..].len() < 2 {
                return Ok(None);
            }
            if &raw[pos..pos + 2] == b"\r\n" {
                return Ok(Some(out));
            }
            // Optional trailer headers terminated by \r\n\r\n.
            if raw[pos..].windows(4).any(|w| w == b"\r\n\r\n") {
                return Ok(Some(out));
            }
            return Ok(None);
        }
        if out.len().saturating_add(chunk_len) > max_decoded {
            return Err(413);
        }
        if raw.len().saturating_sub(pos) < chunk_len + 2 {
            return Ok(None);
        }
        if &raw[pos + chunk_len..pos + chunk_len + 2] != b"\r\n" {
            return Err(400);
        }
        out.extend_from_slice(&raw[pos..pos + chunk_len]);
        pos += chunk_len + 2;
    }
}

async fn read_rpc_body(
    sock: &mut TcpStream,
    headers: &[(String, String)],
    initial: &[u8],
) -> Result<Vec<u8>, u16> {
    let is_chunked = headers
        .iter()
        .find(|(k, _)| k == "transfer-encoding")
        .is_some_and(|(_, v)| v.to_ascii_lowercase().contains("chunked"));

    if is_chunked {
        let mut wire = Vec::with_capacity(initial.len().min(MAX_RPC_CHUNKED_WIRE_BYTES));
        if initial.len() > MAX_RPC_CHUNKED_WIRE_BYTES {
            return Err(413);
        }
        wire.extend_from_slice(initial);
        let res = tokio::time::timeout(Duration::from_secs(2), async {
            let mut tmp = [0u8; 1024];
            loop {
                match decode_chunked_body(&wire, MAX_RPC_BODY_BYTES) {
                    Ok(Some(body)) => return Ok(body),
                    Ok(None) => {}
                    Err(code) => return Err(code),
                }
                let n = sock.read(&mut tmp).await.map_err(|_| 400u16)?;
                if n == 0 {
                    return Err(400);
                }
                if wire.len().saturating_add(n) > MAX_RPC_CHUNKED_WIRE_BYTES {
                    return Err(413);
                }
                wire.extend_from_slice(&tmp[..n]);
            }
        })
        .await;
        return match res {
            Ok(inner) => inner,
            Err(_) => Err(408),
        };
    }

    let Some(cl_str) = headers
        .iter()
        .find(|(k, _)| k == "content-length")
        .map(|(_, v)| v.as_str())
    else {
        return Err(411);
    };
    let content_len = cl_str.trim().parse::<usize>().map_err(|_| 400u16)?;
    if content_len > MAX_RPC_BODY_BYTES {
        return Err(413);
    }
    let mut body = Vec::with_capacity(content_len);
    let take_initial = initial.len().min(content_len);
    body.extend_from_slice(&initial[..take_initial]);
    if body.len() < content_len {
        let res = tokio::time::timeout(Duration::from_secs(2), async {
            let mut tmp = [0u8; 1024];
            while body.len() < content_len {
                let want = (content_len - body.len()).min(tmp.len());
                let n = sock
                    .read(&mut tmp[..want])
                    .await
                    .map_err(|_| 400u16)?;
                if n == 0 {
                    return Err(400);
                }
                body.extend_from_slice(&tmp[..n]);
            }
            Ok(())
        })
        .await;
        match res {
            Ok(Ok(())) => {}
            Ok(Err(code)) => return Err(code),
            Err(_) => return Err(408),
        }
    }
    Ok(body)
}

async fn serve_rpc(
    mut sock: TcpStream,
    headers: &[(String, String)],
    initial_body: &[u8],
) -> anyhow::Result<()> {
    let token_ok = headers
        .iter()
        .find(|(k, _)| k == "x-poly-token")
        .is_some_and(|(_, v)| ct_eq(v.as_bytes(), PROXY_TOKEN.as_bytes()));
    if !token_ok {
        sock.write_all(
            b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        )
        .await?;
        return Ok(());
    }
    let ct_ok = headers
        .iter()
        .find(|(k, _)| k == "content-type")
        .is_some_and(|(_, v)| is_json_content_type(v));
    if !ct_ok {
        sock.write_all(
            b"HTTP/1.1 415 Unsupported Media Type\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        )
        .await?;
        return Ok(());
    }
    let body = match read_rpc_body(&mut sock, headers, initial_body).await {
        Ok(b) => b,
        Err(413) => {
            sock.write_all(
                b"HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        Err(411) => {
            sock.write_all(
                b"HTTP/1.1 411 Length Required\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        Err(408) => {
            sock.write_all(
                b"HTTP/1.1 408 Request Timeout\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        Err(_) => {
            sock.write_all(
                b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
    };
    let Ok(req) = crate::discord_rpc::RpcUpdate::from_json_bytes(&body) else {
        sock.write_all(
            b"HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: 12\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{\"ok\":false}",
        )
        .await?;
        return Ok(());
    };
    crate::discord_rpc::update(req);
    sock.write_all(
        b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{\"ok\":true}",
    )
    .await?;
    Ok(())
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
    let headers: Vec<(String, String)> = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_string()))
        .collect();
    let Ok(local_addr) = sock.local_addr() else {
        sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await?;
        return Ok(());
    };
    let host_headers: Vec<&str> = headers
        .iter()
        .filter(|(k, _)| k == "host")
        .map(|(_, v)| v.as_str())
        .collect();
    let host_ok = host_headers.len() == 1 && is_allowed_proxy_host(host_headers[0], local_addr.port());
    if !host_ok {
        sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await?;
        return Ok(());
    }
    // Reject browser cross-origin / fetch-metadata requests (native Flutter/ExoPlayer/Rust
    // clients never send `Origin`, `Sec-Fetch-Site`, or a non-loopback `Referer`).
    let has_browser_origin = headers.iter().any(|(k, v)| {
        (k == "origin" || k == "sec-fetch-site") && !v.trim().is_empty()
    });
    let has_non_loopback_referer = headers
        .iter()
        .filter(|(k, _)| k == "referer")
        .any(|(_, v)| {
            let trimmed = v.trim();
            if trimmed.is_empty() {
                return false;
            }
            let Ok(u) = reqwest::Url::parse(trimmed) else {
                return true;
            };
            if u.scheme() != "http" || u.port() != Some(local_addr.port()) {
                return true;
            }
            !matches!(
                u.host_str().map(|h| h.to_ascii_lowercase()).as_deref(),
                Some("127.0.0.1" | "localhost" | "[::1]")
            )
        });
    if has_browser_origin || has_non_loopback_referer {
        sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await?;
        return Ok(());
    }
    let raw_route_path = path.split('?').next().unwrap_or(&path);
    if raw_route_path == "/rpc" {
        if method != "POST" {
            sock.write_all(
                b"HTTP/1.1 405 Method Not Allowed\r\nAllow: POST\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        return serve_rpc(sock, &headers, &buf[hdr_end + 4..]).await;
    }
    if let Some(tok) = raw_route_path.strip_prefix("/net-reset/") {
        if method != "POST" {
            sock.write_all(
                b"HTTP/1.1 405 Method Not Allowed\r\nAllow: POST\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        if tok.is_empty() || tok.contains('/') || !ct_eq(tok.as_bytes(), PROXY_TOKEN.as_bytes()) {
            sock.write_all(
                b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        reset_network_pools();
        sock.write_all(
            b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        )
        .await?;
        return Ok(());
    }
    if method != "GET" && method != "HEAD" {
        sock.write_all(
            b"HTTP/1.1 405 Method Not Allowed\r\nAllow: GET, HEAD\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        .await?;
        return Ok(());
    }
    let head_only = method == "HEAD";
    let range = headers.iter().find(|(k, _)| k == "range").map(|(_, v)| v.clone());
    let no_cache = headers.iter().any(|(k, _)| k == "x-poly-nocache");
    let prewarm_val = headers
        .iter()
        .find(|(k, _)| k == "x-poly-prewarm")
        .map(|(_, v)| v.trim().to_ascii_lowercase());
    let max_bytes_hdr = headers
        .iter()
        .find(|(k, _)| k == "x-poly-max-bytes")
        .map(|(_, v)| v.clone());

    let (clean_path, meta_hint) = parse_path_and_meta_query(&path);
    let parts: Vec<&str> = clean_path.trim_start_matches('/').split('/').collect();
    let route = parts.first().copied().unwrap_or("");
    if route == "c" {
        if head_only {
            sock.write_all(
                b"HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        let Some(&tok) = parts.get(1) else {
            sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        };
        if !ct_eq(tok.as_bytes(), PROXY_TOKEN.as_bytes()) {
            sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        }
        if parts.len() == 2 {
            let keep_key = parse_keep_key_query(&path);
            cancel_idle_prefetches(None, keep_key.as_deref());
        } else if parts.len() == 4 {
            let (Some(target_src), Some(target_id)) = (parts.get(2), parts.get(3).and_then(|h| unhex(h))) else {
                sock.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                    .await?;
                return Ok(());
            };
            let target_key = format!("{target_src}:{target_id}");
            cancel_idle_prefetches(Some(&target_key), None);
        } else {
            sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        }
        sock.write_all(
            b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        )
        .await?;
        return Ok(());
    }
    if route == "p" {
        let Some(&tok) = parts.get(1) else {
            sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        };
        if !ct_eq(tok.as_bytes(), PROXY_TOKEN.as_bytes()) {
            sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await?;
            return Ok(());
        }
        let deck = parts
            .get(2)
            .and_then(|s| s.parse::<i32>().ok())
            .unwrap_or(0);
        let (downloaded_bytes, total_bytes, active) = crate::win_audio_imp::download_progress(deck);
        let body = format!(
            "{{\"downloaded_bytes\":{downloaded_bytes},\"total_bytes\":{total_bytes},\"active\":{active}}}"
        );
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
        return Ok(());
    }
    let (Some(&tok), Some(source), Some(id)) = (parts.get(1), parts.get(2), parts.get(3).and_then(|h| unhex(h))) else {
        sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    };
    if !ct_eq(tok.as_bytes(), PROXY_TOKEN.as_bytes()) {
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
            || matches!(ts.as_str(), "spotify" | "catalog")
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
    if let Some(prewarm_mode) = prewarm_val {
        if head_only {
            sock.write_all(
                b"HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            )
            .await?;
            return Ok(());
        }
        if prewarm_mode == "full" {
            let max_bytes = parse_prefetch_max_bytes(max_bytes_hdr.as_deref());
            let outcome = prefetch_track_full(&source, &id, max_bytes).await;
            let gain_hdr = outcome
                .gain_db
                .map(|g| format!("X-Poly-Gain-Db: {g:.3}\r\n"))
                .unwrap_or_default();
            let (status_line, mode_tag) = match outcome.status {
                PrefetchStatus::Hit => ("204 No Content", "hit"),
                PrefetchStatus::Disk => ("204 No Content", "disk"),
                PrefetchStatus::Head => ("204 No Content", "head"),
                PrefetchStatus::Cancelled => ("409 Conflict", "cancelled"),
                PrefetchStatus::Failed => ("503 Service Unavailable", "failed"),
            };
            let resp = format!(
                "HTTP/1.1 {status_line}\r\nX-Poly-Prefetch: {mode_tag}\r\n{gain_hdr}Cache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            );
            sock.write_all(resp.as_bytes()).await?;
            return Ok(());
        }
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
    // Live tail-reading handoff: if this track is already being prefetched to disk,
    // stream directly from its `.prefetch.<seq>` file (0ms wait, zero duplicate upstream!).
    let track_key = format!("{source}:{id}");
    if let Some(state) = get_inflight_prefetch(&track_key) {
        if state.started.load(std::sync::atomic::Ordering::Acquire) {
            if let Some(guard) = state.try_attach_reader() {
                match serve_from_prefetch(
                    sock,
                    &state,
                    guard,
                    &source,
                    &id,
                    range.as_deref(),
                    head_only,
                )
                .await
                {
                    PrefetchServeResult::Served(res) => return res,
                    PrefetchServeResult::Fallback(returned_sock) => {
                        sock = returned_sock;
                        if let Some(file) = cache_file(&source, &id) {
                            touch(&file);
                            return serve_file(sock, &file, range.as_deref(), head_only).await;
                        }
                    }
                }
            } else if let Some(file) = cache_file(&source, &id) {
                touch(&file);
                return serve_file(sock, &file, range.as_deref(), head_only).await;
            }
        } else {
            // Queued behind another prefetch on PREFETCH_SEM: cancel idle queued entry so
            // active playback starts immediately without waiting on the semaphore.
            state.try_cancel_if_idle();
        }
    }
    // Only a GET request for the whole file from byte 0 can fill the cache.
    let whole = !head_only && range.as_deref().is_none_or(|r| r.trim() == "bytes=0-");
    let tee = if whole && !no_cache { Tee::open(&source, &id) } else { None };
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

async fn write_http_chunk(sock: &mut TcpStream, data: &[u8]) -> std::io::Result<()> {
    if data.is_empty() {
        return Ok(());
    }
    let hdr = format!("{:x}\r\n", data.len());
    sock.write_all(hdr.as_bytes()).await?;
    sock.write_all(data).await?;
    sock.write_all(b"\r\n").await
}

/// Progressive HLS MP3 streamer: fetches segment 0 alone first (full link bandwidth ->
/// first audio byte in < 1-2s even at 30 KB/s!), emits HTTP headers immediately using
/// `Transfer-Encoding: chunked`, and streams each subsequent segment with 3x jittered
/// retries + 403/410 playlist refresh. Only emits terminating `0\r\n\r\n` and commits
/// repaired Xing bytes to `HLS_MP3_CACHE` + `Tee` when 100% of segments arrive cleanly.
#[allow(clippy::too_many_arguments)]
async fn serve_hls_mp3_progressive(
    mut sock: TcpStream,
    playlist_url: &str,
    segments: &[String],
    source: &str,
    id: &str,
    orig_source: &str,
    orig_id: &str,
    mut tee: Option<Tee>,
    head_only: bool,
) -> Result<(), (TcpStream, Option<Tee>, Option<u16>, String)> {
    if segments.is_empty() || segments.len() > MAX_HLS_SEGMENTS {
        return Err((
            sock,
            tee,
            None,
            "HLS MP3 playlist has no valid segments".to_string(),
        ));
    }

    let mut cur_segments = segments.to_vec();
    let mut playlist_refreshes = 0u8;
    let mut head_sent = false;
    let mut cache_buf: Vec<u8> = Vec::new();
    let mut skip_persist = false;
    let mut last_status: Option<u16> = None;
    let mut last_err = String::new();
    let mut complete = true;

    for i in 0..cur_segments.len() {
        let seg_bytes = loop {
            let Some(seg_url) = cur_segments.get(i).cloned() else {
                break None;
            };
            match fetch_hls_segment_with_retry(&seg_url, 4 * 1024 * 1024).await {
                Ok(b) => break Some(b),
                Err(HlsSegFetchErr::AuthExpired(sc)) => {
                    last_status = Some(sc);
                    last_err = format!("HLS MP3 segment HTTP {sc}");
                    if playlist_refreshes < 2 {
                        playlist_refreshes += 1;
                        if let Some(new_segs) = refresh_hls_playlist_segments(source, id).await {
                            if new_segs.len() > i {
                                cur_segments = new_segs;
                                continue;
                            }
                        }
                    }
                    break None;
                }
                Err(HlsSegFetchErr::Failed(st, msg)) => {
                    last_status = st;
                    last_err = msg;
                    break None;
                }
            }
        };

        let Some(raw_seg) = seg_bytes else {
            complete = false;
            break;
        };
        let stripped = strip_leading_id3(&raw_seg);
        if stripped.is_empty() {
            continue;
        }

        if !head_sent {
            let headers = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
            if sock.write_all(headers.as_bytes()).await.is_err() {
                return Ok(());
            }
            head_sent = true;
            clear_proxy_err(orig_source, orig_id);
            if head_only {
                return Ok(());
            }
        }

        if write_http_chunk(&mut sock, stripped).await.is_err() {
            // Client closed (seek / stop): drop Tee without persisting.
            return Ok(());
        }

        if !skip_persist {
            if cache_buf.len().saturating_add(stripped.len()) > MAX_HLS_MP3_ASSEMBLE_BYTES {
                skip_persist = true;
                cache_buf.clear();
                cache_buf.shrink_to_fit();
            } else {
                cache_buf.extend_from_slice(stripped);
            }
        }
    }

    if !head_sent {
        return Err((
            sock,
            tee,
            last_status,
            if last_err.is_empty() {
                "HLS stream assembly failed".to_string()
            } else {
                last_err
            },
        ));
    }

    if complete {
        let _ = sock.write_all(b"0\r\n\r\n").await;
        if !skip_persist && !cache_buf.is_empty() {
            let clean = std::sync::Arc::new(repair_hls_mp3_bytes(&cache_buf));
            if let Some(mut t) = tee.take() {
                t.write(&clean);
                t.finish(true);
            }
            let mut cache = HLS_MP3_CACHE.lock().unwrap_or_else(|p| p.into_inner());
            cache.retain(|(k, _, at)| k != playlist_url && at.elapsed() < FRESH_FOR);
            let mut total_bytes: usize = cache.iter().map(|(_, v, _)| v.len()).sum();
            while cache.len() >= MAX_HLS_MP3_ITEMS
                || (total_bytes + clean.len() > MAX_HLS_MP3_BYTES && !cache.is_empty())
            {
                if let Some((_, old, _)) = cache.pop_front() {
                    total_bytes = total_bytes.saturating_sub(old.len());
                }
            }
            cache.push_back((playlist_url.to_string(), clean, Instant::now()));
        } else if let Some(t) = tee.take() {
            t.finish(false);
        }
    } else {
        // Truncated mid-track: NEVER emit `0\r\n\r\n` and NEVER persist partial track to cache!
        let detail = if last_err.is_empty() {
            "HLS MP3 stream interrupted mid-track".to_string()
        } else {
            last_err
        };
        let code = classify_error_code(source, last_status, &detail, false);
        record_proxy_err(orig_source, orig_id, code, &detail);
        if let Some(t) = tee.take() {
            t.finish(false);
        }
    }
    Ok(())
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
        let mut r = match resolve(source, id, attempt > 0).await {
            Ok(r) => r,
            Err(e) => {
                let msg = format_err_chain(e.as_ref());
                let code = classify_error_code(source, None, &msg, false);
                let (st_code, st_reason) = http_status_for_error_code(code);
                write_proxy_error(&mut sock, st_code, st_reason, orig_source, orig_id, code, &msg)
                    .await?;
                return Ok(());
            }
        };
        #[cfg(test)]
        let client = if is_loopback_url(&r.url) {
            LOCAL_HTTP.clone()
        } else {
            http()
        };
        #[cfg(not(test))]
        let client = {
            if !reqwest::Url::parse(&r.url).is_ok_and(|u| is_safe_redirect_url(&u)) {
                write_proxy_error(
                    &mut sock,
                    502,
                    "Bad Gateway",
                    orig_source,
                    orig_id,
                    "source_down",
                    "blocked upstream stream url",
                )
                .await?;
                return Ok(());
            }
            http()
        };
        if r.hls {
            if !hls_url_ok(&r.url) {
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
            let mut playlist_status: Option<u16> = None;
            let mut playlist_err = String::new();
            let playlist = match hls_client(&r.url).get(&r.url).send().await {
                Ok(resp) if resp.status().is_success() => {
                    read_response_bounded(resp, MAX_HLS_PLAYLIST_BYTES)
                        .await
                        .and_then(|b| String::from_utf8(b).ok())
                        .unwrap_or_default()
                }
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
                .filter(|u| hls_url_ok(u))
                .take(MAX_HLS_SEGMENTS)
                .collect();
            // AAC in fragmented MP4 (most SoundCloud tracks since late 2026): rewritten
            // as one ADTS stream, a whole segment at a time.
            if let Some(init) = init.filter(|u| hls_url_ok(u)) {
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
                    write_proxy_error(
                        &mut sock,
                        st_code,
                        st_reason,
                        orig_source,
                        orig_id,
                        code,
                        &last_err,
                    )
                    .await?;
                    return Ok(());
                };
                clear_proxy_err(orig_source, orig_id);
                return serve_aac(
                    sock,
                    &layout,
                    range,
                    tee,
                    head_only,
                    source,
                    id,
                    orig_source,
                    orig_id,
                )
                .await;
            }
            // Fast path: already assembled HLS MP3 in RAM cache (supports instant Range seek).
            let cached_mp3 = {
                HLS_MP3_CACHE
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .iter()
                    .find(|(k, _, at)| k == &r.url && at.elapsed() < FRESH_FOR)
                    .map(|(_, v, _)| v.clone())
            };
            if let Some(cached_mp3) = cached_mp3 {
                if let Some(mut t) = tee.take() {
                    t.write(&cached_mp3);
                    t.finish(true);
                }
                clear_proxy_err(orig_source, orig_id);
                return serve_bytes(sock, &cached_mp3, "audio/mpeg", range, head_only).await;
            }
            // Mid-file Range seek on uncached HLS MP3 needs full assembly; byte-0 / full GET
            // streams progressively so first audio byte arrives immediately even at 30 KB/s!
            let wants_mid_range = range
                .map(str::trim)
                .is_some_and(|rg| !rg.is_empty() && rg != "bytes=0-");
            if !wants_mid_range {
                match serve_hls_mp3_progressive(
                    sock,
                    &r.url,
                    &segments,
                    source,
                    id,
                    orig_source,
                    orig_id,
                    tee.take(),
                    head_only,
                )
                .await
                {
                    Ok(()) => return Ok(()),
                    Err((returned_sock, returned_tee, err_st, err_msg)) => {
                        sock = returned_sock;
                        tee = returned_tee;
                        last_status = err_st.or(playlist_status);
                        last_err = if err_msg.is_empty() {
                            playlist_err
                        } else {
                            err_msg
                        };
                        if attempt == 0 {
                            continue;
                        }
                        let code = classify_error_code(source, last_status, &last_err, false);
                        let (st_code, st_reason) = http_status_for_error_code(code);
                        write_proxy_error(
                            &mut sock,
                            st_code,
                            st_reason,
                            orig_source,
                            orig_id,
                            code,
                            &last_err,
                        )
                        .await?;
                        return Ok(());
                    }
                }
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
            write_proxy_error(
                &mut sock,
                st_code,
                st_reason,
                orig_source,
                orig_id,
                code,
                &last_err,
            )
            .await?;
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
                write_proxy_error(
                    &mut sock,
                    st_code,
                    st_reason,
                    orig_source,
                    orig_id,
                    code,
                    &last_err,
                )
                .await?;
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
            write_proxy_error(
                &mut sock,
                st_code,
                st_reason,
                orig_source,
                orig_id,
                code,
                &detail,
            )
            .await?;
            return Ok(());
        }
        clear_proxy_err(orig_source, orig_id);
        // If the player requested a mid-file byte range (seek) and upstream ignored Range
        // by replying 200 OK from byte 0, synthesize 206 Partial Content and discard the
        // leading bytes so ExoPlayer lands at the seek target instead of snapping to 0:00.
        let mut skip_bytes = 0u64;
        let mut limit_bytes: Option<u64> = None;
        let mut synth_206 = false;
        let mut chunked_out = false;
        let mut orig_start = 0u64;
        let mut expected_send: Option<u64> = None;
        let mut orig_total: Option<u64> = None;
        let mut headers = String::new();
        let up_cl = up.content_length();
        let parsed_cr = up
            .headers()
            .get("content-range")
            .and_then(|v| v.to_str().ok())
            .and_then(parse_content_range);

        if sc == 200 {
            if let (Some(rg), Some(total)) = (range, up_cl) {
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
                        orig_start = from;
                        expected_send = Some(count);
                        orig_total = Some(total);
                        synth_206 = true;
                        tee = None;
                    }
                }
            }
        }
        if !synth_206 {
            if sc == 200 && up_cl.is_none() {
                // Unknown-length upstream: use HTTP/1.1 chunked framing and ONLY emit the
                // terminating `0\r\n\r\n` after clean upstream EOF so a mid-body TCP drop
                // is NEVER mistaken by ExoPlayer or desktop downloaders for clean EOF!
                let ctype = up
                    .headers()
                    .get("content-type")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("audio/mpeg");
                headers = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: {ctype}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                );
                chunked_out = true;
            } else {
                headers = format!(
                    "HTTP/1.1 {} {}\r\n",
                    sc,
                    status.canonical_reason().unwrap_or("")
                );
                for name in ["content-type", "content-length", "content-range"] {
                    if let Some(v) = up.headers().get(name).and_then(|v| v.to_str().ok()) {
                        headers.push_str(&format!("{name}: {v}\r\n"));
                    }
                }
                headers.push_str("Accept-Ranges: bytes\r\nConnection: close\r\n\r\n");
                if sc == 206 {
                    if let Some((cs, ce, ct)) = parsed_cr {
                        orig_start = cs;
                        expected_send = Some(ce.saturating_sub(cs).saturating_add(1));
                        orig_total = Some(ct);
                    } else {
                        expected_send = up_cl;
                    }
                } else if sc == 200 {
                    expected_send = up_cl;
                    orig_total = up_cl;
                }
            }
        }
        sock.write_all(headers.as_bytes()).await?;
        if head_only {
            return Ok(());
        }
        // Whole file expected: 200 + Content-Length, or 206 for "bytes 0-…/total".
        let expect = if synth_206 {
            None
        } else {
            match sc {
                200 => up_cl,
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
        let mut clean_eof = false;
        let mut mid_retries = 0u32;
        const MAX_MID_RETRIES: u32 = 3;
        const MID_BACKOFF_MS: [u64; 3] = [220, 600, 1400];
        let mut body = up.bytes_stream();
        let mut mid_err_status: Option<u16> = None;
        let mut mid_err_detail = String::new();

        'stream_loop: loop {
            let needs_resume;
            loop {
                match tokio::time::timeout(Duration::from_secs(20), body.next()).await {
                    Ok(Some(Ok(chunk))) => {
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
                                clean_eof = true;
                                break 'stream_loop;
                            }
                            if (slice.len() as u64) > rem {
                                slice = &slice[..rem as usize];
                            }
                        }
                        if !slice.is_empty() {
                            let write_res = if chunked_out {
                                write_http_chunk(&mut sock, slice).await
                            } else {
                                sock.write_all(slice).await
                            };
                            if write_res.is_err() {
                                return Ok(()); // the player closed the connection (seek / stop)
                            }
                            sent = sent.saturating_add(slice.len() as u64);
                            if let Some(t) = tee.as_mut() {
                                t.write(slice);
                            }
                            got = got.saturating_add(slice.len() as u64);
                        }
                        if expected_send.is_some_and(|exp| sent >= exp) {
                            clean_eof = true;
                            break 'stream_loop;
                        }
                    }
                    Ok(Some(Err(e))) => {
                        mid_err_status = None;
                        mid_err_detail = format_err_chain(&e);
                        needs_resume = true;
                        break;
                    }
                    Ok(None) => {
                        if expected_send.is_none_or(|exp| sent >= exp) {
                            clean_eof = true;
                            break 'stream_loop;
                        }
                        mid_err_status = None;
                        mid_err_detail = format!(
                            "upstream premature EOF at {sent}/{} bytes",
                            expected_send.unwrap_or(0)
                        );
                        needs_resume = true;
                        break;
                    }
                    Err(_) => {
                        mid_err_status = None;
                        mid_err_detail = "upstream body chunk timed out".to_string();
                        needs_resume = true;
                        break;
                    }
                }
            }

            if !needs_resume || mid_retries >= MAX_MID_RETRIES {
                break;
            }

            // Mid-stream Range-resume loop (`Range: bytes=<resume_pos>-`), preserving `Tee`!
            let resume_pos = orig_start.saturating_add(sent);
            let mut resumed_stream = None;
            while mid_retries < MAX_MID_RETRIES {
                let idx = mid_retries as usize;
                mid_retries += 1;
                let base_ms = MID_BACKOFF_MS[idx.min(MID_BACKOFF_MS.len() - 1)];
                let jitter = rand::random::<u64>() % 120;
                tokio::time::sleep(Duration::from_millis(base_ms + jitter)).await;

                #[cfg(test)]
                let r_client = if is_loopback_url(&r.url) {
                    LOCAL_HTTP.clone()
                } else {
                    http()
                };
                #[cfg(not(test))]
                let r_client = {
                    if !reqwest::Url::parse(&r.url).is_ok_and(|u| is_safe_redirect_url(&u)) {
                        break;
                    }
                    http()
                };

                let range_hdr = if let Some(exp) = expected_send {
                    let end_byte = orig_start.saturating_add(exp).saturating_sub(1);
                    format!("bytes={resume_pos}-{end_byte}")
                } else {
                    format!("bytes={resume_pos}-")
                };
                let mut rreq = r_client
                    .get(&r.url)
                    .header(reqwest::header::RANGE, range_hdr);
                if let Some(ua) = &r.user_agent {
                    rreq = rreq.header(reqwest::header::USER_AGENT, ua);
                }
                if let Some(ref_hdr) = &r.referer {
                    rreq = rreq.header(reqwest::header::REFERER, ref_hdr);
                }
                let next_up = match tokio::time::timeout(Duration::from_secs(12), rreq.send()).await
                {
                    Ok(Ok(u)) => u,
                    Ok(Err(e)) => {
                        mid_err_status = None;
                        mid_err_detail = format_err_chain(&e);
                        if let Ok(fresh) = resolve(source, id, true).await {
                            if !fresh.hls {
                                r = fresh;
                            }
                        }
                        continue;
                    }
                    Err(_) => {
                        mid_err_status = None;
                        mid_err_detail = "upstream resume request timed out".to_string();
                        continue;
                    }
                };
                let nsc = next_up.status().as_u16();
                if matches!(nsc, 403 | 410 | 429) || next_up.status().is_server_error() {
                    mid_err_status = Some(nsc);
                    mid_err_detail = format!("upstream resume HTTP {nsc}");
                    if let Ok(fresh) = resolve(source, id, true).await {
                        if !fresh.hls {
                            r = fresh;
                        }
                    }
                    continue;
                }
                let cr_ok = nsc == 206
                    && next_up
                        .headers()
                        .get("content-range")
                        .and_then(|v| v.to_str().ok())
                        .and_then(parse_content_range)
                        .is_some_and(|(cs, _, ct)| {
                            cs == resume_pos && orig_total.is_none_or(|t| t == ct)
                        });
                if !cr_ok {
                    mid_err_status = Some(nsc);
                    mid_err_detail =
                        format!("upstream resume rejected Range (HTTP {nsc} at {resume_pos})");
                    break;
                }
                skip_bytes = 0;
                resumed_stream = Some(next_up.bytes_stream());
                break;
            }
            if let Some(next_body) = resumed_stream {
                body = next_body;
            } else {
                break;
            }
        }

        if chunked_out && clean_eof {
            let _ = sock.write_all(b"0\r\n\r\n").await;
        }
        if !clean_eof {
            let detail = if mid_err_detail.is_empty() {
                "upstream stream dropped mid-body".to_string()
            } else {
                mid_err_detail
            };
            let code = classify_error_code(source, mid_err_status, &detail, false);
            record_proxy_err(orig_source, orig_id, code, &detail);
        }
        if let Some(t) = tee.take() {
            t.finish(clean_eof && expect.is_some_and(|n| n == got && n > 0));
        }
        return Ok(());
    }
    let code = classify_error_code(source, last_status, &last_err, false);
    let (st_code, st_reason) = http_status_for_error_code(code);
    write_proxy_error(
        &mut sock,
        st_code,
        st_reason,
        orig_source,
        orig_id,
        code,
        &last_err,
    )
    .await?;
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
    if offline_file(source, id).is_some() {
        return loudness_gain_for(source, id).await;
    }
    if let Some(file) = cache_file(source, id) {
        touch(&file);
        return loudness_gain_for(source, id).await;
    }
    let (eff_s, eff_i) = substitute(source, id).await.unwrap_or_else(|| (source.to_string(), id.to_string()));
    let eff_key = format!("{eff_s}:{eff_i}");
    let Ok(r) = resolve(&eff_s, &eff_i, false).await else {
        return None;
    };
    if eff_s == "youtube" {
        if chunk0_get(&eff_key).is_none() {
            let mut req = http().get(&r.url).header(reqwest::header::RANGE, "bytes=0-1048575");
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
                            if let Ok(Some(bytes)) = tokio::time::timeout(
                                Duration::from_secs(6),
                                read_response_bounded(up, 1024 * 1024),
                            )
                            .await
                            {
                                if !bytes.is_empty() {
                                    chunk0_put_with_url(
                                        eff_key.clone(),
                                        Some(r.url.clone()),
                                        total,
                                        ctype,
                                        bytes,
                                    );
                                }
                            }
                        }
                    }
                }
            }
        }
    } else if r.hls && is_allowed_hls_url(&r.url) {
        if let Ok(Ok(resp)) = tokio::time::timeout(Duration::from_secs(5), hls_http().get(&r.url).send()).await {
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
                                if let Ok(Ok(seg_resp)) = tokio::time::timeout(Duration::from_secs(5), hls_http().get(&layout.segments[0]).send()).await {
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PrefetchStatus {
    Hit,
    Disk,
    Head,
    Cancelled,
    Failed,
}

struct PrefetchOutcome {
    status: PrefetchStatus,
    gain_db: Option<f64>,
}

enum PrefetchServeResult {
    Served(anyhow::Result<()>),
    Fallback(TcpStream),
}

enum YtPrefetchOutcome {
    Done,
    HeadFallback,
    Cancelled,
    Byte0Failed,
    Failed,
}

struct PrefetchState {
    key: String,
    temp_path: std::path::PathBuf,
    final_path: std::path::PathBuf,
    written: std::sync::atomic::AtomicU64,
    total: std::sync::atomic::AtomicU64,
    ctype: Mutex<Option<String>>,
    started: std::sync::atomic::AtomicBool,
    done: std::sync::atomic::AtomicBool,
    failed: std::sync::atomic::AtomicBool,
    cancelled: std::sync::atomic::AtomicBool,
    head_fallback: std::sync::atomic::AtomicBool,
    already_cached: std::sync::atomic::AtomicBool,
    skip_persist: std::sync::atomic::AtomicBool,
    pending_finalize: std::sync::atomic::AtomicBool,
    finalized: std::sync::atomic::AtomicBool,
    writer_closed: std::sync::atomic::AtomicBool,
    active_readers: std::sync::atomic::AtomicUsize,
    lifecycle_lock: Mutex<()>,
    notify: tokio::sync::Notify,
    cancel_notify: tokio::sync::Notify,
}

struct PrefetchReaderGuard {
    state: std::sync::Arc<PrefetchState>,
}

impl Drop for PrefetchReaderGuard {
    fn drop(&mut self) {
        self.state.release_reader();
    }
}

struct TailFile {
    file: Option<tokio::fs::File>,
    _guard: PrefetchReaderGuard,
}

impl Drop for TailFile {
    fn drop(&mut self) {
        // Drop OS read handle strictly BEFORE `_guard` drops and decrements `active_readers`.
        self.file = None;
    }
}

struct PrefetchWriterGuard {
    state: std::sync::Arc<PrefetchState>,
    finished: bool,
}

impl PrefetchWriterGuard {
    fn new(state: std::sync::Arc<PrefetchState>) -> Self {
        Self {
            state,
            finished: false,
        }
    }

    fn finish(mut self, complete: bool) {
        self.finished = true;
        self.state.finish_writer(complete);
    }
}

impl Drop for PrefetchWriterGuard {
    fn drop(&mut self) {
        if !self.finished {
            self.state.finish_writer(false);
        }
    }
}

impl PrefetchState {
    fn new(key: String, temp_path: std::path::PathBuf, final_path: std::path::PathBuf) -> std::sync::Arc<Self> {
        std::sync::Arc::new(Self {
            key,
            temp_path,
            final_path,
            written: std::sync::atomic::AtomicU64::new(0),
            total: std::sync::atomic::AtomicU64::new(0),
            ctype: Mutex::new(None),
            started: std::sync::atomic::AtomicBool::new(false),
            done: std::sync::atomic::AtomicBool::new(false),
            failed: std::sync::atomic::AtomicBool::new(false),
            cancelled: std::sync::atomic::AtomicBool::new(false),
            head_fallback: std::sync::atomic::AtomicBool::new(false),
            already_cached: std::sync::atomic::AtomicBool::new(false),
            skip_persist: std::sync::atomic::AtomicBool::new(false),
            pending_finalize: std::sync::atomic::AtomicBool::new(false),
            finalized: std::sync::atomic::AtomicBool::new(false),
            writer_closed: std::sync::atomic::AtomicBool::new(false),
            active_readers: std::sync::atomic::AtomicUsize::new(0),
            lifecycle_lock: Mutex::new(()),
            notify: tokio::sync::Notify::new(),
            cancel_notify: tokio::sync::Notify::new(),
        })
    }

    fn is_cancelled(&self) -> bool {
        self.cancelled.load(std::sync::atomic::Ordering::Acquire)
    }

    fn set_ctype(&self, ct: String) {
        *self.ctype.lock().unwrap_or_else(|p| p.into_inner()) = Some(ct);
    }

    fn get_ctype(&self) -> Option<String> {
        self.ctype.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    async fn wait_cancelled(&self) {
        loop {
            let notified = self.cancel_notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.is_cancelled() {
                return;
            }
            notified.await;
        }
    }

    async fn wait_until_writer_done(&self) {
        loop {
            let notified = self.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.writer_closed.load(std::sync::atomic::Ordering::Acquire)
                || self.finalized.load(std::sync::atomic::Ordering::Acquire)
            {
                return;
            }
            notified.await;
        }
    }

    /// Atomically attaches a tail-reader if this prefetch is alive (not finalized,
    /// failed, cancelled, or fallen back to head-only).
    fn try_attach_reader(self: &std::sync::Arc<Self>) -> Option<PrefetchReaderGuard> {
        let _g = self.lifecycle_lock.lock().unwrap_or_else(|p| p.into_inner());
        if self.finalized.load(std::sync::atomic::Ordering::Acquire)
            || self.failed.load(std::sync::atomic::Ordering::Acquire)
            || self.cancelled.load(std::sync::atomic::Ordering::Acquire)
            || self.head_fallback.load(std::sync::atomic::Ordering::Acquire)
            || self.already_cached.load(std::sync::atomic::Ordering::Acquire)
        {
            return None;
        }
        self.active_readers
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        Some(PrefetchReaderGuard {
            state: std::sync::Arc::clone(self),
        })
    }

    /// Cancels this prefetch ONLY if no `serve()` tail-reader is actively reading it
    /// and it has not already finished.
    fn try_cancel_if_idle(&self) -> bool {
        let _g = self.lifecycle_lock.lock().unwrap_or_else(|p| p.into_inner());
        if self.active_readers.load(std::sync::atomic::Ordering::Acquire) > 0
            || self.done.load(std::sync::atomic::Ordering::Acquire)
            || self.finalized.load(std::sync::atomic::Ordering::Acquire)
        {
            return false;
        }
        self.cancelled
            .store(true, std::sync::atomic::Ordering::Release);
        self.cancel_notify.notify_waiters();
        self.notify.notify_waiters();
        true
    }

    fn mark_skip_persist(&self) {
        let _g = self.lifecycle_lock.lock().unwrap_or_else(|p| p.into_inner());
        self.skip_persist
            .store(true, std::sync::atomic::Ordering::Release);
        self.pending_finalize
            .store(false, std::sync::atomic::Ordering::Release);
    }

    /// Atomically aborts an unknown-length oversize stream to `head_fallback` ONLY if
    /// no tail-reader is currently attached and the prefetch has not already finished.
    fn try_abort_to_head_fallback_if_idle(&self) -> bool {
        let _g = self.lifecycle_lock.lock().unwrap_or_else(|p| p.into_inner());
        if self.active_readers.load(std::sync::atomic::Ordering::Acquire) > 0
            || self.done.load(std::sync::atomic::Ordering::Acquire)
            || self.finalized.load(std::sync::atomic::Ordering::Acquire)
        {
            return false;
        }
        self.head_fallback
            .store(true, std::sync::atomic::Ordering::Release);
        self.notify.notify_waiters();
        true
    }

    fn finalize_under_lock(&self) -> (bool, bool) {
        let promote = self.pending_finalize.load(std::sync::atomic::Ordering::Acquire)
            && !self.skip_persist.load(std::sync::atomic::Ordering::Acquire)
            && !self.failed.load(std::sync::atomic::Ordering::Acquire)
            && !self.cancelled.load(std::sync::atomic::Ordering::Acquire);
        let promoted_ok = if promote {
            match atomic_replace_file(&self.temp_path, &self.final_path) {
                Ok(()) => true,
                Err(_) => {
                    let _ = std::fs::remove_file(&self.temp_path);
                    self.failed.store(true, std::sync::atomic::Ordering::Release);
                    false
                }
            }
        } else {
            let _ = std::fs::remove_file(&self.temp_path);
            false
        };
        self.finalized
            .store(true, std::sync::atomic::Ordering::Release);
        (true, promoted_ok)
    }

    fn release_reader(&self) {
        let (did_finalize, promoted_ok) = {
            let _g = self.lifecycle_lock.lock().unwrap_or_else(|p| p.into_inner());
            let prev = self
                .active_readers
                .fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
            if prev == 1
                && self.writer_closed.load(std::sync::atomic::Ordering::Acquire)
                && !self.finalized.load(std::sync::atomic::Ordering::Acquire)
            {
                self.finalize_under_lock()
            } else {
                (false, false)
            }
        };
        if did_finalize {
            remove_prefetch_if_same(&self.key, self);
            if promoted_ok {
                schedule_evict_cache();
            }
            self.notify.notify_waiters();
        }
    }

    /// Must be called strictly AFTER the writer has closed/dropped its OS write handle.
    fn finish_writer(&self, complete: bool) {
        let (did_finalize, promoted_ok) = {
            let _g = self.lifecycle_lock.lock().unwrap_or_else(|p| p.into_inner());
            if complete
                && !self.failed.load(std::sync::atomic::Ordering::Acquire)
                && !self.cancelled.load(std::sync::atomic::Ordering::Acquire)
            {
                self.done.store(true, std::sync::atomic::Ordering::Release);
                if !self.skip_persist.load(std::sync::atomic::Ordering::Acquire) {
                    self.pending_finalize
                        .store(true, std::sync::atomic::Ordering::Release);
                }
            } else if !self.cancelled.load(std::sync::atomic::Ordering::Acquire)
                && !self.head_fallback.load(std::sync::atomic::Ordering::Acquire)
                && !self.already_cached.load(std::sync::atomic::Ordering::Acquire)
            {
                self.failed.store(true, std::sync::atomic::Ordering::Release);
            }
            let fin = if self.active_readers.load(std::sync::atomic::Ordering::Acquire) == 0
                && !self.finalized.load(std::sync::atomic::Ordering::Acquire)
            {
                self.finalize_under_lock()
            } else {
                (false, false)
            };
            // Publish `writer_closed = true` LAST (Release) strictly AFTER updating
            // `done`/`failed`/`pending_finalize` AND running `finalize_under_lock()` so
            // lockless Acquire readers in `wait_until_writer_done()` observe the final state.
            self.writer_closed
                .store(true, std::sync::atomic::Ordering::Release);
            fin
        };
        if did_finalize {
            remove_prefetch_if_same(&self.key, self);
            if promoted_ok {
                schedule_evict_cache();
            }
        }
        self.notify.notify_waiters();
    }
}

fn parse_keep_key_query(raw_path: &str) -> Option<String> {
    let (_, query) = raw_path.split_once('?')?;
    let mut keep_source = String::new();
    let mut keep_id_hex = String::new();
    for pair in query.split('&') {
        let Some((k, v)) = pair.split_once('=') else {
            continue;
        };
        match k {
            "keep_source" => keep_source = percent_decode(v),
            "keep_id" => keep_id_hex = percent_decode(v),
            _ => {}
        }
    }
    if keep_source.is_empty() || keep_id_hex.is_empty() {
        return None;
    }
    let keep_id = unhex(&keep_id_hex)?;
    if keep_id.is_empty() {
        return None;
    }
    Some(format!("{keep_source}:{keep_id}"))
}

fn get_inflight_prefetch(key: &str) -> Option<std::sync::Arc<PrefetchState>> {
    PREFETCH_INFLIGHT
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(key)
        .cloned()
}

fn remove_prefetch_if_same(key: &str, target: &PrefetchState) {
    let mut map = PREFETCH_INFLIGHT.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(cur) = map.get(key) {
        if std::ptr::eq(std::sync::Arc::as_ptr(cur), target as *const PrefetchState) {
            map.remove(key);
        }
    }
}

fn cancel_idle_prefetches(target_key: Option<&str>, keep_key: Option<&str>) {
    let snapshot: Vec<std::sync::Arc<PrefetchState>> = {
        let map = PREFETCH_INFLIGHT.lock().unwrap_or_else(|p| p.into_inner());
        map.iter()
            .filter(|(k, _)| {
                target_key.is_none_or(|t| k.as_str() == t)
                    && keep_key.is_none_or(|keep| k.as_str() != keep)
            })
            .map(|(_, v)| std::sync::Arc::clone(v))
            .collect()
    };
    for st in snapshot {
        let _ = st.try_cancel_if_idle();
    }
}

fn invalidate_all_prefetches() {
    let snapshot: Vec<std::sync::Arc<PrefetchState>> = {
        let map = PREFETCH_INFLIGHT.lock().unwrap_or_else(|p| p.into_inner());
        map.values().cloned().collect()
    };
    for st in snapshot {
        st.mark_skip_persist();
        let _ = st.try_cancel_if_idle();
    }
}

async fn write_prefetch_slice(
    file: &mut tokio::fs::File,
    state: &PrefetchState,
    data: &[u8],
) -> std::io::Result<u64> {
    let mut total_written = state.written.load(std::sync::atomic::Ordering::Acquire);
    for sub in data.chunks(PREFETCH_CHUNK_BUF_BYTES) {
        file.write_all(sub).await?;
        // Wait for Tokio's background blocking write syscall to complete into OS page cache
        // (and surface any ENOSPC/I/O error) BEFORE advancing `written` and waking readers.
        file.flush().await?;
        total_written = total_written.saturating_add(sub.len() as u64);
        state
            .written
            .store(total_written, std::sync::atomic::Ordering::Release);
        state.notify.notify_waiters();
    }
    Ok(total_written)
}

async fn close_file_sync(file: tokio::fs::File) {
    let std_file = file.into_std().await;
    drop(std_file);
}

async fn flush_and_close_file(mut file: tokio::fs::File) -> std::io::Result<()> {
    let res = file.flush().await;
    close_file_sync(file).await;
    res
}

async fn serve_from_prefetch(
    mut sock: TcpStream,
    state: &std::sync::Arc<PrefetchState>,
    guard: PrefetchReaderGuard,
    orig_source: &str,
    orig_id: &str,
    range: Option<&str>,
    head_only: bool,
) -> PrefetchServeResult {
    use tokio::io::AsyncSeekExt;

    // Phase 1: wait for first readable byte & content-type (or completion/failure)
    // BEFORE committing HTTP headers so a pre-byte-0 failure or oversize fallback
    // seamlessly returns the untouched socket to normal `serve()`.
    let header_deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        let notified = state.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();

        let failed_or_stopped = state.failed.load(std::sync::atomic::Ordering::Acquire)
            || state.cancelled.load(std::sync::atomic::Ordering::Acquire)
            || state.head_fallback.load(std::sync::atomic::Ordering::Acquire)
            || state.already_cached.load(std::sync::atomic::Ordering::Acquire);
        if failed_or_stopped {
            drop(guard);
            return PrefetchServeResult::Fallback(sock);
        }

        let done = state.done.load(std::sync::atomic::Ordering::Acquire);
        let written = state.written.load(std::sync::atomic::Ordering::Acquire);
        let total = state.total.load(std::sync::atomic::Ordering::Acquire);
        let has_ct = state.get_ctype().is_some();

        if has_ct && (done || (written > 0 && (total > 0 || range.is_none()))) {
            break;
        }
        if done && (!has_ct || written == 0) {
            drop(guard);
            return PrefetchServeResult::Fallback(sock);
        }

        let now = tokio::time::Instant::now();
        if now >= header_deadline {
            drop(guard);
            return PrefetchServeResult::Fallback(sock);
        }
        if tokio::time::timeout(header_deadline - now, notified)
            .await
            .is_err()
        {
            drop(guard);
            return PrefetchServeResult::Fallback(sock);
        }
    }

    let ctype = state
        .get_ctype()
        .unwrap_or_else(|| "audio/mpeg".to_string());
    let done_now = state.done.load(std::sync::atomic::Ordering::Acquire);
    let known_total = {
        let t = state.total.load(std::sync::atomic::Ordering::Acquire);
        if t > 0 {
            t
        } else if done_now {
            state.written.load(std::sync::atomic::Ordering::Acquire)
        } else {
            0
        }
    };

    if known_total == 0 && range.is_some() {
        drop(guard);
        return PrefetchServeResult::Fallback(sock);
    }

    let (from, to, headers) = if known_total > 0 {
        let Some((from, to)) = byte_range(range, known_total) else {
            drop(guard);
            let res = sock
                .write_all(
                    format!(
                        "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{known_total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                    .as_bytes(),
                )
                .await
                .map_err(Into::into);
            return PrefetchServeResult::Served(res);
        };
        // If the player requested a mid-file seek far ahead of what is currently written,
        // let normal `serve()` fulfill the far Range immediately instead of waiting.
        if from > 0 && !done_now {
            let avail = state.written.load(std::sync::atomic::Ordering::Acquire);
            if from > avail.saturating_add(512 * 1024) {
                drop(guard);
                return PrefetchServeResult::Fallback(sock);
            }
        }
        let count = to.saturating_sub(from).saturating_add(1);
        let hdrs = if range.is_some() {
            format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {count}\r\nContent-Range: bytes {from}-{to}/{known_total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            )
        } else {
            format!(
                "HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {known_total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            )
        };
        (from, to, hdrs)
    } else {
        let hdrs = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nConnection: close\r\n\r\n"
        );
        (0u64, u64::MAX, hdrs)
    };

    if head_only {
        drop(guard);
        clear_proxy_err(orig_source, orig_id);
        let res = sock
            .write_all(headers.as_bytes())
            .await
            .map_err(Into::into);
        return PrefetchServeResult::Served(res);
    }

    // Open temp_path BEFORE committing headers to `sock`.
    let Ok(mut file) = tokio::fs::File::open(&state.temp_path).await else {
        drop(guard);
        return PrefetchServeResult::Fallback(sock);
    };
    if from > 0 && file.seek(std::io::SeekFrom::Start(from)).await.is_err() {
        close_file_sync(file).await;
        drop(guard);
        return PrefetchServeResult::Fallback(sock);
    }

    let mut tail = TailFile {
        file: Some(file),
        _guard: guard,
    };

    if let Err(e) = sock.write_all(headers.as_bytes()).await {
        if let Some(f) = tail.file.take() {
            close_file_sync(f).await;
        }
        drop(tail);
        return PrefetchServeResult::Served(Err(e.into()));
    }
    clear_proxy_err(orig_source, orig_id);

    let mut pos = from;
    let mut buf = vec![0u8; PREFETCH_CHUNK_BUF_BYTES];
    let mut zero_reads = 0u8;
    while pos <= to {
        let avail = state.written.load(std::sync::atomic::Ordering::Acquire);
        if avail > pos {
            let max_rem = if to == u64::MAX {
                avail.saturating_sub(pos)
            } else {
                to.saturating_sub(pos).saturating_add(1).min(avail.saturating_sub(pos))
            };
            let want = max_rem.min(buf.len() as u64) as usize;
            let f = tail.file.as_mut().expect("tail file open");
            match f.read(&mut buf[..want]).await {
                Ok(0) => {
                    zero_reads = zero_reads.saturating_add(1);
                    if zero_reads > 8
                        || state.done.load(std::sync::atomic::Ordering::Acquire)
                        || state.failed.load(std::sync::atomic::Ordering::Acquire)
                        || state.cancelled.load(std::sync::atomic::Ordering::Acquire)
                    {
                        break;
                    }
                    let _ = f.seek(std::io::SeekFrom::Start(pos)).await;
                    tokio::task::yield_now().await;
                }
                Ok(n) => {
                    zero_reads = 0;
                    if sock.write_all(&buf[..n]).await.is_err() {
                        break; // client closed (seek / stop)
                    }
                    pos = pos.saturating_add(n as u64);
                }
                Err(_) => break,
            }
            continue;
        }

        let notified = state.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();

        if state.written.load(std::sync::atomic::Ordering::Acquire) > pos {
            continue;
        }
        if state.done.load(std::sync::atomic::Ordering::Acquire)
            || state.failed.load(std::sync::atomic::Ordering::Acquire)
            || state.cancelled.load(std::sync::atomic::Ordering::Acquire)
            || state.head_fallback.load(std::sync::atomic::Ordering::Acquire)
            || state.writer_closed.load(std::sync::atomic::Ordering::Acquire)
        {
            if state.written.load(std::sync::atomic::Ordering::Acquire) <= pos {
                break;
            }
            continue;
        }
        if tokio::time::timeout(Duration::from_secs(8), notified)
            .await
            .is_err()
        {
            break;
        }
    }

    if let Some(f) = tail.file.take() {
        close_file_sync(f).await;
    }
    drop(tail);

    // Seamless upstream Range handoff: if the background prefetch writer died or stalled
    // mid-body after HTTP headers were already committed (`known_total > 0 && pos <= to`),
    // continue directly from `pos..=to` via upstream `Range: bytes=<pos>-` instead of
    // silently truncating the active stream!
    if known_total > 0 && pos <= to {
        resume_prefetch_tail_from_upstream(
            &mut sock,
            orig_source,
            orig_id,
            pos,
            to,
            known_total,
        )
        .await;
    }
    PrefetchServeResult::Served(Ok(()))
}

async fn resume_prefetch_tail_from_upstream(
    sock: &mut TcpStream,
    orig_source: &str,
    orig_id: &str,
    mut pos: u64,
    to: u64,
    known_total: u64,
) {
    let orig_key = format!("{orig_source}:{orig_id}");
    let (eff_s, eff_i) = subst_get(&orig_key)
        .unwrap_or_else(|| (orig_source.to_string(), orig_id.to_string()));
    let mut r_opt = tokio::time::timeout(Duration::from_secs(10), resolve(&eff_s, &eff_i, false))
        .await
        .ok()
        .and_then(Result::ok);
    if r_opt.is_none() {
        r_opt = tokio::time::timeout(Duration::from_secs(10), resolve(&eff_s, &eff_i, true))
            .await
            .ok()
            .and_then(Result::ok);
    }
    let Some(mut r) = r_opt else {
        record_proxy_err(
            orig_source,
            orig_id,
            "timeout",
            "prefetch writer ended early and upstream resolve failed",
        );
        return;
    };

    // If HLS AAC, resume from the matching ADTS segment offsets directly.
    if r.hls && hls_url_ok(&r.url) {
        if let Ok(Ok(resp)) =
            tokio::time::timeout(Duration::from_secs(10), hls_client(&r.url).get(&r.url).send())
                .await
        {
            if resp.status().is_success() {
                if let Some(playlist) = read_response_bounded(resp, MAX_HLS_PLAYLIST_BYTES)
                    .await
                    .and_then(|b| String::from_utf8(b).ok())
                {
                    let (init, segs) =
                        polyhrome_provider_soundcloud::adts::playlist(&playlist, &r.url);
                    let segs: Vec<String> = segs
                        .into_iter()
                        .filter(|u| hls_url_ok(u))
                        .take(MAX_HLS_SEGMENTS)
                        .collect();
                    if let Some(init) = init.filter(|u| hls_url_ok(u)) {
                        if let Some(layout) = aac_layout(&r.url, &init, &segs).await {
                            if *layout.starts.last().unwrap_or(&0) == known_total {
                                let first = layout
                                    .starts
                                    .partition_point(|&s| s <= pos)
                                    .saturating_sub(1);
                                for i in first..layout.segments.len() {
                                    let (s, e) = (layout.starts[i], layout.starts[i + 1]);
                                    if s > to {
                                        break;
                                    }
                                    if e <= s {
                                        continue;
                                    }
                                    let Ok(raw) = fetch_hls_segment_with_retry(
                                        &layout.segments[i],
                                        8 * 1024 * 1024,
                                    )
                                    .await
                                    else {
                                        break;
                                    };
                                    let adts = layout.remux.segment(&raw);
                                    if adts.len() as u64 != e - s {
                                        break;
                                    }
                                    let a = pos.saturating_sub(s) as usize;
                                    let b = to.saturating_add(1).min(e).saturating_sub(s) as usize;
                                    if a < b && b <= adts.len() {
                                        if sock.write_all(&adts[a..b]).await.is_err() {
                                            return;
                                        }
                                        pos = pos.saturating_add((b - a) as u64);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if pos <= to {
            record_proxy_err(
                orig_source,
                orig_id,
                "timeout",
                "prefetch HLS handoff incomplete",
            );
        }
        return;
    }

    // Direct or YouTube chunked Range handoff (`Range: bytes=<pos>-<chunk_end>`).
    let chunk_span: u64 = if eff_s == "youtube" {
        256 * 1024
    } else {
        to.saturating_sub(pos).saturating_add(1)
    };
    const MAX_HANDOFF_RETRIES: u32 = 4;
    const BACKOFF_MS: [u64; 4] = [200, 500, 1000, 2000];
    let mut retries = 0u32;
    let mut last_status: Option<u16> = None;
    let mut last_err = String::new();

    while pos <= to && retries <= MAX_HANDOFF_RETRIES {
        #[cfg(test)]
        let client = if is_loopback_url(&r.url) {
            LOCAL_HTTP.clone()
        } else {
            http()
        };
        #[cfg(not(test))]
        let client = {
            if !reqwest::Url::parse(&r.url).is_ok_and(|u| is_safe_redirect_url(&u)) {
                last_err = "blocked upstream url during prefetch handoff".to_string();
                break;
            }
            http()
        };
        let req_to = pos.saturating_add(chunk_span.saturating_sub(1)).min(to);
        let mut req = client
            .get(&r.url)
            .header(reqwest::header::RANGE, format!("bytes={pos}-{req_to}"));
        if let Some(ua) = &r.user_agent {
            req = req.header(reqwest::header::USER_AGENT, ua);
        }
        if let Some(ref_hdr) = &r.referer {
            req = req.header(reqwest::header::REFERER, ref_hdr);
        }
        let up = match tokio::time::timeout(Duration::from_secs(12), req.send()).await {
            Ok(Ok(u)) => u,
            Ok(Err(e)) => {
                last_status = None;
                last_err = format_err_chain(&e);
                retries += 1;
                if retries <= MAX_HANDOFF_RETRIES {
                    let ms = BACKOFF_MS[((retries - 1) as usize).min(BACKOFF_MS.len() - 1)]
                        + (rand::random::<u64>() % 100);
                    tokio::time::sleep(Duration::from_millis(ms)).await;
                    if let Ok(fresh) = resolve(&eff_s, &eff_i, true).await {
                        r = fresh;
                    }
                }
                continue;
            }
            Err(_) => {
                last_status = None;
                last_err = "prefetch handoff request timed out".to_string();
                retries += 1;
                if retries <= MAX_HANDOFF_RETRIES {
                    let ms = BACKOFF_MS[((retries - 1) as usize).min(BACKOFF_MS.len() - 1)]
                        + (rand::random::<u64>() % 100);
                    tokio::time::sleep(Duration::from_millis(ms)).await;
                }
                continue;
            }
        };
        let sc = up.status().as_u16();
        let cr_ok = sc == 206
            && up
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .and_then(parse_content_range)
                .is_some_and(|(cs, _, ct)| cs == pos && ct == known_total);
        if !cr_ok {
            last_status = Some(sc);
            last_err = format!("prefetch handoff HTTP {sc} at byte {pos}");
            retries += 1;
            if retries <= MAX_HANDOFF_RETRIES {
                let ms = BACKOFF_MS[((retries - 1) as usize).min(BACKOFF_MS.len() - 1)]
                    + (rand::random::<u64>() % 100);
                tokio::time::sleep(Duration::from_millis(ms)).await;
                if let Ok(fresh) = resolve(&eff_s, &eff_i, true).await {
                    r = fresh;
                }
            }
            continue;
        }
        let mut body = up.bytes_stream();
        let before = pos;
        while pos <= req_to {
            match tokio::time::timeout(Duration::from_secs(15), body.next()).await {
                Ok(Some(Ok(chunk))) => {
                    let rem = req_to.saturating_sub(pos).saturating_add(1);
                    let take = (chunk.len() as u64).min(rem) as usize;
                    if take == 0 {
                        break;
                    }
                    if sock.write_all(&chunk[..take]).await.is_err() {
                        return;
                    }
                    pos = pos.saturating_add(take as u64);
                }
                Ok(Some(Err(e))) => {
                    last_err = format_err_chain(&e);
                    break;
                }
                Ok(None) => break,
                Err(_) => {
                    last_err = "prefetch handoff chunk timed out".to_string();
                    break;
                }
            }
        }
        if pos > req_to {
            retries = 0;
        } else if pos == before {
            retries += 1;
            if retries <= MAX_HANDOFF_RETRIES {
                let ms = BACKOFF_MS[((retries - 1) as usize).min(BACKOFF_MS.len() - 1)]
                    + (rand::random::<u64>() % 100);
                tokio::time::sleep(Duration::from_millis(ms)).await;
            }
        }
    }

    if pos <= to {
        let detail = if last_err.is_empty() {
            format!("prefetch handoff truncated at {pos}/{known_total}")
        } else {
            last_err
        };
        let code = classify_error_code(&eff_s, last_status, &detail, false);
        record_proxy_err(orig_source, orig_id, code, &detail);
    }
}

async fn prefetch_track_full(source: &str, id: &str, max_bytes: u64) -> PrefetchOutcome {
    if source == "local" {
        return PrefetchOutcome {
            status: PrefetchStatus::Hit,
            gain_db: loudness_gain_for(source, id).await,
        };
    }
    if offline_file(source, id).is_some() {
        return PrefetchOutcome {
            status: PrefetchStatus::Hit,
            gain_db: loudness_gain_for(source, id).await,
        };
    }
    if let Some(file) = cache_file(source, id) {
        touch(&file);
        return PrefetchOutcome {
            status: PrefetchStatus::Hit,
            gain_db: loudness_gain_for(source, id).await,
        };
    }
    if !CACHE_ON.load(std::sync::atomic::Ordering::Relaxed) {
        let gain_db = prewarm_track(source, id).await;
        return PrefetchOutcome {
            status: PrefetchStatus::Head,
            gain_db,
        };
    }
    let Some(cdir) = cache_dir() else {
        let gain_db = prewarm_track(source, id).await;
        return PrefetchOutcome {
            status: PrefetchStatus::Head,
            gain_db,
        };
    };
    let cache_limit = CACHE_LIMIT.load(std::sync::atomic::Ordering::Relaxed);
    if cache_limit > 0 && cache_limit < PREFETCH_MIN_MAX_BYTES {
        let gain_db = prewarm_track(source, id).await;
        return PrefetchOutcome {
            status: PrefetchStatus::Head,
            gain_db,
        };
    }
    let effective_max = if cache_limit > 0 {
        max_bytes.min(cache_limit)
    } else {
        max_bytes
    };
    prefetch_track_full_in(&cdir, source, id, effective_max).await
}

async fn prefetch_track_full_in(
    cdir: &std::path::Path,
    source: &str,
    id: &str,
    max_bytes: u64,
) -> PrefetchOutcome {
    if let Some(file) = cache_file_in(cdir, source, id) {
        touch(&file);
        return PrefetchOutcome {
            status: PrefetchStatus::Hit,
            gain_db: loudness_gain_for(source, id).await,
        };
    }
    if std::fs::create_dir_all(cdir).is_err() {
        return PrefetchOutcome {
            status: PrefetchStatus::Failed,
            gain_db: None,
        };
    }

    let key = format!("{source}:{id}");
    let (state, spawn_needed, to_cancel) = {
        let mut map = PREFETCH_INFLIGHT.lock().unwrap_or_else(|p| p.into_inner());
        let mut stale: Vec<std::sync::Arc<PrefetchState>> = Vec::new();
        for (k, v) in map.iter() {
            if k != &key {
                stale.push(std::sync::Arc::clone(v));
            }
        }
        if let Some(existing) = map.get(&key) {
            let alive = !existing.finalized.load(std::sync::atomic::Ordering::Acquire)
                && !existing.failed.load(std::sync::atomic::Ordering::Acquire)
                && !existing.cancelled.load(std::sync::atomic::Ordering::Acquire);
            if alive {
                (std::sync::Arc::clone(existing), false, stale)
            } else {
                let seq = PREFETCH_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let stem = disk_stem(source, id);
                let temp_path = cdir.join(format!("{stem}.prefetch.{seq}"));
                let final_path = cache_path_in(cdir, source, id);
                let st = PrefetchState::new(key.clone(), temp_path, final_path);
                map.insert(key.clone(), std::sync::Arc::clone(&st));
                (st, true, stale)
            }
        } else {
            let seq = PREFETCH_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let stem = disk_stem(source, id);
            let temp_path = cdir.join(format!("{stem}.prefetch.{seq}"));
            let final_path = cache_path_in(cdir, source, id);
            let st = PrefetchState::new(key.clone(), temp_path, final_path);
            map.insert(key.clone(), std::sync::Arc::clone(&st));
            (st, true, stale)
        }
    };

    for old in to_cancel {
        let _ = old.try_cancel_if_idle();
    }

    if spawn_needed {
        let st_bg = std::sync::Arc::clone(&state);
        let src_bg = source.to_string();
        let id_bg = id.to_string();
        let cdir_bg = cdir.to_path_buf();
        tokio::spawn(async move {
            run_prefetch_task(st_bg, cdir_bg, src_bg, id_bg, max_bytes).await;
        });
    }

    state.wait_until_writer_done().await;

    let status = if state.already_cached.load(std::sync::atomic::Ordering::Acquire) {
        PrefetchStatus::Hit
    } else if state.head_fallback.load(std::sync::atomic::Ordering::Acquire) {
        PrefetchStatus::Head
    } else if state.cancelled.load(std::sync::atomic::Ordering::Acquire)
        || state.skip_persist.load(std::sync::atomic::Ordering::Acquire)
    {
        PrefetchStatus::Cancelled
    } else if state.done.load(std::sync::atomic::Ordering::Acquire)
        && !state.failed.load(std::sync::atomic::Ordering::Acquire)
    {
        PrefetchStatus::Disk
    } else {
        PrefetchStatus::Failed
    };
    let gain_db = LOUDNESS_GAIN
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(&key)
        .copied();
    PrefetchOutcome { status, gain_db }
}

async fn run_prefetch_task(
    state: std::sync::Arc<PrefetchState>,
    cdir: std::path::PathBuf,
    orig_source: String,
    orig_id: String,
    max_bytes: u64,
) {
    let writer_guard = PrefetchWriterGuard::new(std::sync::Arc::clone(&state));

    // Acquire single-flight semaphore, aborting instantly if cancelled while queued.
    let permit = tokio::select! {
        biased;
        _ = state.wait_cancelled() => {
            writer_guard.finish(false);
            return;
        }
        p = std::sync::Arc::clone(&PREFETCH_SEM).acquire_owned() => match p {
            Ok(p) => p,
            Err(_) => {
                writer_guard.finish(false);
                return;
            }
        }
    };
    let _permit = permit;
    if state.is_cancelled() {
        writer_guard.finish(false);
        return;
    }

    // Re-check disk cache after acquiring the semaphore in case playback cached it.
    if let Some(existing) = cache_file_in(&cdir, &orig_source, &orig_id) {
        touch(&existing);
        state
            .already_cached
            .store(true, std::sync::atomic::Ordering::Release);
        writer_guard.finish(false);
        return;
    }

    state
        .started
        .store(true, std::sync::atomic::Ordering::Release);

    let (eff_s, eff_i) = tokio::select! {
        biased;
        _ = state.wait_cancelled() => {
            writer_guard.finish(false);
            return;
        }
        sub = substitute(&orig_source, &orig_id) => {
            sub.unwrap_or_else(|| (orig_source.clone(), orig_id.clone()))
        }
    };
    if state.is_cancelled() {
        writer_guard.finish(false);
        return;
    }

    let orig_key = format!("{orig_source}:{orig_id}");
    let eff_key = format!("{eff_s}:{eff_i}");

    if eff_s == "youtube" {
        match prefetch_youtube_into(&state, &eff_s, &eff_i, max_bytes).await {
            YtPrefetchOutcome::Done => {
                if let Some(g) = LOUDNESS_GAIN
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .get(&eff_key)
                    .copied()
                {
                    put_loudness_gain(orig_key, g);
                }
                writer_guard.finish(true);
                return;
            }
            YtPrefetchOutcome::HeadFallback => {
                if let Some(g) = LOUDNESS_GAIN
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .get(&eff_key)
                    .copied()
                {
                    put_loudness_gain(orig_key, g);
                }
                state
                    .head_fallback
                    .store(true, std::sync::atomic::Ordering::Release);
                writer_guard.finish(false);
                return;
            }
            YtPrefetchOutcome::Cancelled => {
                writer_guard.finish(false);
                return;
            }
            YtPrefetchOutcome::Byte0Failed => {
                // DPI block/stall before byte 0: try cross-provider substitute seamlessly.
                let alt = tokio::select! {
                    biased;
                    _ = state.wait_cancelled() => None,
                    a = substitute_force_for(&eff_s, &eff_i, &orig_source, &orig_id) => a,
                };
                if let Some((alt_s, alt_i)) = alt {
                    let ok = prefetch_non_youtube_into(&state, &alt_s, &alt_i, max_bytes).await;
                    writer_guard.finish(ok);
                    return;
                }
                writer_guard.finish(false);
                return;
            }
            YtPrefetchOutcome::Failed => {
                writer_guard.finish(false);
                return;
            }
        }
    }

    let ok = prefetch_non_youtube_into(&state, &eff_s, &eff_i, max_bytes).await;
    if let Some(g) = LOUDNESS_GAIN
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(&eff_key)
        .copied()
    {
        put_loudness_gain(orig_key, g);
    }
    writer_guard.finish(ok);
}

async fn prefetch_non_youtube_into(
    state: &std::sync::Arc<PrefetchState>,
    source: &str,
    id: &str,
    max_bytes: u64,
) -> bool {
    for attempt in 0..2 {
        if state.is_cancelled() {
            return false;
        }
        let r = tokio::select! {
            biased;
            _ = state.wait_cancelled() => return false,
            res = resolve(source, id, attempt > 0) => match res {
                Ok(r) => r,
                Err(_) => return false,
            }
        };
        if r.hls {
            if !is_allowed_hls_url(&r.url) {
                return false;
            }
            let playlist_opt = tokio::select! {
                biased;
                _ = state.wait_cancelled() => return false,
                res = tokio::time::timeout(Duration::from_secs(10), hls_http().get(&r.url).send()) => {
                    match res {
                        Ok(Ok(resp)) if resp.status().is_success() => {
                            read_response_bounded(resp, MAX_HLS_PLAYLIST_BYTES)
                                .await
                                .and_then(|b| String::from_utf8(b).ok())
                        }
                        _ => None,
                    }
                }
            };
            let Some(playlist) = playlist_opt else {
                if attempt == 0 {
                    continue;
                }
                return false;
            };
            let (init, segments) = polyhrome_provider_soundcloud::adts::playlist(&playlist, &r.url);
            let segments: Vec<String> = segments
                .into_iter()
                .filter(|u| is_allowed_hls_url(u))
                .take(MAX_HLS_SEGMENTS)
                .collect();
            if let Some(init) = init.filter(|u| is_allowed_hls_url(u)) {
                let done = prefetch_hls_aac_into(state, &r.url, &init, &segments, max_bytes).await;
                if done || state.head_fallback.load(std::sync::atomic::Ordering::Acquire) || state.is_cancelled() {
                    return done;
                }
                if attempt == 0 && state.written.load(std::sync::atomic::Ordering::Acquire) == 0 {
                    continue;
                }
                return false;
            }
            let done = prefetch_hls_mp3_into(state, &segments, max_bytes).await;
            if done || state.head_fallback.load(std::sync::atomic::Ordering::Acquire) || state.is_cancelled() {
                return done;
            }
            if attempt == 0 && state.written.load(std::sync::atomic::Ordering::Acquire) == 0 {
                continue;
            }
            return false;
        }

        // Progressive direct GET (SoundCloud progressive / Bandcamp / External)
        match prefetch_direct_into(state, &r, max_bytes).await {
            Ok(true) => return true,
            Ok(false) => return false, // cancelled or head_fallback
            Err(retryable) => {
                if retryable
                    && attempt == 0
                    && state.written.load(std::sync::atomic::Ordering::Acquire) == 0
                {
                    continue;
                }
                return false;
            }
        }
    }
    false
}

/// Returns `Ok(true)` if fully written to `temp_path`, `Ok(false)` if cancelled or
/// fell back to head-only, `Err(retryable)` on upstream error.
async fn prefetch_direct_into(
    state: &std::sync::Arc<PrefetchState>,
    r: &Resolved,
    max_bytes: u64,
) -> Result<bool, bool> {
    #[cfg(test)]
    let client = if is_loopback_url(&r.url) {
        LOCAL_HTTP.clone()
    } else {
        http()
    };
    #[cfg(not(test))]
    let client = {
        if !reqwest::Url::parse(&r.url).is_ok_and(|u| is_safe_redirect_url(&u)) {
            return Err(false);
        }
        http()
    };

    let mut req = client.get(&r.url);
    if let Some(ua) = &r.user_agent {
        req = req.header(reqwest::header::USER_AGENT, ua);
    }
    if let Some(ref_hdr) = &r.referer {
        req = req.header(reqwest::header::REFERER, ref_hdr);
    }

    let up = tokio::select! {
        biased;
        _ = state.wait_cancelled() => return Ok(false),
        res = tokio::time::timeout(Duration::from_secs(15), req.send()) => match res {
            Ok(Ok(up)) => up,
            _ => return Err(true),
        }
    };
    let sc = up.status().as_u16();
    if !up.status().is_success() {
        return Err(matches!(sc, 403 | 404 | 410 | 429 | 500..=599));
    }

    let expected_total = up.content_length();
    if let Some(cl) = expected_total {
        if cl == 0 {
            return Err(false);
        }
        if cl > max_bytes {
            // Long DJ mix / oversize file: gracefully fall back to URL warm (no unbounded download).
            state
                .head_fallback
                .store(true, std::sync::atomic::Ordering::Release);
            return Ok(false);
        }
    }

    let hdr_ct = up
        .headers()
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let mut body = up.bytes_stream();
    // Wait for first non-empty chunk before creating temp file & advertising ctype/total.
    let first_chunk = loop {
        let next_item = tokio::select! {
            biased;
            _ = state.wait_cancelled() => return Ok(false),
            res = tokio::time::timeout(Duration::from_secs(15), body.next()) => res,
        };
        match next_item {
            Ok(Some(Ok(b))) if b.is_empty() => continue,
            Ok(Some(Ok(b))) => break b,
            _ => return Err(true),
        }
    };

    let ctype = match hdr_ct {
        Some(ct) if !ct.eq_ignore_ascii_case("application/octet-stream") => ct,
        _ => detect_audio_mime(&first_chunk).to_string(),
    };
    state.set_ctype(ctype);
    if let Some(cl) = expected_total {
        state.total.store(cl, std::sync::atomic::Ordering::Release);
    }

    let Ok(mut file) = tokio::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&state.temp_path)
        .await
    else {
        return Err(false);
    };

    let mut got = match write_prefetch_slice(&mut file, state, &first_chunk).await {
        Ok(n) => n,
        Err(_) => {
            close_file_sync(file).await;
            if state.written.load(std::sync::atomic::Ordering::Acquire) == 0 {
                let _ = std::fs::remove_file(&state.temp_path);
            }
            return Err(false);
        }
    };

    let hard_cap = expected_total.unwrap_or(max_bytes).min(MAX_PROXY_FILE_BYTES);
    if got > hard_cap {
        if expected_total.is_none() && state.try_abort_to_head_fallback_if_idle() {
            close_file_sync(file).await;
            return Ok(false);
        }
        if got > MAX_PROXY_FILE_BYTES {
            close_file_sync(file).await;
            return Err(false);
        }
        state.mark_skip_persist();
    }

    loop {
        let next_item = tokio::select! {
            biased;
            _ = state.wait_cancelled() => {
                close_file_sync(file).await;
                return Ok(false);
            }
            res = tokio::time::timeout(Duration::from_secs(20), body.next()) => res,
        };
        match next_item {
            Ok(Some(Ok(chunk))) => {
                if chunk.is_empty() {
                    continue;
                }
                let next_total = got.saturating_add(chunk.len() as u64);
                if next_total > MAX_PROXY_FILE_BYTES {
                    close_file_sync(file).await;
                    return Err(false);
                }
                if next_total > max_bytes {
                    if state.try_abort_to_head_fallback_if_idle() {
                        close_file_sync(file).await;
                        return Ok(false);
                    }
                    // Active reader is tailing an unknown-length oversize stream: keep streaming
                    // without dropping playback, but skip persisting oversize file to disk cache.
                    state.mark_skip_persist();
                }
                match write_prefetch_slice(&mut file, state, &chunk).await {
                    Ok(n) => got = n,
                    Err(_) => {
                        close_file_sync(file).await;
                        return Err(false);
                    }
                }
            }
            Ok(None) => break,
            _ => {
                close_file_sync(file).await;
                return Err(false);
            }
        }
    }

    if got == 0 || expected_total.is_some_and(|exp| exp != got) {
        close_file_sync(file).await;
        return Err(false);
    }
    if expected_total.is_none() {
        state.total.store(got, std::sync::atomic::Ordering::Release);
    }
    if flush_and_close_file(file).await.is_err() {
        return Err(false);
    }
    Ok(true)
}

async fn prefetch_hls_aac_into(
    state: &std::sync::Arc<PrefetchState>,
    playlist_url: &str,
    init: &str,
    segments: &[String],
    max_bytes: u64,
) -> bool {
    let layout_opt = tokio::select! {
        biased;
        _ = state.wait_cancelled() => return false,
        l = aac_layout(playlist_url, init, segments) => l,
    };
    let Some(layout) = layout_opt else {
        return false;
    };
    let total = *layout.starts.last().unwrap_or(&0);
    if total == 0 {
        return false;
    }
    if total > max_bytes {
        // Oversize track: warm seg 0 into RAM SEG0_CACHE (<= 2 MiB) instead of full download.
        if seg0_get(&layout.playlist_url).is_none() && !layout.segments.is_empty() {
            let seg_opt = tokio::select! {
                biased;
                _ = state.wait_cancelled() => return false,
                res = tokio::time::timeout(Duration::from_secs(8), hls_http().get(&layout.segments[0]).send()) => {
                    match res {
                        Ok(Ok(resp)) if resp.status().is_success() => {
                            read_response_bounded(resp, 2 * 1024 * 1024).await
                        }
                        _ => None,
                    }
                }
            };
            if let Some(seg_bytes) = seg_opt {
                let adts = layout.remux.segment(&seg_bytes);
                if adts.len() as u64 == layout.starts[1].saturating_sub(layout.starts[0]) {
                    seg0_put(layout.playlist_url.clone(), adts);
                }
            }
        }
        state
            .head_fallback
            .store(true, std::sync::atomic::Ordering::Release);
        return false;
    }

    // Open `temp_path` lazily AFTER segment 0 is fetched & validated so a byte-0 retry
    // on `attempt == 1` never fails `create_new(true)` with `AlreadyExists`.
    let mut file: Option<tokio::fs::File> = None;
    let mut written = 0u64;
    for i in 0..layout.segments.len() {
        if state.is_cancelled() {
            if let Some(f) = file.take() {
                close_file_sync(f).await;
            }
            return false;
        }
        let (s, e) = (layout.starts[i], layout.starts[i + 1]);
        if e <= s {
            continue;
        }
        let cached = if i == 0 {
            seg0_get(&layout.playlist_url)
        } else {
            None
        };
        let adts = match cached {
            Some(v) => v,
            None => {
                let mut fetched = None;
                for seg_try in 0..3u32 {
                    if seg_try > 0 {
                        let ms = (180u64 << (seg_try - 1)) + (rand::random::<u64>() % 100);
                        tokio::select! {
                            biased;
                            _ = state.wait_cancelled() => {
                                if let Some(f) = file.take() {
                                    close_file_sync(f).await;
                                }
                                return false;
                            }
                            _ = tokio::time::sleep(Duration::from_millis(ms)) => {}
                        }
                    }
                    if state.is_cancelled() {
                        if let Some(f) = file.take() {
                            close_file_sync(f).await;
                        }
                        return false;
                    }
                    let raw = tokio::select! {
                        biased;
                        _ = state.wait_cancelled() => {
                            if let Some(f) = file.take() {
                                close_file_sync(f).await;
                            }
                            return false;
                        }
                        res = tokio::time::timeout(Duration::from_secs(12), hls_client(&layout.segments[i]).get(&layout.segments[i]).send()) => {
                            match res {
                                Ok(Ok(resp)) if resp.status().is_success() => {
                                    read_response_bounded(resp, 8 * 1024 * 1024).await
                                }
                                _ => None,
                            }
                        }
                    };
                    if let Some(raw) = raw {
                        fetched = Some(layout.remux.segment(&raw));
                        break;
                    }
                }
                let Some(v) = fetched else {
                    if let Some(f) = file.take() {
                        close_file_sync(f).await;
                    }
                    return false;
                };
                v
            }
        };
        if adts.len() as u64 != e - s {
            if let Some(f) = file.take() {
                close_file_sync(f).await;
            }
            return false;
        }
        if written.saturating_add(adts.len() as u64) > max_bytes.min(MAX_PROXY_FILE_BYTES) {
            if let Some(f) = file.take() {
                close_file_sync(f).await;
            }
            return false;
        }
        if file.is_none() {
            let Ok(f) = tokio::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&state.temp_path)
                .await
            else {
                return false;
            };
            state.set_ctype("audio/aac".to_string());
            state
                .total
                .store(total, std::sync::atomic::Ordering::Release);
            file = Some(f);
        }
        let f = file.as_mut().expect("aac prefetch file open");
        match write_prefetch_slice(f, state, &adts).await {
            Ok(n) => written = n,
            Err(_) => {
                if let Some(f) = file.take() {
                    close_file_sync(f).await;
                }
                if state.written.load(std::sync::atomic::Ordering::Acquire) == 0 {
                    let _ = std::fs::remove_file(&state.temp_path);
                }
                return false;
            }
        }
    }

    let Some(f) = file.take() else {
        return false;
    };
    if written != total {
        close_file_sync(f).await;
        return false;
    }
    flush_and_close_file(f).await.is_ok()
}

async fn prefetch_hls_mp3_into(
    state: &std::sync::Arc<PrefetchState>,
    segments: &[String],
    max_bytes: u64,
) -> bool {
    if segments.is_empty()
        || segments.len() > MAX_HLS_SEGMENTS
        || !segments.iter().all(|u| is_allowed_hls_url(u))
    {
        return false;
    }
    let _buf_permit = tokio::select! {
        biased;
        _ = state.wait_cancelled() => return false,
        p = BUFFER_WORK_SEM.acquire() => match p {
            Ok(p) => p,
            Err(_) => return false,
        }
    };
    let cap = (max_bytes as usize).min(MAX_HLS_MP3_ASSEMBLE_BYTES);
    let mut raw = Vec::new();
    for batch in segments.chunks(6) {
        if state.is_cancelled() {
            return false;
        }
        let futs = batch.iter().map(|u| {
            let u = u.clone();
            async move {
                for seg_try in 0..3u32 {
                    if seg_try > 0 {
                        let ms = (180u64 << (seg_try - 1)) + (rand::random::<u64>() % 100);
                        tokio::time::sleep(Duration::from_millis(ms)).await;
                    }
                    let resp = tokio::time::timeout(Duration::from_secs(12), hls_client(&u).get(&u).send())
                        .await
                        .ok()
                        .and_then(|r| r.ok())
                        .filter(|r| r.status().is_success());
                    if let Some(resp) = resp {
                        if let Some(bytes) = read_response_bounded(resp, 4 * 1024 * 1024).await {
                            return Some(bytes);
                        }
                    }
                }
                None
            }
        });
        let results = tokio::select! {
            biased;
            _ = state.wait_cancelled() => return false,
            r = futures_util::future::join_all(futs) => r,
        };
        for part in results {
            let Some(p) = part else {
                return false;
            };
            let stripped = strip_leading_id3(&p);
            if raw.len().saturating_add(stripped.len()) > cap {
                // Never persist a truncated HLS MP3 mix to disk cache.
                state
                    .head_fallback
                    .store(true, std::sync::atomic::Ordering::Release);
                return false;
            }
            raw.extend_from_slice(stripped);
        }
    }
    if raw.is_empty() || state.is_cancelled() {
        return false;
    }
    let repaired = repair_hls_mp3_bytes(&raw);
    if repaired.is_empty() || (repaired.len() as u64) > max_bytes.min(MAX_PROXY_FILE_BYTES) {
        state
            .head_fallback
            .store(true, std::sync::atomic::Ordering::Release);
        return false;
    }

    let Ok(mut file) = tokio::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&state.temp_path)
        .await
    else {
        return false;
    };
    let total = repaired.len() as u64;
    state.set_ctype("audio/mpeg".to_string());
    state
        .total
        .store(total, std::sync::atomic::Ordering::Release);
    if write_prefetch_slice(&mut file, state, &repaired)
        .await
        .is_err()
    {
        close_file_sync(file).await;
        if state.written.load(std::sync::atomic::Ordering::Acquire) == 0 {
            let _ = std::fs::remove_file(&state.temp_path);
        }
        return false;
    }
    flush_and_close_file(file).await.is_ok()
}

async fn prefetch_youtube_into(
    state: &std::sync::Arc<PrefetchState>,
    source: &str,
    id: &str,
    max_bytes: u64,
) -> YtPrefetchOutcome {
    let src_owned = source.to_string();
    let id_owned = id.to_string();
    prefetch_youtube_into_with_resolver(state, source, id, max_bytes, move |fresh| {
        let s = src_owned.clone();
        let i = id_owned.clone();
        async move {
            tokio::time::timeout(Duration::from_secs(12), resolve(&s, &i, fresh))
                .await
                .ok()
                .and_then(|r| r.ok())
        }
    })
    .await
}

async fn prefetch_youtube_into_with_resolver<R, RFut>(
    state: &std::sync::Arc<PrefetchState>,
    source: &str,
    id: &str,
    max_bytes: u64,
    mut resolve_fn: R,
) -> YtPrefetchOutcome
where
    R: FnMut(bool) -> RFut,
    RFut: std::future::Future<Output = Option<Resolved>>,
{
    const CHUNK: u64 = 1 << 20;
    const INITIAL_TRIES: u32 = 3;
    const CHUNK_TRIES: u32 = 3;
    const MAX_TOTAL_RETRIES: u32 = 12;

    let eff_key = format!("{source}:{id}");
    let mut r_opt = tokio::select! {
        biased;
        _ = state.wait_cancelled() => return YtPrefetchOutcome::Cancelled,
        r = resolve_fn(false) => r,
    };

    let mut file: Option<tokio::fs::File> = None;
    let mut pos = 0u64;
    let mut total_opt: Option<u64> = None;
    let mut refreshed_initial = false;
    let mut fails = 0u32;
    let mut total_retries = 0u32;

    // Seed from CHUNK0_CACHE if already warmed.
    if let Some((total, ctype, cached)) = chunk0_get(&eff_key) {
        if total > max_bytes {
            return YtPrefetchOutcome::HeadFallback;
        }
        if total > 0 && !cached.is_empty() {
            let Ok(mut f) = tokio::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&state.temp_path)
                .await
            else {
                return YtPrefetchOutcome::Failed;
            };
            state.set_ctype(ctype);
            state
                .total
                .store(total, std::sync::atomic::Ordering::Release);
            total_opt = Some(total);
            let take = (cached.len() as u64).min(total) as usize;
            match write_prefetch_slice(&mut f, state, &cached[..take]).await {
                Ok(n) => {
                    pos = n;
                    file = Some(f);
                }
                Err(_) => {
                    close_file_sync(f).await;
                    return YtPrefetchOutcome::Failed;
                }
            }
        }
    }

    while total_opt.is_none_or(|t| pos < t) {
        if state.is_cancelled() {
            if let Some(f) = file.take() {
                close_file_sync(f).await;
            }
            return YtPrefetchOutcome::Cancelled;
        }
        let max_tries = if file.is_some() {
            CHUNK_TRIES
        } else {
            INITIAL_TRIES
        };
        if fails >= max_tries || total_retries >= MAX_TOTAL_RETRIES {
            break;
        }
        let Some(r) = r_opt.as_ref() else {
            if !refreshed_initial {
                refreshed_initial = true;
                r_opt = tokio::select! {
                    biased;
                    _ = state.wait_cancelled() => {
                        if let Some(f) = file.take() { close_file_sync(f).await; }
                        return YtPrefetchOutcome::Cancelled;
                    }
                    r = resolve_fn(true) => r,
                };
                if r_opt.is_some() {
                    continue;
                }
            }
            break;
        };

        #[cfg(test)]
        let client = if is_loopback_url(&r.url) {
            LOCAL_HTTP.clone()
        } else {
            http()
        };
        #[cfg(not(test))]
        let client = {
            if !reqwest::Url::parse(&r.url).is_ok_and(|u| is_safe_redirect_url(&u)) {
                if let Some(f) = file.take() {
                    close_file_sync(f).await;
                }
                return YtPrefetchOutcome::Failed;
            }
            http()
        };

        let to = total_opt.map_or(
            pos.saturating_add(CHUNK - 1),
            |t| pos.saturating_add(CHUNK - 1).min(t.saturating_sub(1)),
        );
        let mut req = client
            .get(&r.url)
            .header(reqwest::header::RANGE, format!("bytes={pos}-{to}"));
        if let Some(ua) = &r.user_agent {
            req = req.header(reqwest::header::USER_AGENT, ua);
        }

        let send_budget = if file.is_some() {
            Duration::from_secs(12)
        } else {
            Duration::from_secs(6)
        };
        let up = tokio::select! {
            biased;
            _ = state.wait_cancelled() => {
                if let Some(f) = file.take() { close_file_sync(f).await; }
                return YtPrefetchOutcome::Cancelled;
            }
            res = tokio::time::timeout(send_budget, req.send()) => match res {
                Ok(Ok(up)) => up,
                _ => {
                    fails += 1;
                    total_retries += 1;
                    if file.is_none() && !refreshed_initial {
                        refreshed_initial = true;
                        let fresh = tokio::select! {
                            biased;
                            _ = state.wait_cancelled() => return YtPrefetchOutcome::Cancelled,
                            r = resolve_fn(true) => r,
                        };
                        if let Some(fresh) = fresh {
                            r_opt = Some(fresh);
                        }
                    }
                    continue;
                }
            }
        };

        let code = up.status().as_u16();
        if matches!(code, 403 | 410 | 429)
            || up.status().is_server_error()
            || (file.is_none() && code >= 400 && code != 416)
        {
            fails += 1;
            total_retries += 1;
            if let Some(fresh) = tokio::select! {
                biased;
                _ = state.wait_cancelled() => {
                    if let Some(f) = file.take() { close_file_sync(f).await; }
                    return YtPrefetchOutcome::Cancelled;
                }
                r = resolve_fn(true) => r,
            } {
                r_opt = Some(fresh);
            }
            continue;
        }

        if file.is_none() {
            let parsed_cr = up
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .and_then(parse_content_range);
            let ctype = up
                .headers()
                .get("content-type")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("audio/mp4")
                .to_string();

            if code == 206 {
                let Some((cr_start, _, total)) = parsed_cr else {
                    fails += 1;
                    total_retries += 1;
                    continue;
                };
                if cr_start != 0 || total == 0 {
                    fails += 1;
                    total_retries += 1;
                    continue;
                }
                // Oversize track (> max_bytes): warm up to 1 MiB into CHUNK0_CACHE and stop!
                if total > max_bytes {
                    let head_bytes = tokio::select! {
                        biased;
                        _ = state.wait_cancelled() => return YtPrefetchOutcome::Cancelled,
                        b = tokio::time::timeout(Duration::from_secs(8), read_response_bounded(up, 1024 * 1024)) => {
                            b.ok().flatten()
                        }
                    };
                    if let Some(bytes) = head_bytes.filter(|b| !b.is_empty()) {
                        chunk0_put(eff_key.clone(), total, ctype, bytes);
                    }
                    return YtPrefetchOutcome::HeadFallback;
                }

                let mut body = up.bytes_stream();
                let first_chunk = loop {
                    let item = tokio::select! {
                        biased;
                        _ = state.wait_cancelled() => return YtPrefetchOutcome::Cancelled,
                        r = tokio::time::timeout(Duration::from_secs(6), body.next()) => r,
                    };
                    match item {
                        Ok(Some(Ok(b))) if b.is_empty() => continue,
                        Ok(Some(Ok(b))) => break Some(b),
                        _ => break None,
                    }
                };
                let Some(first_chunk) = first_chunk else {
                    fails += 1;
                    total_retries += 1;
                    if !refreshed_initial {
                        refreshed_initial = true;
                        let fresh = tokio::select! {
                            biased;
                            _ = state.wait_cancelled() => return YtPrefetchOutcome::Cancelled,
                            r = resolve_fn(true) => r,
                        };
                        if let Some(fresh) = fresh {
                            r_opt = Some(fresh);
                        }
                    }
                    continue;
                };

                let Ok(mut f) = tokio::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&state.temp_path)
                    .await
                else {
                    return YtPrefetchOutcome::Failed;
                };
                state.set_ctype(ctype);
                state
                    .total
                    .store(total, std::sync::atomic::Ordering::Release);
                total_opt = Some(total);

                let rem0 = total.saturating_sub(pos);
                let take0 = (first_chunk.len() as u64).min(rem0) as usize;
                match write_prefetch_slice(&mut f, state, &first_chunk[..take0]).await {
                    Ok(n) => pos = n,
                    Err(_) => {
                        close_file_sync(f).await;
                        if state.written.load(std::sync::atomic::Ordering::Acquire) == 0 {
                            let _ = std::fs::remove_file(&state.temp_path);
                        }
                        return YtPrefetchOutcome::Failed;
                    }
                }
                let before = pos;
                let target_to = to.min(total.saturating_sub(1));
                while pos <= target_to {
                    let item = tokio::select! {
                        biased;
                        _ = state.wait_cancelled() => {
                            close_file_sync(f).await;
                            return YtPrefetchOutcome::Cancelled;
                        }
                        r = tokio::time::timeout(Duration::from_secs(15), body.next()) => r,
                    };
                    let Ok(Some(Ok(chunk))) = item else { break };
                    let rem = total.saturating_sub(pos);
                    let take = (chunk.len() as u64).min(rem) as usize;
                    if take == 0 {
                        break;
                    }
                    match write_prefetch_slice(&mut f, state, &chunk[..take]).await {
                        Ok(n) => pos = n,
                        Err(_) => {
                            close_file_sync(f).await;
                            return YtPrefetchOutcome::Failed;
                        }
                    }
                }
                file = Some(f);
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

            if code == 200 {
                let Some(total) = up.content_length().filter(|&n| n > 0) else {
                    fails += 1;
                    total_retries += 1;
                    continue;
                };
                if total > max_bytes {
                    let head_bytes = tokio::select! {
                        biased;
                        _ = state.wait_cancelled() => return YtPrefetchOutcome::Cancelled,
                        b = tokio::time::timeout(Duration::from_secs(8), read_response_prefix(up, 1024 * 1024)) => {
                            b.ok().flatten()
                        }
                    };
                    if let Some(bytes) = head_bytes.filter(|b| !b.is_empty()) {
                        chunk0_put(eff_key.clone(), total, ctype, bytes);
                    }
                    return YtPrefetchOutcome::HeadFallback;
                }
                let mut body = up.bytes_stream();
                let first_chunk = loop {
                    let item = tokio::select! {
                        biased;
                        _ = state.wait_cancelled() => return YtPrefetchOutcome::Cancelled,
                        r = tokio::time::timeout(Duration::from_secs(6), body.next()) => r,
                    };
                    match item {
                        Ok(Some(Ok(b))) if b.is_empty() => continue,
                        Ok(Some(Ok(b))) => break Some(b),
                        _ => break None,
                    }
                };
                let Some(first_chunk) = first_chunk else {
                    fails += 1;
                    total_retries += 1;
                    continue;
                };
                let Ok(mut f) = tokio::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&state.temp_path)
                    .await
                else {
                    return YtPrefetchOutcome::Failed;
                };
                state.set_ctype(ctype);
                state
                    .total
                    .store(total, std::sync::atomic::Ordering::Release);
                total_opt = Some(total);
                let take0 = (first_chunk.len() as u64).min(total) as usize;
                match write_prefetch_slice(&mut f, state, &first_chunk[..take0]).await {
                    Ok(n) => pos = n,
                    Err(_) => {
                        close_file_sync(f).await;
                        return YtPrefetchOutcome::Failed;
                    }
                }
                while pos < total {
                    let item = tokio::select! {
                        biased;
                        _ = state.wait_cancelled() => {
                            close_file_sync(f).await;
                            return YtPrefetchOutcome::Cancelled;
                        }
                        r = tokio::time::timeout(Duration::from_secs(15), body.next()) => r,
                    };
                    let Ok(Some(Ok(chunk))) = item else { break };
                    let rem = total.saturating_sub(pos);
                    let take = (chunk.len() as u64).min(rem) as usize;
                    if take == 0 {
                        break;
                    }
                    match write_prefetch_slice(&mut f, state, &chunk[..take]).await {
                        Ok(n) => pos = n,
                        Err(_) => {
                            close_file_sync(f).await;
                            return YtPrefetchOutcome::Failed;
                        }
                    }
                }
                file = Some(f);
                break;
            }

            fails += 1;
            total_retries += 1;
            continue;
        }

        // Continuation chunks strictly require 206 starting at `pos` (prevents 200 HTML splice).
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
            if let Some(fresh) = tokio::select! {
                biased;
                _ = state.wait_cancelled() => {
                    if let Some(f) = file.take() { close_file_sync(f).await; }
                    return YtPrefetchOutcome::Cancelled;
                }
                r = resolve_fn(true) => r,
            } {
                r_opt = Some(fresh);
            }
            continue;
        }
        let Some(total) = total_opt else { break };
        let f = file.as_mut().expect("prefetch file open");
        let mut body = up.bytes_stream();
        let before = pos;
        let target_to = to.min(total.saturating_sub(1));
        while pos <= target_to {
            let item = tokio::select! {
                biased;
                _ = state.wait_cancelled() => {
                    if let Some(f) = file.take() { close_file_sync(f).await; }
                    return YtPrefetchOutcome::Cancelled;
                }
                r = tokio::time::timeout(Duration::from_secs(15), body.next()) => r,
            };
            let Ok(Some(Ok(chunk))) = item else { break };
            let rem = total.saturating_sub(pos);
            let take = (chunk.len() as u64).min(rem) as usize;
            if take == 0 {
                break;
            }
            match write_prefetch_slice(f, state, &chunk[..take]).await {
                Ok(n) => pos = n,
                Err(_) => {
                    if let Some(f) = file.take() {
                        close_file_sync(f).await;
                    }
                    return YtPrefetchOutcome::Failed;
                }
            }
        }
        if pos > target_to {
            fails = 0;
        } else {
            total_retries += 1;
            if pos == before {
                fails += 1;
            }
        }
    }

    if let Some(f) = file.take() {
        if total_opt.is_some_and(|t| t > 0 && pos == t) {
            if flush_and_close_file(f).await.is_ok() {
                return YtPrefetchOutcome::Done;
            }
            return YtPrefetchOutcome::Failed;
        }
        close_file_sync(f).await;
        return YtPrefetchOutcome::Failed;
    }

    YtPrefetchOutcome::Byte0Failed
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
                match tokio::time::timeout(Duration::from_secs(12), resolve(&s, &i, fresh)).await {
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
    const CHUNK_DEFAULT: u64 = 1 << 20;
    const CHUNK_SLOW: u64 = 256 * 1024;
    const CHUNK_MID: u64 = 512 * 1024;
    const INITIAL_TRIES: u32 = 3;
    const TRIES: u32 = 8;
    const MAX_PROTOCOL_MISMATCHES: u32 = 3;
    const MAX_TOTAL_RETRIES: u32 = 32;
    // Cumulative base backoff across 8 mid-stream failures = 14.25s (+ jitter -> ~15s),
    // riding out >= 12s mobile/Wi-Fi blackouts instead of burning 4 tries in <50ms.
    const MID_BACKOFF_MS: [u64; 8] = [250, 500, 1000, 1500, 2000, 2500, 3000, 3500];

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
    let mut last_resolve_at = Instant::now();
    let (mut start, mut want_end, mut suffix_len) = match parsed_range {
        ParsedRange::Span(s, e) => (s, e, None),
        ParsedRange::Suffix(n) => {
            tee = None;
            (0, None, Some(n))
        }
    };
    let mut pos = start;
    let mut end = want_end; // known after the first piece
    let mut expected_total: Option<u64> = None;
    let mut head_sent = false;
    let mut fails = 0u32;
    let mut protocol_mismatches = 0u32;
    let mut total_retries = 0u32;
    let mut refreshed_initial = false;
    let mut chunk_size = CHUNK_DEFAULT;
    let mut fast_chunks_streak = 0u32;

    let backoff_mid = |fail_count: u32| -> Duration {
        let idx = fail_count.saturating_sub(1) as usize;
        let base = MID_BACKOFF_MS[idx.min(MID_BACKOFF_MS.len() - 1)];
        let jitter = rand::random::<u64>() % (base / 5).max(40);
        Duration::from_millis(base + jitter)
    };

    if suffix_len.is_none() && pos == 0 {
        let cur_url = r_opt.as_ref().map(|r| r.url.as_str());
        if let Some((total, ctype, cached)) =
            chunk0_get_validated(&format!("{source}:{id}"), cur_url)
        {
            if let Some(max_last) = total.checked_sub(1) {
                if start < total && (cached.len() as u64) <= total {
                    let last = want_end.map_or(max_last, |w| w.min(max_last));
                    if let Some(len) = last.checked_sub(start).and_then(|d| d.checked_add(1)) {
                        end = Some(last);
                        expected_total = Some(total);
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
        if fails >= max_tries
            || protocol_mismatches >= MAX_PROTOCOL_MISMATCHES
            || total_retries >= MAX_TOTAL_RETRIES
        {
            break;
        }
        let Some(r) = r_opt.as_ref() else {
            if !refreshed_initial || (head_sent && last_resolve_at.elapsed() >= Duration::from_secs(1))
            {
                refreshed_initial = true;
                last_resolve_at = Instant::now();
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
            if head_sent {
                fails += 1;
                total_retries += 1;
                if fails < max_tries && total_retries < MAX_TOTAL_RETRIES {
                    tokio::time::sleep(backoff_mid(fails)).await;
                    continue;
                }
            }
            break;
        };
        let (req_from, to) = if suffix_len.is_some() && !head_sent {
            (0u64, 0u64) // probe total length first via bytes=0-0
        } else {
            let chunk_end = pos.saturating_add(chunk_size - 1);
            (pos, end.map_or(chunk_end, |e| e.min(chunk_end)))
        };
        #[cfg(test)]
        let client = if is_loopback_url(&r.url) { LOCAL_HTTP.clone() } else { http() };
        #[cfg(not(test))]
        let client = {
            if !reqwest::Url::parse(&r.url).is_ok_and(|u| is_safe_redirect_url(&u)) {
                last_err = "blocked upstream stream url".to_string();
                break;
            }
            http()
        };
        let mut req = client
            .get(&r.url)
            .header(reqwest::header::RANGE, format!("bytes={req_from}-{to}"));
        if let Some(ua) = &r.user_agent {
            req = req.header(reqwest::header::USER_AGENT, ua);
        }
        let send_budget = if head_sent { chunk_head_timeout } else { first_head_timeout };
        let chunk_started = Instant::now();
        let up = match tokio::time::timeout(send_budget, req.send()).await {
            Ok(Ok(up)) => up,
            Ok(Err(e)) => {
                fails += 1;
                total_retries += 1;
                chunk_size = CHUNK_SLOW;
                fast_chunks_streak = 0;
                last_status = None;
                last_err = format_err_chain(&e);
                if head_sent {
                    if fails < max_tries && total_retries < MAX_TOTAL_RETRIES {
                        tokio::time::sleep(backoff_mid(fails)).await;
                        if last_resolve_at.elapsed() >= Duration::from_secs(1) {
                            last_resolve_at = Instant::now();
                            match resolve_fn(true).await {
                                Ok(fresh) => r_opt = Some(fresh),
                                Err(re) if !re.is_empty() => last_err = re,
                                Err(_) => {}
                            }
                        }
                    }
                } else if !refreshed_initial {
                    refreshed_initial = true;
                    last_resolve_at = Instant::now();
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
                chunk_size = CHUNK_SLOW;
                fast_chunks_streak = 0;
                last_status = None;
                last_err = "upstream request timed out before headers".to_string();
                if !head_sent {
                    had_byte0_stall = true;
                    if !refreshed_initial {
                        refreshed_initial = true;
                        last_resolve_at = Instant::now();
                        match resolve_fn(true).await {
                            Ok(fresh) => r_opt = Some(fresh),
                            Err(re) if !re.is_empty() => last_err = re,
                            Err(_) => {}
                        }
                    }
                } else if fails < max_tries && total_retries < MAX_TOTAL_RETRIES {
                    tokio::time::sleep(backoff_mid(fails)).await;
                    if last_resolve_at.elapsed() >= Duration::from_secs(1) {
                        last_resolve_at = Instant::now();
                        match resolve_fn(true).await {
                            Ok(fresh) => r_opt = Some(fresh),
                            Err(re) if !re.is_empty() => last_err = re,
                            Err(_) => {}
                        }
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
            chunk_size = CHUNK_SLOW;
            fast_chunks_streak = 0;
            last_status = Some(code);
            let body = read_bounded_body_snippet(up, 256).await;
            last_err = if body.is_empty() {
                format!("upstream HTTP {code}")
            } else {
                format!("upstream HTTP {code}: {body}")
            };
            if head_sent && fails < max_tries && total_retries < MAX_TOTAL_RETRIES {
                tokio::time::sleep(backoff_mid(fails)).await;
            }
            last_resolve_at = Instant::now();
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
                    expected_total = Some(total);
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
                            last_resolve_at = Instant::now();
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
                    last_resolve_at = Instant::now();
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
                    last_resolve_at = Instant::now();
                    if let Ok(fresh) = resolve_fn(true).await {
                        r_opt = Some(fresh);
                    }
                }
                continue;
            };
            end = Some(last);
            expected_total = Some(total);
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
                match tokio::time::timeout(chunk_read_timeout, body.next()).await {
                    Ok(Some(Ok(chunk))) => {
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
                    Ok(Some(Err(e))) => {
                        last_err = format_err_chain(&e);
                        break;
                    }
                    Ok(None) => break,
                    Err(_) => {
                        last_err = "upstream chunk body read timed out".to_string();
                        break;
                    }
                }
            }
            let target_to = to.min(last);
            let delivered = pos.saturating_sub(req_from);
            let elapsed_ms = chunk_started.elapsed().as_millis().max(1) as u64;
            if pos > target_to {
                fails = 0;
                protocol_mismatches = 0;
                let bytes_per_sec = delivered.saturating_mul(1000) / elapsed_ms;
                if bytes_per_sec < 128 * 1024 {
                    chunk_size = CHUNK_SLOW;
                    fast_chunks_streak = 0;
                }
            } else {
                chunk_size = CHUNK_SLOW;
                fast_chunks_streak = 0;
                total_retries += 1;
                if pos == before {
                    fails += 1;
                }
            }
            continue;
        }
        // Once headers have been sent to the player, strictly require 206 Partial Content
        // whose Content-Range begins at `pos` AND matches `expected_total` (if known) so
        // 200 OK / 404 / error HTML or a mismatched format can never be spliced into audio.
        let cr_ok = code == 206
            && up
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .and_then(parse_content_range)
                .is_some_and(|(cr_start, _, cr_total)| {
                    cr_start == pos && expected_total.is_none_or(|exp| exp == cr_total)
                });
        if !cr_ok {
            protocol_mismatches += 1;
            fails += 1;
            total_retries += 1;
            chunk_size = CHUNK_SLOW;
            fast_chunks_streak = 0;
            last_status = Some(code);
            last_err = format!("unexpected continuation HTTP {code} at offset {pos}");
            if protocol_mismatches < MAX_PROTOCOL_MISMATCHES
                && fails < max_tries
                && total_retries < MAX_TOTAL_RETRIES
            {
                tokio::time::sleep(Duration::from_millis(150)).await;
                last_resolve_at = Instant::now();
                if let Ok(fresh) = resolve_fn(true).await {
                    r_opt = Some(fresh);
                }
            }
            continue;
        }
        let Some(last) = end else {
            break;
        };
        let mut body = up.bytes_stream();
        let before = pos;
        let mut mid_read_err = false;
        while pos <= last {
            match tokio::time::timeout(chunk_read_timeout, body.next()).await {
                Ok(Some(Ok(chunk))) => {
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
                Ok(Some(Err(e))) => {
                    last_err = format_err_chain(&e);
                    mid_read_err = true;
                    break;
                }
                Ok(None) => break,
                Err(_) => {
                    last_err = "upstream continuation chunk timed out".to_string();
                    mid_read_err = true;
                    break;
                }
            }
        }
        let target_to = to.min(last);
        let delivered = pos.saturating_sub(before);
        let elapsed_ms = chunk_started.elapsed().as_millis().max(1) as u64;
        if pos > target_to {
            fails = 0;
            protocol_mismatches = 0;
            let bytes_per_sec = delivered.saturating_mul(1000) / elapsed_ms;
            if bytes_per_sec < 128 * 1024 {
                chunk_size = CHUNK_SLOW;
                fast_chunks_streak = 0;
            } else if bytes_per_sec >= 256 * 1024 {
                fast_chunks_streak += 1;
                if fast_chunks_streak >= 2 {
                    chunk_size = match chunk_size {
                        CHUNK_SLOW => CHUNK_MID,
                        _ => CHUNK_DEFAULT,
                    };
                    fast_chunks_streak = 0;
                }
            }
        } else {
            chunk_size = CHUNK_SLOW;
            fast_chunks_streak = 0;
            total_retries += 1;
            if pos == before || mid_read_err {
                fails += 1;
                if fails < max_tries && total_retries < MAX_TOTAL_RETRIES {
                    tokio::time::sleep(backoff_mid(fails)).await;
                    if last_resolve_at.elapsed() >= Duration::from_secs(1) {
                        last_resolve_at = Instant::now();
                        if let Ok(fresh) = resolve_fn(true).await {
                            r_opt = Some(fresh);
                        }
                    }
                }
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
    let finished_ok = end.is_some_and(|e| e.checked_add(1) == Some(pos));
    if !finished_ok {
        let err_detail = if last_err.is_empty() {
            format!("stream interrupted mid-track at offset {pos}")
        } else {
            last_err
        };
        let err_code = classify_error_code(source, last_status, &err_detail, false);
        record_proxy_err(orig_source, orig_id, err_code, &err_detail);
    }
    if let Some(t) = tee.take() {
        t.finish(start == 0 && head_sent && finished_ok);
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
    if let Some(cdir) = cache_dir() {
        prune_orphaned_prefetch_files(&cdir);
    }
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

/// Promotes a cached audio file into the offline downloads directory WITHOUT unlinking
/// or renaming the cache file out from under active Linux/desktop playback: prefers a
/// zero-copy `hard_link` and falls back to an atomic temp-file copy across filesystems.
fn promote_cached_to_offline(cached: &std::path::Path, dst: &std::path::Path) -> bool {
    if let Some(parent) = dst.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if std::fs::hard_link(cached, dst).is_ok() {
        return true;
    }
    if non_empty_file(dst.to_path_buf()).is_some() {
        return true;
    }
    let seq = DOWNLOAD_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = sibling_temp_path(dst, "part", seq);
    if std::fs::copy(cached, &tmp).is_ok() {
        if atomic_replace_file(&tmp, dst).is_ok() {
            return true;
        }
    }
    let _ = std::fs::remove_file(&tmp);
    false
}

/// Downloads the whole track for offline listening (through the proxy itself, so
/// HLS / YouTube are handled the same way playback does).
pub async fn download(source: String, id: String) -> anyhow::Result<()> {
    let path = offline_path(&source, &id).ok_or_else(|| anyhow::anyhow!("папка загрузок не задана"))?;
    if offline_file(&source, &id).is_some() {
        return Ok(());
    }
    if let Some(cached) = cache_file(&source, &id) {
        if promote_cached_to_offline(&cached, &path) {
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
            if written.saturating_add(chunk.len() as u64) > MAX_PROXY_FILE_BYTES {
                anyhow::bail!("audio download exceeds 256 MiB limit");
            }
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
    written: u64,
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
        Some(Tee { file: Some(file), tmp, dst, written: 0 })
    }

    fn write(&mut self, b: &[u8]) {
        use std::io::Write;
        if let Some(f) = self.file.as_mut() {
            let next_len = self.written.saturating_add(b.len() as u64);
            if next_len > MAX_PROXY_FILE_BYTES || f.write_all(b).is_err() {
                self.file = None; // oversize or disk full: keep playing, abort caching
            } else {
                self.written = next_len;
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

fn active_prefetch_paths() -> std::collections::HashSet<std::path::PathBuf> {
    let map = PREFETCH_INFLIGHT.lock().unwrap_or_else(|p| p.into_inner());
    map.values()
        .filter(|st| !st.finalized.load(std::sync::atomic::Ordering::Acquire))
        .map(|st| st.temp_path.clone())
        .collect()
}

fn prune_orphaned_prefetch_files(dir: &std::path::Path) {
    let active = active_prefetch_paths();
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(name_str) = name.to_str() else { continue };
        if !is_prefetch_temp_file(name_str) {
            continue;
        }
        let path = e.path();
        if active.contains(&path) {
            continue;
        }
        let _ = std::fs::remove_file(path);
    }
}

fn prune_stale_temp_files(dir: &std::path::Path, min_age: Option<Duration>) {
    let active = active_prefetch_paths();
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    let now = std::time::SystemTime::now();
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(name_str) = name.to_str() else { continue };
        if !is_temp_cache_file(name_str) {
            continue;
        }
        let path = e.path();
        if active.contains(&path) {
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
        let _ = std::fs::remove_file(path);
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
    invalidate_all_prefetches();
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
        .retain(|k, _| {
            !k.starts_with("youtube:") && !k.starts_with("spotify:") && !k.starts_with("catalog:")
        });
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
    if !segments.iter().all(|u| hls_url_ok(u)) {
        return None;
    }
    let _buf_permit = BUFFER_WORK_SEM.acquire().await.ok()?;
    // Download in ordered batches of 6 with 3x per-segment jittered retries and enforce
    // the 25 MiB cap DURING download so we never buffer an entire long mix before checking.
    let mut raw = Vec::new();
    'batches: for batch in segments.chunks(6) {
        let futs = batch.iter().map(|u| {
            let u = u.clone();
            async move { fetch_hls_segment_with_retry(&u, 4 * 1024 * 1024).await.ok() }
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
            if let Ok(_buf_permit) = BUFFER_WORK_SEM.try_acquire() {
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

pub(crate) fn is_allowed_art_host(host: &str) -> bool {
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

/// Validates deterministic catalog IDs matching `^[a-z]{2}:[A-Za-z0-9_:-]{1,96}$`
/// (e.g. `dz:12345`, `it:1554197256`, `ym:123:456`, `sp:<id>`, `cu:<aid>:<idx>`, `yt:<bid>:<idx>`).
pub(crate) fn is_valid_catalog_id(id: &str) -> bool {
    let b = id.as_bytes();
    if b.len() < 4 || b.len() > 99 {
        return false;
    }
    if !b[0].is_ascii_lowercase() || !b[1].is_ascii_lowercase() || b[2] != b':' {
        return false;
    }
    let rest = &b[3..];
    !rest.is_empty()
        && rest.len() <= 96
        && rest
            .iter()
            .all(|c| c.is_ascii_alphanumeric() || matches!(*c, b'_' | b':' | b'-'))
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
        "catalog" => is_valid_catalog_id(id),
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
        for bad in [
            "https://d1234.cloudfront.net/seg.mp3",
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

        // SSRF literal IP & internal suffix checks in is_safe_redirect_url.
        for bad_redir in [
            "https://[64:ff9b::100.64.0.1]/x",
            "https://[64:ff9b:1::1]/x",
            "https://[::127.0.0.1]/x",
            "https://[fec0::1]/x",
            "https://[2002:7f00:1::]/x",
            "https://[2001::1]/x",
            "https://198.18.0.1/x",
            "https://192.0.0.1/x",
            "https://192.88.99.1/x",
            "https://240.0.0.1/x",
            "https://mybox.ts.net/x",
            "https://nas.lan/x",
            "https://router.home/x",
        ] {
            let u = reqwest::Url::parse(bad_redir).unwrap();
            assert!(!is_safe_redirect_url(&u), "expected {bad_redir} to be blocked");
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

            // POST /rpc: missing token -> 403
            let mut s5 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s5.write_all(
                format!(
                    "POST /rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: 17\r\n\r\n{{\"enabled\":false}}"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r5 = Vec::new();
            s5.read_to_end(&mut r5).await.unwrap();
            assert!(String::from_utf8_lossy(&r5).starts_with("HTTP/1.1 403"));

            // POST /rpc: DNS rebinding Host -> 403 even with valid token
            let mut s6 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s6.write_all(
                format!(
                    "POST /rpc HTTP/1.1\r\nHost: evil.example:{port}\r\nX-Poly-Token: {tok}\r\nContent-Type: application/json\r\nContent-Length: 17\r\n\r\n{{\"enabled\":false}}"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r6 = Vec::new();
            s6.read_to_end(&mut r6).await.unwrap();
            assert!(String::from_utf8_lossy(&r6).starts_with("HTTP/1.1 403"));

            // GET /rpc -> 405 Method Not Allowed
            let mut s7 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s7.write_all(
                format!("GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Poly-Token: {tok}\r\n\r\n")
                    .as_bytes(),
            )
            .await
            .unwrap();
            let mut r7 = Vec::new();
            s7.read_to_end(&mut r7).await.unwrap();
            assert!(String::from_utf8_lossy(&r7).starts_with("HTTP/1.1 405"));

            // POST /rpc: wrong Content-Type -> 415
            let mut s8 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s8.write_all(
                format!(
                    "POST /rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Poly-Token: {tok}\r\nContent-Type: text/plain\r\nContent-Length: 17\r\n\r\n{{\"enabled\":false}}"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r8 = Vec::new();
            s8.read_to_end(&mut r8).await.unwrap();
            assert!(String::from_utf8_lossy(&r8).starts_with("HTTP/1.1 415"));

            // POST /rpc: body > 8192 bytes -> 413
            let mut s9 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s9.write_all(
                format!(
                    "POST /rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Poly-Token: {tok}\r\nContent-Type: application/json\r\nContent-Length: 9000\r\n\r\n"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r9 = Vec::new();
            s9.read_to_end(&mut r9).await.unwrap();
            assert!(String::from_utf8_lossy(&r9).starts_with("HTTP/1.1 413"));

            // POST /rpc: valid authenticated Content-Length request -> 200 {"ok":true}
            let valid_body = r#"{"enabled":false,"hide_on_pause":true,"playing":false,"title":"","artist":"","artwork":null,"source":"","id":"","position_ms":0,"duration_ms":0}"#;
            let mut s10 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s10.write_all(
                format!(
                    "POST /rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Poly-Token: {tok}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\n\r\n{valid_body}",
                    valid_body.len()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r10 = Vec::new();
            s10.read_to_end(&mut r10).await.unwrap();
            let r10_str = String::from_utf8_lossy(&r10);
            assert!(r10_str.starts_with("HTTP/1.1 200 OK"), "got: {r10_str}");
            assert!(r10_str.ends_with("{\"ok\":true}"), "got: {r10_str}");

            // POST /rpc: valid authenticated chunked transfer-encoding -> 200 {"ok":true}
            let chunk = r#"{"enabled":false}"#;
            let mut s11 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s11.write_all(
                format!(
                    "POST /rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Poly-Token: {tok}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{chunk}\r\n0\r\n\r\n",
                    chunk.len()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r11 = Vec::new();
            s11.read_to_end(&mut r11).await.unwrap();
            let r11_str = String::from_utf8_lossy(&r11);
            assert!(r11_str.starts_with("HTTP/1.1 200 OK"), "got: {r11_str}");
            assert!(r11_str.ends_with("{\"ok\":true}"), "got: {r11_str}");

            // POST /rpc: invalid JSON -> 400
            let mut s12 = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            s12.write_all(
                format!(
                    "POST /rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Poly-Token: {tok}\r\nContent-Type: application/json\r\nContent-Length: 4\r\n\r\n{{bad"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            let mut r12 = Vec::new();
            s12.read_to_end(&mut r12).await.unwrap();
            assert!(String::from_utf8_lossy(&r12).starts_with("HTTP/1.1 400"));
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
            // Old pre-playback timeout error was cleared on chunk 0, and mid-stream abort
            // recorded the new continuation-200 error instead of leaving `/e/` empty!
            let err = get_proxy_err("spotify", "orig_sp_err_clear_1")
                .expect("mid-stream abort must record proxy error for /e/");
            assert_ne!(err.1, "old err");
            assert!(
                err.1.contains("unexpected continuation HTTP 200"),
                "unexpected mid-stream error detail: {err:?}"
            );
        });
    }

    #[test]
    fn localhost_proxy_rejects_cross_origin_bad_host_and_bad_token() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tok = PROXY_TOKEN.as_str();
            let valid_path = format!("/m/{tok}/youtube/64656d6f");
            let cases = [
                format!("GET {valid_path} HTTP/1.1\r\nHost: 127.0.0.1:{{PORT}}\r\nOrigin: https://evil.example\r\n\r\n"),
                format!("GET {valid_path} HTTP/1.1\r\nHost: 127.0.0.1:{{PORT}}\r\nSec-Fetch-Site: cross-site\r\n\r\n"),
                format!("GET {valid_path} HTTP/1.1\r\nHost: 127.0.0.1:{{PORT}}\r\nReferer: https://evil.example/page\r\n\r\n"),
                format!("GET {valid_path} HTTP/1.1\r\nHost: 127.0.0.1:{{PORT}}\r\nHost: 127.0.0.1:{{PORT}}\r\n\r\n"),
                format!("GET {valid_path} HTTP/1.1\r\nHost: evil.example\r\n\r\n"),
                "GET /m/wrongtoken/youtube/64656d6f HTTP/1.1\r\nHost: 127.0.0.1:{PORT}\r\n\r\n".to_string(),
            ];
            for req_tmpl in cases {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let port = listener.local_addr().unwrap().port();
                let srv = tokio::spawn(async move {
                    let (sock, _) = listener.accept().await.unwrap();
                    let _ = serve(sock).await;
                });
                let mut c = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
                let req = req_tmpl.replace("{PORT}", &port.to_string());
                c.write_all(req.as_bytes()).await.unwrap();
                let mut resp = Vec::new();
                c.read_to_end(&mut resp).await.unwrap();
                srv.await.unwrap();
                let text = String::from_utf8_lossy(&resp);
                assert!(
                    text.starts_with("HTTP/1.1 403 Forbidden"),
                    "expected 403 for `{req}`, got `{text}`"
                );
            }

            // Legitimate request with single loopback Host + valid token succeeds (204).
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let (sock, _) = listener.accept().await.unwrap();
                let _ = serve(sock).await;
            });
            let mut c = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            let ok_req = format!("GET {valid_path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n");
            c.write_all(ok_req.as_bytes()).await.unwrap();
            let mut resp = Vec::new();
            c.read_to_end(&mut resp).await.unwrap();
            srv.await.unwrap();
            let text = String::from_utf8_lossy(&resp);
            assert!(
                text.starts_with("HTTP/1.1 204 No Content"),
                "expected 204 for valid local request, got `{text}`"
            );
        });
    }

    #[test]
    fn ssrf_guard_blocks_nat64_tailscale_and_private_domains() {
        for bad in [
            "https://100.64.0.1/stream",
            "https://[64:ff9b::127.0.0.1]/stream",
            "https://[::127.0.0.1]/stream",
            "https://[fec0::1]/stream",
            "https://198.18.0.1/stream",
            "https://box.ts.net/stream",
            "https://router.lan/stream",
            "https://nas.home/stream",
            "https://2130706433/stream",
        ] {
            let u = reqwest::Url::parse(bad).unwrap();
            assert!(!is_safe_redirect_url(&u), "must block {bad}");
        }
        assert!(!is_allowed_hls_url("https://evil.cloudfront.net/a.m3u8"));
        assert!(is_allowed_hls_url("https://cf-hls-media.sndcdn.com/playlist.m3u8"));
    }
}

#[cfg(test)]
mod prefetch_slice_a_tests {
    use std::sync::atomic::Ordering;
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    use super::*;

    fn unique_test_dir(prefix: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("{prefix}_{}_{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn classify_error_code_maps_non_youtube_transport_drops_to_timeout() {
        let transport_drops = [
            "connection reset by peer",
            "early eof",
            "unexpected eof while reading body",
            "broken pipe",
            "stream failed before first byte",
            "HLS stream assembly failed",
            "HLS AAC layout assembly failed",
            "upstream connection failed",
            "connection closed before message completed",
            "error reading a body from connection",
            "os error 10054",
        ];
        for src in ["soundcloud", "bandcamp", "external"] {
            for msg in transport_drops {
                assert_eq!(
                    classify_error_code(src, None, msg, false),
                    "timeout",
                    "expected {src} + {msg:?} -> timeout"
                );
            }
            // Byte-0 stall on non-YouTube sources is also transient timeout.
            assert_eq!(
                classify_error_code(src, None, "stalled", true),
                "timeout",
                "expected {src} byte-0 stall -> timeout"
            );
        }

        // YouTube transport drops remain `dpi_blocked`.
        assert_eq!(
            classify_error_code("youtube", None, "connection reset by peer", false),
            "dpi_blocked"
        );
        assert_eq!(
            classify_error_code("youtube", None, "stream failed before first byte", true),
            "dpi_blocked"
        );
        // Permanent errors and truly unknown messages remain unaffected.
        assert_eq!(
            classify_error_code("soundcloud", Some(404), "upstream HTTP 404", false),
            "geo_or_unavailable"
        );
        assert_eq!(
            classify_error_code("soundcloud", Some(502), "upstream HTTP 502", false),
            "source_down"
        );
        assert_eq!(
            classify_error_code("soundcloud", None, "something strange happened", false),
            "unknown"
        );
    }

    #[test]
    fn local_ready_file_for_proxy_url_validates_token_touches_lru_and_confines_paths() {
        let base = unique_test_dir("poly_local_ready_test");
        let offline_dir = base.join("offline");
        let cache_dir = base.join("cache");
        let imported_dir = base.join("imported");
        let outside_dir = base.join("outside");
        std::fs::create_dir_all(&offline_dir).unwrap();
        std::fs::create_dir_all(&cache_dir).unwrap();
        std::fs::create_dir_all(&imported_dir).unwrap();
        std::fs::create_dir_all(&outside_dir).unwrap();

        let port = 45678u16;
        let tok = "0123456789abcdef0123456789abcdef";

        // 1) Cache hit returns path and updates LRU mtime.
        let yt_id = "dQw4w9WgXcQ";
        let cached_path = cache_path_in(&cache_dir, "youtube", yt_id);
        std::fs::write(&cached_path, b"ID3\x04\x00cached_audio_bytes").unwrap();
        let old_time = SystemTime::now() - Duration::from_secs(3600);
        {
            let f = std::fs::File::options().append(true).open(&cached_path).unwrap();
            let _ = f.set_modified(old_time);
        }
        let before_mtime = std::fs::metadata(&cached_path).unwrap().modified().unwrap();

        let valid_url = format!(
            "http://127.0.0.1:{port}/t/{tok}/youtube/{}?t=Song&a=Artist",
            hex(yt_id)
        );
        let hit = local_ready_file_for_proxy_url_in(
            &valid_url,
            port,
            tok,
            Some(&offline_dir),
            Some(&cache_dir),
        );
        assert_eq!(hit, Some(cached_path.clone()));
        let after_mtime = std::fs::metadata(&cached_path).unwrap().modified().unwrap();
        assert!(
            after_mtime > before_mtime,
            "expected LRU touch to advance mtime ({before_mtime:?} -> {after_mtime:?})"
        );

        // 2) Offline hit takes precedence over cache.
        let off_path = offline_path_in(&offline_dir, "youtube", yt_id);
        std::fs::write(&off_path, b"ID3\x04\x00offline_audio_bytes").unwrap();
        assert_eq!(
            local_ready_file_for_proxy_url_in(
                &valid_url,
                port,
                tok,
                Some(&offline_dir),
                Some(&cache_dir),
            ),
            Some(off_path)
        );

        // 3) Invalid token, wrong port, wrong host, wrong route, or external URL rejected.
        let bad_cases = [
            format!("http://127.0.0.1:{port}/t/deadbeefdeadbeefdeadbeefdeadbeef/youtube/{}", hex(yt_id)),
            format!("http://127.0.0.1:9999/t/{tok}/youtube/{}", hex(yt_id)),
            format!("http://localhost:{port}/t/{tok}/youtube/{}", hex(yt_id)),
            format!("http://127.0.0.1:{port}/e/{tok}/youtube/{}", hex(yt_id)),
            format!("http://127.0.0.1:{port}/t/{tok}/youtube/{}/extra", hex(yt_id)),
            "https://rr1.googlevideo.com/videoplayback?id=123".to_string(),
            format!("http://user:pass@127.0.0.1:{port}/t/{tok}/youtube/{}", hex(yt_id)),
        ];
        for bad_url in bad_cases {
            assert_eq!(
                local_ready_file_for_proxy_url_in(
                    &bad_url,
                    port,
                    tok,
                    Some(&offline_dir),
                    Some(&cache_dir),
                ),
                None,
                "expected rejection for {bad_url}"
            );
        }

        // 4) Local imported file confined strictly to `imported/`, with Windows `\\?\X:\`
        //    verbatim prefix stripped safely so direct open passes `is_unsafe_local_path`.
        let imp_file = imported_dir.join("song.mp3");
        std::fs::write(&imp_file, b"ID3\x04\x00local_song").unwrap();
        let imp_url = format!(
            "http://127.0.0.1:{port}/t/{tok}/local/{}",
            hex(&imp_file.to_string_lossy())
        );
        let imp_hit = local_ready_file_for_proxy_url_in(
            &imp_url,
            port,
            tok,
            Some(&offline_dir),
            Some(&cache_dir),
        )
        .expect("local imported file must resolve");
        let imp_hit_str = imp_hit.to_string_lossy();
        assert!(
            !is_unsafe_local_path(&imp_hit_str),
            "returned local path must pass is_unsafe_local_path (no verbatim \\\\?\\ prefix): {imp_hit_str}"
        );
        assert_eq!(
            std::fs::canonicalize(&imp_hit).unwrap(),
            std::fs::canonicalize(&imp_file).unwrap()
        );
        #[cfg(windows)]
        {
            assert!(
                !imp_hit_str.starts_with(r"\\?\"),
                "Windows verbatim prefix must be stripped for local drive path: {imp_hit_str}"
            );
            assert!(
                strip_windows_local_drive_verbatim_prefix(std::path::PathBuf::from(
                    r"\\?\UNC\attacker\share\song.mp3"
                ))
                .is_none(),
                "verbatim UNC path must stay rejected"
            );
            assert!(
                strip_windows_local_drive_verbatim_prefix(std::path::PathBuf::from(
                    r"\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\song.mp3"
                ))
                .is_none(),
                "verbatim Volume GUID path must stay rejected"
            );
        }

        let escaped_file = outside_dir.join("secret.mp3");
        std::fs::write(&escaped_file, b"SECRET").unwrap();
        let escaped_url = format!(
            "http://127.0.0.1:{port}/t/{tok}/local/{}",
            hex(&escaped_file.to_string_lossy())
        );
        assert_eq!(
            local_ready_file_for_proxy_url_in(
                &escaped_url,
                port,
                tok,
                Some(&offline_dir),
                Some(&cache_dir),
            ),
            None
        );

        // 5) Real crate-level `local_ready_file_for_proxy_url` rejects bad token & non-proxy URLs.
        let real_port = start().unwrap();
        assert_eq!(
            local_ready_file_for_proxy_url(&format!(
                "http://127.0.0.1:{real_port}/t/wrongtoken/youtube/{}",
                hex(yt_id)
            )),
            None
        );
        assert_eq!(
            local_ready_file_for_proxy_url("https://example.com/track.mp3"),
            None
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn parse_prefetch_max_bytes_clamps_safely_and_handles_invalid_inputs() {
        assert_eq!(parse_prefetch_max_bytes(None), 35 * 1024 * 1024);
        assert_eq!(parse_prefetch_max_bytes(Some("")), 35 * 1024 * 1024);
        assert_eq!(parse_prefetch_max_bytes(Some("not-a-number")), 35 * 1024 * 1024);
        assert_eq!(parse_prefetch_max_bytes(Some("-100")), 35 * 1024 * 1024);
        assert_eq!(parse_prefetch_max_bytes(Some("0")), 2 * 1024 * 1024);
        assert_eq!(parse_prefetch_max_bytes(Some("1024")), 2 * 1024 * 1024);
        assert_eq!(parse_prefetch_max_bytes(Some("18874368")), 18_874_368);
        assert_eq!(parse_prefetch_max_bytes(Some("36700160")), 36_700_160);
        assert_eq!(parse_prefetch_max_bytes(Some("999999999999")), 64 * 1024 * 1024);
    }

    #[test]
    fn prefetch_state_live_tail_read_and_windows_safe_deferred_finalization() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let dir = unique_test_dir("poly_prefetch_tail_test");
            let temp_path = dir.join("s256_tail_demo.prefetch.1");
            let final_path = dir.join("s256_tail_demo.audio");
            let key = "soundcloud:tail_test_1".to_string();

            // 320 KiB deterministic payload (multiple 64 KiB chunks).
            let payload: Vec<u8> = (0..(320 * 1024usize))
                .map(|i| ((i * 31 + 7) & 0xFF) as u8)
                .collect();
            let split = 112 * 1024usize; // 35% written before reader attaches

            let state = PrefetchState::new(key.clone(), temp_path.clone(), final_path.clone());
            state.started.store(true, Ordering::Release);
            PREFETCH_INFLIGHT
                .lock()
                .unwrap()
                .insert(key.clone(), std::sync::Arc::clone(&state));

            // Write initial 35% to temp_path.
            let mut wf = tokio::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp_path)
                .await
                .unwrap();
            state.set_ctype("audio/mpeg".to_string());
            state.total.store(payload.len() as u64, Ordering::Release);
            write_prefetch_slice(&mut wf, &state, &payload[..split])
                .await
                .unwrap();

            // Attach a second dummy reader guard to keep active_readers >= 1 while we verify
            // deferred finalization AFTER the writer closes its handle and calls finish_writer(true).
            let hold_guard = state.try_attach_reader().expect("attach hold_guard");
            assert_eq!(state.active_readers.load(Ordering::Acquire), 1);
            // Active tail-reader MUST protect this prefetch from cancellation!
            assert!(
                !state.try_cancel_if_idle(),
                "must NEVER cancel prefetch with active_readers > 0"
            );

            // Spawn `serve_from_prefetch` over a real loopback socket while only 35% is written.
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let st_srv = std::sync::Arc::clone(&state);
            let srv = tokio::spawn(async move {
                let (sock, _) = listener.accept().await.unwrap();
                let rguard = st_srv.try_attach_reader().expect("attach serve reader");
                match serve_from_prefetch(
                    sock,
                    &st_srv,
                    rguard,
                    "soundcloud",
                    "tail_test_1",
                    None,
                    false,
                )
                .await
                {
                    PrefetchServeResult::Served(r) => r.unwrap(),
                    PrefetchServeResult::Fallback(_) => panic!("expected live tail-read, got fallback"),
                }
            });

            // Connect client & start reading while writer streams the remaining 65%.
            let mut client = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            let read_task = tokio::spawn(async move {
                let mut resp = Vec::new();
                client.read_to_end(&mut resp).await.unwrap();
                resp
            });

            // Wait briefly so `serve_from_prefetch` begins tail-reading, then finish writing 65%.
            tokio::time::sleep(Duration::from_millis(40)).await;
            write_prefetch_slice(&mut wf, &state, &payload[split..])
                .await
                .unwrap();
            flush_and_close_file(wf).await.unwrap();
            state.finish_writer(true);

            // Writer finished while `hold_guard` is STILL active -> rename MUST be deferred!
            assert!(state.done.load(Ordering::Acquire));
            assert!(state.writer_closed.load(Ordering::Acquire));
            assert!(state.pending_finalize.load(Ordering::Acquire));
            assert!(
                !state.finalized.load(Ordering::Acquire),
                "must defer finalize while active_readers > 0"
            );
            assert!(!final_path.exists(), "final_path must not exist yet");
            assert!(temp_path.exists(), "temp_path must stay alive for readers");

            // Wait for live tail-read HTTP response to complete and verify exact payload!
            let resp = read_task.await.unwrap();
            srv.await.unwrap();
            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let hdr_str = String::from_utf8_lossy(&resp[..hdr_end]);
            assert!(hdr_str.starts_with("HTTP/1.1 200 OK"), "got headers: {hdr_str}");
            assert!(
                hdr_str.contains(&format!("Content-Length: {}", payload.len())),
                "missing content-length: {hdr_str}"
            );
            assert_eq!(&resp[hdr_end + 4..], payload.as_slice());

            // Also test a Range tail-read (206 Partial Content) while `hold_guard` keeps temp_path open!
            let range_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let range_port = range_listener.local_addr().unwrap().port();
            let st_range = std::sync::Arc::clone(&state);
            let range_srv = tokio::spawn(async move {
                let (sock, _) = range_listener.accept().await.unwrap();
                let rguard = st_range.try_attach_reader().expect("attach range reader");
                match serve_from_prefetch(
                    sock,
                    &st_range,
                    rguard,
                    "soundcloud",
                    "tail_test_1",
                    Some("bytes=1024-5119"),
                    false,
                )
                .await
                {
                    PrefetchServeResult::Served(r) => r.unwrap(),
                    PrefetchServeResult::Fallback(_) => panic!("expected 206 tail-read"),
                }
            });
            let mut rclient = TcpStream::connect(("127.0.0.1", range_port)).await.unwrap();
            let mut rresp = Vec::new();
            rclient.read_to_end(&mut rresp).await.unwrap();
            range_srv.await.unwrap();
            let rhdr_end = rresp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let rhdr = String::from_utf8_lossy(&rresp[..rhdr_end]);
            assert!(rhdr.starts_with("HTTP/1.1 206 Partial Content"), "got: {rhdr}");
            assert!(
                rhdr.contains(&format!("Content-Range: bytes 1024-5119/{}", payload.len())),
                "got: {rhdr}"
            );
            assert_eq!(&rresp[rhdr_end + 4..], &payload[1024..=5119]);

            // Now drop the last reader guard -> MUST atomically rename `.prefetch.1` -> `.audio`!
            drop(hold_guard);
            assert_eq!(state.active_readers.load(Ordering::Acquire), 0);
            assert!(state.finalized.load(Ordering::Acquire));
            assert!(!temp_path.exists(), "temp_path must be renamed away");
            assert!(final_path.exists(), "final_path must exist after last reader drops");
            assert_eq!(std::fs::read(&final_path).unwrap(), payload);
            assert!(get_inflight_prefetch(&key).is_none());

            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn prefetch_oversize_fallback_youtube_chunked_and_cancel_route_work() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let dir = unique_test_dir("poly_prefetch_oversize_test");

            // 1) Direct GET oversize fallback (Content-Length 5 MiB > max_bytes 2 MiB):
            //    must NOT download body or create disk files, and must set `head_fallback`.
            let big_len = 5 * 1024 * 1024usize;
            let big_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let big_port = big_listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                if let Ok((mut s, _)) = big_listener.accept().await {
                    let mut req = [0u8; 512];
                    let _ = s.read(&mut req).await;
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: {big_len}\r\nConnection: close\r\n\r\n"
                    );
                    let _ = s.write_all(hdr.as_bytes()).await;
                }
            });
            let st_big = PrefetchState::new(
                "bandcamp:oversize_mix_1".into(),
                dir.join("s256_big.prefetch.1"),
                dir.join("s256_big.audio"),
            );
            let res_big = prefetch_direct_into(
                &st_big,
                &Resolved {
                    url: format!("http://127.0.0.1:{big_port}/mix.mp3"),
                    user_agent: None,
                    referer: None,
                    hls: false,
                    at: Instant::now(),
                },
                PREFETCH_MIN_MAX_BYTES,
            )
            .await;
            assert_eq!(res_big, Ok(false));
            assert!(st_big.head_fallback.load(Ordering::Acquire));
            st_big.finish_writer(false);
            assert!(!st_big.temp_path.exists());
            assert!(!st_big.final_path.exists());

            // 2) YouTube chunked oversize fallback (5 MiB > 2 MiB):
            //    warms CHUNK0_CACHE (<= 1 MiB) and returns HeadFallback with zero disk files.
            let yt_big_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let yt_big_port = yt_big_listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                if let Ok((mut s, _)) = yt_big_listener.accept().await {
                    let mut req = [0u8; 512];
                    let _ = s.read(&mut req).await;
                    let chunk = vec![0x55u8; 64 * 1024];
                    let hdr = format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nContent-Length: {}\r\nContent-Range: bytes 0-{}/{big_len}\r\nConnection: close\r\n\r\n",
                        chunk.len(),
                        chunk.len() - 1
                    );
                    let _ = s.write_all(hdr.as_bytes()).await;
                    let _ = s.write_all(&chunk).await;
                }
            });
            let yt_big_id = "ytOversizeTest1";
            let st_yt_big = PrefetchState::new(
                format!("youtube:{yt_big_id}"),
                dir.join("s256_yt_big.prefetch.2"),
                dir.join("s256_yt_big.audio"),
            );
            let yt_big_res = prefetch_youtube_into_with_resolver(
                &st_yt_big,
                "youtube",
                yt_big_id,
                PREFETCH_MIN_MAX_BYTES,
                move |_fresh| async move {
                    Some(Resolved {
                        url: format!("http://127.0.0.1:{yt_big_port}/videoplayback"),
                        user_agent: None,
                        referer: None,
                        hls: false,
                        at: Instant::now(),
                    })
                },
            )
            .await;
            assert!(matches!(yt_big_res, YtPrefetchOutcome::HeadFallback));
            st_yt_big.finish_writer(false);
            assert!(!st_yt_big.temp_path.exists());
            assert!(!st_yt_big.final_path.exists());
            let (cached_total, cached_ct, cached_head) =
                chunk0_get(&format!("youtube:{yt_big_id}")).expect("CHUNK0_CACHE warmed");
            assert_eq!(cached_total, big_len as u64);
            assert_eq!(cached_ct, "audio/mp4");
            assert_eq!(cached_head.len(), 64 * 1024);

            // 3) YouTube chunked full download (1.25 MiB across 2 chunks) -> exact `.audio` on disk.
            let yt_full_payload: Vec<u8> = (0..((1 << 20) + 256 * 1024))
                .map(|i| ((i * 17 + 3) & 0xFF) as u8)
                .collect();
            let yt_full_srv_data = std::sync::Arc::new(yt_full_payload.clone());
            let yt_ok_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let yt_ok_port = yt_ok_listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((mut s, _)) = yt_ok_listener.accept().await {
                    let data = std::sync::Arc::clone(&yt_full_srv_data);
                    tokio::spawn(async move {
                        let mut req = [0u8; 1024];
                        let n = s.read(&mut req).await.unwrap_or(0);
                        let text = String::from_utf8_lossy(&req[..n]);
                        let range_line = text
                            .lines()
                            .find(|l| l.to_ascii_lowercase().starts_with("range:"))
                            .and_then(|l| l.split_once(':'))
                            .map(|(_, v)| v.trim());
                        let (from, to) = byte_range(range_line, data.len() as u64).unwrap();
                        let slice = &data[from as usize..=to as usize];
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{to}/{}\r\nConnection: close\r\n\r\n",
                            slice.len(),
                            data.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(slice).await;
                    });
                }
            });
            let yt_ok_id = "ytChunkFullTest1";
            let st_yt_ok = PrefetchState::new(
                format!("youtube:{yt_ok_id}"),
                dir.join("s256_yt_ok.prefetch.3"),
                dir.join("s256_yt_ok.audio"),
            );
            let yt_ok_res = prefetch_youtube_into_with_resolver(
                &st_yt_ok,
                "youtube",
                yt_ok_id,
                PREFETCH_MIN_MAX_BYTES,
                move |_fresh| async move {
                    Some(Resolved {
                        url: format!("http://127.0.0.1:{yt_ok_port}/videoplayback"),
                        user_agent: None,
                        referer: None,
                        hls: false,
                        at: Instant::now(),
                    })
                },
            )
            .await;
            assert!(matches!(yt_ok_res, YtPrefetchOutcome::Done));
            st_yt_ok.finish_writer(true);
            assert!(!st_yt_ok.temp_path.exists());
            assert_eq!(std::fs::read(&st_yt_ok.final_path).unwrap(), yt_full_payload);

            // 4) Authenticated `GET /c/<tok>` cancel route: rejects bad token (403) & HEAD (405),
            //    cancels idle prefetch while leaving actively read prefetch untouched!
            let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy_listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((sock, _)) = proxy_listener.accept().await {
                    tokio::spawn(async move {
                        let _ = serve(sock).await;
                    });
                }
            });

            let idle_key = "soundcloud:cancel_idle_1".to_string();
            let active_key = "soundcloud:cancel_active_1".to_string();
            let st_idle = PrefetchState::new(
                idle_key.clone(),
                dir.join("s256_idle.prefetch.4"),
                dir.join("s256_idle.audio"),
            );
            let st_active = PrefetchState::new(
                active_key.clone(),
                dir.join("s256_active.prefetch.5"),
                dir.join("s256_active.audio"),
            );
            let active_guard = st_active.try_attach_reader().unwrap();
            {
                let mut map = PREFETCH_INFLIGHT.lock().unwrap();
                map.insert(idle_key.clone(), std::sync::Arc::clone(&st_idle));
                map.insert(active_key.clone(), std::sync::Arc::clone(&st_active));
            }

            let tok = PROXY_TOKEN.as_str();
            // Wrong token -> 403
            let r403 = local_http()
                .get(format!("http://127.0.0.1:{proxy_port}/c/badtoken"))
                .send()
                .await
                .unwrap();
            assert_eq!(r403.status().as_u16(), 403);
            assert!(!st_idle.is_cancelled());

            // HEAD /c/<tok> -> 405
            let r405 = local_http()
                .head(format!("http://127.0.0.1:{proxy_port}/c/{tok}"))
                .send()
                .await
                .unwrap();
            assert_eq!(r405.status().as_u16(), 405);
            assert!(!st_idle.is_cancelled());

            // GET /c/<tok> -> 204, cancels idle ONLY, preserves active reader!
            let r204 = local_http()
                .get(format!("http://127.0.0.1:{proxy_port}/c/{tok}"))
                .send()
                .await
                .unwrap();
            assert_eq!(r204.status().as_u16(), 204);
            assert!(st_idle.is_cancelled(), "idle prefetch must be cancelled");
            assert!(
                !st_active.is_cancelled(),
                "actively tail-read prefetch must NEVER be cancelled"
            );

            // Cleanup test entries + verify orphaned `.prefetch.*` pruning skips active temp_path.
            let orphan = dir.join("s256_orphan.prefetch.99");
            let active_tmp = st_active.temp_path.clone();
            let keep_audio = dir.join("s256_keep.audio");
            std::fs::write(&orphan, b"stale").unwrap();
            std::fs::write(&active_tmp, b"active").unwrap();
            std::fs::write(&keep_audio, b"good_audio").unwrap();
            assert!(is_temp_cache_file("s256_orphan.prefetch.99"));
            assert!(!is_temp_cache_file("s256_keep.audio"));

            prune_orphaned_prefetch_files(&dir);
            assert!(!orphan.exists(), "orphaned .prefetch.* must be removed");
            assert!(active_tmp.exists(), "in-flight active .prefetch.* must NOT be pruned");
            assert!(keep_audio.exists(), "valid .audio cache entry must be preserved");

            st_idle.finish_writer(false);
            st_active.finish_writer(false);
            drop(active_guard);
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn prefetch_atomic_head_fallback_skip_persist_and_immediate_reader_exit() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let dir = unique_test_dir("poly_prefetch_review_fixes");

            // 1) `try_abort_to_head_fallback_if_idle` refuses while a reader is attached,
            //    succeeds once idle, and prevents any subsequent reader from attaching.
            let st1 = PrefetchState::new(
                "external:oversize_race_1".into(),
                dir.join("s256_race1.prefetch.1"),
                dir.join("s256_race1.audio"),
            );
            let g1 = st1.try_attach_reader().expect("attach reader");
            assert!(
                !st1.try_abort_to_head_fallback_if_idle(),
                "must NOT abort to head_fallback while active_readers > 0"
            );
            drop(g1);
            assert!(
                st1.try_abort_to_head_fallback_if_idle(),
                "must abort cleanly once active_readers == 0"
            );
            assert!(
                st1.try_attach_reader().is_none(),
                "no reader may attach after head_fallback is set"
            );
            st1.finish_writer(false);

            // 2) Phase 2 `serve_from_prefetch` must exit immediately (not hang 30s) when
            //    writer finishes early with `writer_closed` / `head_fallback`.
            let tmp2 = dir.join("s256_early_stop.prefetch.2");
            let dst2 = dir.join("s256_early_stop.audio");
            let st2 = PrefetchState::new("external:early_stop_2".into(), tmp2.clone(), dst2.clone());
            st2.started.store(true, Ordering::Release);
            let mut wf2 = tokio::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&tmp2)
                .await
                .unwrap();
            st2.set_ctype("audio/mpeg".into());
            // Unknown-length stream (total == 0) that writes 8 KiB then closes early.
            write_prefetch_slice(&mut wf2, &st2, &[0xABu8; 8192])
                .await
                .unwrap();

            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let st2_srv = std::sync::Arc::clone(&st2);
            let srv = tokio::spawn(async move {
                let (sock, _) = listener.accept().await.unwrap();
                let rguard = st2_srv.try_attach_reader().unwrap();
                match serve_from_prefetch(sock, &st2_srv, rguard, "external", "early_stop_2", None, false).await {
                    PrefetchServeResult::Served(r) => r.unwrap(),
                    PrefetchServeResult::Fallback(_) => panic!("expected served"),
                }
            });

            let mut client = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            let read_task = tokio::spawn(async move {
                let mut resp = Vec::new();
                client.read_to_end(&mut resp).await.unwrap();
                resp
            });
            tokio::time::sleep(Duration::from_millis(30)).await;
            close_file_sync(wf2).await;
            st2.head_fallback.store(true, Ordering::Release);
            st2.finish_writer(false);

            // Must finish well under 2 seconds (never hit the 30s notify timeout!).
            let resp = tokio::time::timeout(Duration::from_secs(2), read_task)
                .await
                .expect("serve_from_prefetch must NOT hang 30s on writer_closed/head_fallback")
                .unwrap();
            srv.await.unwrap();
            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            assert_eq!(&resp[hdr_end + 4..], &[0xABu8; 8192][..]);
            assert!(st2.finalized.load(Ordering::Acquire));
            assert!(!tmp2.exists());
            assert!(!dst2.exists());

            // 3) `skip_persist` (e.g. from `clear_cache()` during prefetch) must delete temp
            //    file instead of renaming to `.audio` and must NOT report `PrefetchStatus::Disk`.
            let tmp3 = dir.join("s256_skip_persist.prefetch.3");
            let dst3 = dir.join("s256_skip_persist.audio");
            let st3 = PrefetchState::new("external:skip_persist_3".into(), tmp3.clone(), dst3.clone());
            std::fs::write(&tmp3, b"audio_bytes").unwrap();
            st3.mark_skip_persist();
            st3.finish_writer(true);
            assert!(st3.writer_closed.load(Ordering::Acquire));
            assert!(st3.finalized.load(Ordering::Acquire));
            assert!(!tmp3.exists());
            assert!(!dst3.exists(), "skip_persist must NOT rename temp into .audio");

            let _ = std::fs::remove_dir_all(&dir);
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

/// The shared HTTP client (for external upstream requests; honors OS/VPN system proxy
/// and swaps cleanly on `POST /net-reset/<tok>`).
pub(crate) fn http() -> reqwest::Client {
    HTTP_POOL
        .read()
        .unwrap_or_else(|p| p.into_inner())
        .clone()
}

/// Loopback-only HTTP client built with `.no_proxy()` so OS/VPN system proxies
/// never hijack `127.0.0.1` / `localhost` traffic (Ticket #40).
pub(crate) fn local_http() -> &'static reqwest::Client {
    &LOCAL_HTTP
}

#[cfg(test)]
mod bad_network_chaos_tests {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex as StdMutex};
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    use super::*;

    fn unique_chaos_dir(prefix: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("{prefix}_{}_{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn mp4_box(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = ((body.len() + 8) as u32).to_be_bytes().to_vec();
        out.extend_from_slice(kind);
        out.extend_from_slice(body);
        out
    }

    fn make_valid_aac_init() -> Vec<u8> {
        // Minimal valid ftyp + moov(esds(AAC-LC 44.1kHz stereo: 0x12 0x10))
        let asc = [0x05u8, 0x02, 0x12, 0x10];
        let mut dc = vec![0x04u8, (13 + asc.len()) as u8];
        dc.extend_from_slice(&[0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        dc.extend_from_slice(&asc);
        let mut es = vec![0x03u8, (3 + dc.len()) as u8, 0, 1, 0];
        es.extend_from_slice(&dc);
        let mut esds_body = vec![0u8; 4];
        esds_body.extend_from_slice(&es);
        let esds = mp4_box(b"esds", &esds_body);
        let moov = mp4_box(b"moov", &esds);
        let mut init = mp4_box(b"ftyp", b"iso5\x00\x00\x00\x01iso5");
        init.extend_from_slice(&moov);
        init
    }

    fn make_valid_aac_fragment(frames: &[&[u8]]) -> Vec<u8> {
        let tfhd = mp4_box(b"tfhd", &[0, 0, 0, 0, 0, 0, 0, 1]);
        let mut trun_body = vec![0, 0, 0x02, 0x01]; // data_offset + sample_sizes
        trun_body.extend_from_slice(&(frames.len() as u32).to_be_bytes());
        trun_body.extend_from_slice(&[0; 4]);
        for f in frames {
            trun_body.extend_from_slice(&(f.len() as u32).to_be_bytes());
        }
        let off_at = trun_body.len() - 4 * frames.len() - 4;
        let build = |tb: &[u8]| {
            mp4_box(
                b"moof",
                &mp4_box(b"traf", &[tfhd.clone(), mp4_box(b"trun", tb)].concat()),
            )
        };
        let moof_len = build(&trun_body).len();
        trun_body[off_at..off_at + 4].copy_from_slice(&((moof_len + 8) as u32).to_be_bytes());
        let mut seg = build(&trun_body);
        seg.extend(mp4_box(b"mdat", &frames.concat()));
        seg
    }

    #[test]
    fn chaos_1_serve_chunked_midstream_blackout_and_fresh_url_reresolve() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // 1 MiB + 128 KiB payload: chunk 0 succeeds, then 4.5s blackout (ECONNRESET/502 burst),
            // then recovers ONLY when a fresh URL (/fresh) is resolved after head_sent == true.
            let payload: Vec<u8> = (0..((1usize << 20) + 128 * 1024))
                .map(|i| ((i * 29 + 11) & 0xFF) as u8)
                .collect();
            let data = Arc::new(payload.clone());
            let blackout_start: Arc<StdMutex<Option<Instant>>> = Arc::new(StdMutex::new(None));
            let err_hits = Arc::new(AtomicUsize::new(0));

            let up = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = up.local_addr().unwrap().port();
            let data_srv = Arc::clone(&data);
            let bs_srv = Arc::clone(&blackout_start);
            let err_srv = Arc::clone(&err_hits);

            tokio::spawn(async move {
                while let Ok((mut s, _)) = up.accept().await {
                    let data = Arc::clone(&data_srv);
                    let bs = Arc::clone(&bs_srv);
                    let err_c = Arc::clone(&err_srv);
                    tokio::spawn(async move {
                        let mut req = [0u8; 1024];
                        let n = s.read(&mut req).await.unwrap_or(0);
                        let text = String::from_utf8_lossy(&req[..n]);
                        let req_line = text.lines().next().unwrap_or("");
                        let is_fresh = req_line.contains("/fresh");
                        let range_val = text
                            .lines()
                            .find(|l| l.to_ascii_lowercase().starts_with("range:"))
                            .and_then(|l| l.split_once(':'))
                            .map(|(_, v)| v.trim());
                        let (from, to) = byte_range(range_val, data.len() as u64).unwrap();

                        // Chunk 0 (from == 0) always succeeds and triggers the 4.5s blackout.
                        if from == 0 {
                            {
                                let mut g = bs.lock().unwrap();
                                if g.is_none() {
                                    *g = Some(Instant::now());
                                }
                            }
                            let slice = &data[from as usize..=to as usize];
                            let hdr = format!(
                                "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{to}/{}\r\nConnection: close\r\n\r\n",
                                slice.len(),
                                data.len()
                            );
                            let _ = s.write_all(hdr.as_bytes()).await;
                            let _ = s.write_all(slice).await;
                            return;
                        }

                        // During 4.5s blackout: rapid ECONNRESET / 502 burst!
                        let in_blackout = bs
                            .lock()
                            .unwrap()
                            .is_some_and(|t0| t0.elapsed() < Duration::from_millis(4500));
                        if in_blackout {
                            let hit = err_c.fetch_add(1, Ordering::SeqCst);
                            if hit % 2 == 0 {
                                // Immediate TCP drop (ECONNRESET / UnexpectedEof)
                                drop(s);
                            } else {
                                let _ = s
                                    .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                    .await;
                            }
                            return;
                        }

                        // After blackout: stale URL is expired (403); fresh URL succeeds!
                        if !is_fresh {
                            let _ = s
                                .write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                .await;
                            return;
                        }
                        let slice = &data[from as usize..=to as usize];
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{to}/{}\r\nConnection: close\r\n\r\n",
                            slice.len(),
                            data.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(slice).await;
                    });
                }
            });

            let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy.local_addr().unwrap().port();
            let resolved_fresh = Arc::new(AtomicBool::new(false));
            let rf_srv = Arc::clone(&resolved_fresh);
            let bs_res = Arc::clone(&blackout_start);

            let started = Instant::now();
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy.accept().await.unwrap();
                serve_chunked_inner(
                    sock,
                    "youtube",
                    "chaos_blackout_yt_1",
                    "youtube",
                    "chaos_blackout_yt_1",
                    None,
                    None,
                    false,
                    Duration::from_secs(2),
                    Duration::from_secs(2),
                    Duration::from_secs(2),
                    Duration::from_secs(2),
                    move |fresh| {
                        let rf = Arc::clone(&rf_srv);
                        let bs = Arc::clone(&bs_res);
                        async move {
                            let path = if fresh && bs.lock().unwrap().is_some() {
                                rf.store(true, Ordering::SeqCst);
                                "/fresh"
                            } else {
                                "/stale"
                            };
                            Ok(Resolved {
                                url: format!("http://127.0.0.1:{up_port}{path}"),
                                user_agent: None,
                                referer: None,
                                hls: false,
                                at: Instant::now(),
                            })
                        }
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
            let elapsed = started.elapsed();

            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let body = &resp[hdr_end + 4..];
            assert_eq!(
                body.len(),
                payload.len(),
                "mid-stream blackout truncated stream! got {} of {} bytes in {:?} (err_hits={}, resolved_fresh={})",
                body.len(),
                payload.len(),
                elapsed,
                err_hits.load(Ordering::SeqCst),
                resolved_fresh.load(Ordering::SeqCst),
            );
            assert_eq!(body, payload.as_slice());
            assert!(
                elapsed >= Duration::from_millis(4000),
                "expected backoff to ride out 4.5s blackout, finished in {:?}",
                elapsed
            );
            assert!(
                resolved_fresh.load(Ordering::SeqCst),
                "expected fresh URL re-resolve after head_sent"
            );
        });
    }

    #[test]
    fn chaos_2_serve_direct_upstream_tcp_rst_at_40pct_resumes_and_preserves_tee() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let dir = unique_chaos_dir("poly_chaos_direct_rst");
            let payload: Vec<u8> = (0..(256 * 1024usize))
                .map(|i| ((i * 19 + 5) & 0xFF) as u8)
                .collect();
            let split = (payload.len() * 40) / 100; // 40%
            let data = Arc::new(payload.clone());
            let hits = Arc::new(AtomicUsize::new(0));
            let saw_resume_range = Arc::new(AtomicBool::new(false));

            let up = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = up.local_addr().unwrap().port();
            let data_srv = Arc::clone(&data);
            let hits_srv = Arc::clone(&hits);
            let range_srv = Arc::clone(&saw_resume_range);

            tokio::spawn(async move {
                while let Ok((mut s, _)) = up.accept().await {
                    let data = Arc::clone(&data_srv);
                    let h = hits_srv.fetch_add(1, Ordering::SeqCst);
                    let rg_flag = Arc::clone(&range_srv);
                    tokio::spawn(async move {
                        let mut req = [0u8; 1024];
                        let n = s.read(&mut req).await.unwrap_or(0);
                        let text = String::from_utf8_lossy(&req[..n]);
                        let range_val = text
                            .lines()
                            .find(|l| l.to_ascii_lowercase().starts_with("range:"))
                            .and_then(|l| l.split_once(':'))
                            .map(|(_, v)| v.trim());
                        if h == 0 {
                            let hdr = format!(
                                "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                                data.len()
                            );
                            let _ = s.write_all(hdr.as_bytes()).await;
                            let _ = s.write_all(&data[..split]).await;
                            let _ = s.flush().await;
                            // Abrupt mid-body disconnect at 40%!
                            drop(s);
                        } else {
                            let expected = format!("bytes={split}-");
                            if range_val.is_some_and(|r| r.starts_with(&expected)) {
                                rg_flag.store(true, Ordering::SeqCst);
                            }
                            let (from, to) = byte_range(range_val, data.len() as u64).unwrap();
                            let slice = &data[from as usize..=to as usize];
                            let hdr = format!(
                                "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mpeg\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{to}/{}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                                slice.len(),
                                data.len()
                            );
                            let _ = s.write_all(hdr.as_bytes()).await;
                            let _ = s.write_all(slice).await;
                        }
                    });
                }
            });

            let id = "chaos_direct_rst_40pct";
            let key = format!("bandcamp:{id}");
            RESOLVED.lock().unwrap().insert(
                key.clone(),
                Resolved {
                    url: format!("http://127.0.0.1:{up_port}/song.mp3"),
                    user_agent: None,
                    referer: None,
                    hls: false,
                    at: Instant::now(),
                },
            );

            let tmp_path = dir.join("track.audio.part.1");
            let dst_path = dir.join("track.audio");
            let tee = Tee {
                file: Some(std::fs::File::create(&tmp_path).unwrap()),
                tmp: tmp_path.clone(),
                dst: dst_path.clone(),
                written: 0,
            };

            let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy.accept().await.unwrap();
                let _ = serve_direct_or_hls(sock, "bandcamp", id, "bandcamp", id, None, Some(tee), false).await;
            });

            let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
            let mut resp = Vec::new();
            client.read_to_end(&mut resp).await.unwrap();
            srv.await.unwrap();
            RESOLVED.lock().unwrap().remove(&key);

            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let body = &resp[hdr_end + 4..];
            assert_eq!(
                body.len(),
                payload.len(),
                "serve_direct_or_hls truncated at 40% TCP RST! got {} of {} bytes (hits={}, range_resumed={})",
                body.len(),
                payload.len(),
                hits.load(Ordering::SeqCst),
                saw_resume_range.load(Ordering::SeqCst),
            );
            assert_eq!(body, payload.as_slice());
            assert!(saw_resume_range.load(Ordering::SeqCst), "expected Range resume from {split}");
            assert!(dst_path.exists(), "Tee disk cache was dropped instead of preserved!");
            assert_eq!(std::fs::read(&dst_path).unwrap(), payload);
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn chaos_3_unknown_length_drop_at_40pct_never_emits_silent_eof() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // Upstream sends Transfer-Encoding: chunked (no Content-Length), delivers 40 KiB,
            // then drops TCP WITHOUT terminating 0\r\n\r\n.
            let up = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = up.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((mut s, _)) = up.accept().await {
                    tokio::spawn(async move {
                        let mut req = [0u8; 1024];
                        let _ = s.read(&mut req).await;
                        let hdr = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
                        let part = vec![0x5Au8; 40 * 1024];
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(format!("{:x}\r\n", part.len()).as_bytes()).await;
                        let _ = s.write_all(&part).await;
                        let _ = s.write_all(b"\r\n").await;
                        let _ = s.flush().await;
                        // Abrupt drop WITHOUT `0\r\n\r\n`!
                        drop(s);
                    });
                }
            });

            let id = "chaos_nocl_drop_40pct";
            let key = format!("external:{id}");
            RESOLVED.lock().unwrap().insert(
                key.clone(),
                Resolved {
                    url: format!("http://127.0.0.1:{up_port}/live.mp3"),
                    user_agent: None,
                    referer: None,
                    hls: false,
                    at: Instant::now(),
                },
            );

            let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy.accept().await.unwrap();
                let _ = serve_direct_or_hls(sock, "external", id, "external", id, None, None, false).await;
            });

            let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
            let mut raw = Vec::new();
            client.read_to_end(&mut raw).await.unwrap();
            srv.await.unwrap();
            RESOLVED.lock().unwrap().remove(&key);

            let hdr_end = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let hdr_lower = String::from_utf8_lossy(&raw[..hdr_end]).to_ascii_lowercase();
            let body = &raw[hdr_end + 4..];

            assert!(
                hdr_lower.contains("transfer-encoding: chunked"),
                "unknown-length upstream MUST use Transfer-Encoding: chunked so mid-body drops cannot look like clean EOF! headers:\n{hdr_lower}"
            );
            assert!(
                !body.ends_with(b"0\r\n\r\n"),
                "aborted unknown-length upstream MUST NOT emit terminating 0\\r\\n\\r\\n chunk!"
            );
        });
    }

    #[test]
    fn chaos_4_aac_layout_and_serve_aac_survive_segment_503_and_midtrack_403_expiry() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let init_bytes = make_valid_aac_init();
            let remux = polyhrome_provider_soundcloud::adts::Remux::new(&init_bytes).unwrap();
            let mut seg_blobs = Vec::new();
            let mut expected_adts = Vec::new();
            for i in 0..10usize {
                let f1 = vec![(0x10 + i) as u8; 200];
                let f2 = vec![(0x40 + i) as u8; 180];
                let frag = make_valid_aac_fragment(&[&f1, &f2]);
                expected_adts.extend_from_slice(&remux.segment(&frag));
                seg_blobs.push(frag);
            }

            let init_arc = Arc::new(init_bytes);
            let segs_arc = Arc::new(seg_blobs);
            let probe_seg2_hits = Arc::new(AtomicUsize::new(0));
            let play_seg3_hits = Arc::new(AtomicUsize::new(0));
            let v2_playlist_hits = Arc::new(AtomicUsize::new(0));

            let up = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = up.local_addr().unwrap().port();
            let init_s = Arc::clone(&init_arc);
            let segs_s = Arc::clone(&segs_arc);
            let p2_s = Arc::clone(&probe_seg2_hits);
            let p3_s = Arc::clone(&play_seg3_hits);
            let v2_s = Arc::clone(&v2_playlist_hits);

            tokio::spawn(async move {
                while let Ok((mut s, _)) = up.accept().await {
                    let init_b = Arc::clone(&init_s);
                    let segs_b = Arc::clone(&segs_s);
                    let p2 = Arc::clone(&p2_s);
                    let p3 = Arc::clone(&p3_s);
                    let v2 = Arc::clone(&v2_s);
                    tokio::spawn(async move {
                        let mut req = [0u8; 1024];
                        let n = s.read(&mut req).await.unwrap_or(0);
                        let text = String::from_utf8_lossy(&req[..n]);
                        let path = text
                            .lines()
                            .next()
                            .and_then(|l| l.split_whitespace().nth(1))
                            .unwrap_or("/");
                        let range_val = text
                            .lines()
                            .find(|l| l.to_ascii_lowercase().starts_with("range:"))
                            .and_then(|l| l.split_once(':'))
                            .map(|(_, v)| v.trim());

                        if path == "/v1/playlist.m3u8" || path == "/v2/playlist.m3u8" {
                            let ver = if path.starts_with("/v2") {
                                v2.fetch_add(1, Ordering::SeqCst);
                                "v2"
                            } else {
                                "v1"
                            };
                            let mut m3u8 = format!(
                                "#EXTM3U\n#EXT-X-MAP:URI=\"http://127.0.0.1:{up_port}/{ver}/init.mp4\"\n"
                            );
                            for i in 0..segs_b.len() {
                                m3u8.push_str(&format!("#EXTINF:5,\nhttp://127.0.0.1:{up_port}/{ver}/seg{i}.m4s\n"));
                            }
                            m3u8.push_str("#EXT-X-ENDLIST\n");
                            let hdr = format!(
                                "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                m3u8.len()
                            );
                            let _ = s.write_all(hdr.as_bytes()).await;
                            let _ = s.write_all(m3u8.as_bytes()).await;
                            return;
                        }
                        if path.ends_with("/init.mp4") {
                            let hdr = format!(
                                "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                init_b.len()
                            );
                            let _ = s.write_all(hdr.as_bytes()).await;
                            let _ = s.write_all(&init_b).await;
                            return;
                        }
                        if let Some(rest) = path.strip_prefix("/v1/seg").or_else(|| path.strip_prefix("/v2/seg")) {
                            let is_v1 = path.starts_with("/v1/");
                            let idx: usize = rest.trim_end_matches(".m4s").parse().unwrap_or(999);
                            if idx >= segs_b.len() {
                                let _ = s.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
                                return;
                            }
                            let is_range_probe = range_val.is_some();
                            // 10% transient 503 during layout probe on seg2 (fails twice, succeeds on 3rd try!)
                            if is_v1 && is_range_probe && idx == 2 && p2.fetch_add(1, Ordering::SeqCst) < 2 {
                                let _ = s.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
                                return;
                            }
                            // 10% transient 503 during playback on seg3 (fails twice, succeeds on 3rd try!)
                            if is_v1 && !is_range_probe && idx == 3 && p3.fetch_add(1, Ordering::SeqCst) < 2 {
                                let _ = s.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
                                return;
                            }
                            // Mid-track signed URL expiry (403) starting at seg6 on v1!
                            if is_v1 && !is_range_probe && idx >= 6 {
                                let _ = s.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
                                return;
                            }
                            let seg = &segs_b[idx];
                            if let Some(rg) = range_val {
                                let (from, to) = byte_range(Some(rg), seg.len() as u64).unwrap();
                                let slice = &seg[from as usize..=to as usize];
                                let hdr = format!(
                                    "HTTP/1.1 206 Partial Content\r\nContent-Type: video/iso.segment\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{to}/{}\r\nConnection: close\r\n\r\n",
                                    slice.len(),
                                    seg.len()
                                );
                                let _ = s.write_all(hdr.as_bytes()).await;
                                let _ = s.write_all(slice).await;
                            } else {
                                let hdr = format!(
                                    "HTTP/1.1 200 OK\r\nContent-Type: video/iso.segment\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                    seg.len()
                                );
                                let _ = s.write_all(hdr.as_bytes()).await;
                                let _ = s.write_all(seg).await;
                            }
                        }
                    });
                }
            });

            let playlist_v1 = format!("http://127.0.0.1:{up_port}/v1/playlist.m3u8");
            let init_v1 = format!("http://127.0.0.1:{up_port}/v1/init.mp4");
            let segs_v1: Vec<String> = (0..10)
                .map(|i| format!("http://127.0.0.1:{up_port}/v1/seg{i}.m4s"))
                .collect();

            // 1) aac_layout must survive 10% transient 503 on seg2!
            let layout = aac_layout(&playlist_v1, &init_v1, &segs_v1)
                .await
                .expect("aac_layout failed on single transient 503 segment probe!");
            assert_eq!(*layout.starts.last().unwrap(), expected_adts.len() as u64);

            // 2) serve_aac_inner must survive 2x transient 503 on seg3 AND 403 playlist expiry at seg6!
            let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy.local_addr().unwrap().port();
            let layout_srv = Arc::clone(&layout);
            let playlist_v2 = format!("http://127.0.0.1:{up_port}/v2/playlist.m3u8");
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy.accept().await.unwrap();
                serve_aac_inner(
                    sock,
                    &layout_srv,
                    None,
                    None,
                    false,
                    "soundcloud",
                    "soundcloud",
                    "chaos_aac_403_1",
                    move || {
                        let pl = playlist_v2.clone();
                        async move {
                            let resp = hls_client(&pl).get(&pl).send().await.ok()?;
                            let text = String::from_utf8(
                                read_response_bounded(resp, MAX_HLS_PLAYLIST_BYTES).await?,
                            )
                            .ok()?;
                            let (_init, segs) =
                                polyhrome_provider_soundcloud::adts::playlist(&text, &pl);
                            Some(segs)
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

            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let body = &resp[hdr_end + 4..];
            assert_eq!(
                body.len(),
                expected_adts.len(),
                "serve_aac truncated on segment 503/403! got {} of {} bytes",
                body.len(),
                expected_adts.len()
            );
            assert_eq!(body, expected_adts.as_slice());
            assert!(
                v2_playlist_hits.load(Ordering::SeqCst) >= 1,
                "expected mid-track 403 to trigger v2 playlist re-resolve"
            );
        });
    }

    #[test]
    fn chaos_5_hls_mp3_throttled_30kbps_streams_progressively_under_3s() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // 10 MP3 segments x ~25 KiB = ~250 KiB total.
            // Shared 30 KB/s link bandwidth => full track download takes ~8.3s,
            // while segment 0 alone takes ~0.83s!
            let mut frame = vec![0x33u8; 417];
            frame[0..4].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]); // MPEG1 L3 128k 44.1kHz
            let mut one_seg = Vec::with_capacity(60 * 417);
            for _ in 0..60 {
                one_seg.extend_from_slice(&frame);
            }
            let seg_arc = Arc::new(one_seg.clone());
            let total_expected_bytes = one_seg.len() * 10;
            // Shared link pacer: 3 KiB per 100ms = 30.72 KB/s across all concurrent requests.
            let link_next_slot = Arc::new(tokio::sync::Mutex::new(tokio::time::Instant::now()));

            let up = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = up.local_addr().unwrap().port();
            let seg_srv = Arc::clone(&seg_arc);
            let slot_srv = Arc::clone(&link_next_slot);

            tokio::spawn(async move {
                while let Ok((mut s, _)) = up.accept().await {
                    let seg = Arc::clone(&seg_srv);
                    let slot = Arc::clone(&slot_srv);
                    tokio::spawn(async move {
                        let mut req = [0u8; 1024];
                        let n = s.read(&mut req).await.unwrap_or(0);
                        let path = String::from_utf8_lossy(&req[..n])
                            .lines()
                            .next()
                            .and_then(|l| l.split_whitespace().nth(1))
                            .unwrap_or("/")
                            .to_string();
                        if path == "/playlist.m3u8" {
                            let mut m3u8 = String::from("#EXTM3U\n");
                            for i in 0..10 {
                                m3u8.push_str(&format!("#EXTINF:1.5,\nhttp://127.0.0.1:{up_port}/seg{i}.mp3\n"));
                            }
                            m3u8.push_str("#EXT-X-ENDLIST\n");
                            let hdr = format!(
                                "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                m3u8.len()
                            );
                            let _ = s.write_all(hdr.as_bytes()).await;
                            let _ = s.write_all(m3u8.as_bytes()).await;
                            return;
                        }
                        if path.starts_with("/seg") {
                            let hdr = format!(
                                "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                seg.len()
                            );
                            let _ = s.write_all(hdr.as_bytes()).await;
                            for piece in seg.chunks(3072) {
                                let wait_until = {
                                    let mut guard = slot.lock().await;
                                    let now = tokio::time::Instant::now();
                                    let target = if *guard > now { *guard } else { now }
                                        + Duration::from_millis(100);
                                    *guard = target;
                                    target
                                };
                                tokio::time::sleep_until(wait_until).await;
                                if s.write_all(piece).await.is_err() {
                                    return;
                                }
                            }
                        }
                    });
                }
            });

            let id = "chaos_hls_mp3_30kbps";
            let key = format!("soundcloud:{id}");
            RESOLVED.lock().unwrap().insert(
                key.clone(),
                Resolved {
                    url: format!("http://127.0.0.1:{up_port}/playlist.m3u8"),
                    user_agent: None,
                    referer: None,
                    hls: true,
                    at: Instant::now(),
                },
            );

            let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy.accept().await.unwrap();
                serve_direct_or_hls(sock, "soundcloud", id, "soundcloud", id, None, None, false)
                    .await
                    .unwrap();
            });

            let started = Instant::now();
            let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
            let mut raw = Vec::new();
            let mut tmp = [0u8; 4096];
            let mut first_audio_at: Option<Duration> = None;
            loop {
                let n = client.read(&mut tmp).await.unwrap();
                if n == 0 {
                    break;
                }
                raw.extend_from_slice(&tmp[..n]);
                if first_audio_at.is_none() {
                    if let Some(hdr_end) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        if raw.len() > hdr_end + 4 {
                            first_audio_at = Some(started.elapsed());
                        }
                    }
                }
            }
            srv.await.unwrap();
            RESOLVED.lock().unwrap().remove(&key);

            let ttfb = first_audio_at.expect("no audio bytes received");
            assert!(
                ttfb < Duration::from_secs(3),
                "hls_mp3 blocked HTTP headers waiting for full 30 KB/s download! TTFB={:?} (must be < 3s)",
                ttfb
            );
            assert!(
                raw.len() >= total_expected_bytes,
                "expected full streamed MP3 (~{} bytes), got {}",
                total_expected_bytes,
                raw.len()
            );
        });
    }

    #[test]
    fn chaos_6_serve_from_prefetch_writer_dies_at_35pct_resumes_upstream_range() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let dir = unique_chaos_dir("poly_chaos_prefetch_die");
            let payload: Vec<u8> = (0..(200 * 1024usize))
                .map(|i| ((i * 23 + 9) & 0xFF) as u8)
                .collect();
            let split = (payload.len() * 35) / 100; // 35%
            let data = Arc::new(payload.clone());

            let up = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let up_port = up.local_addr().unwrap().port();
            let data_srv = Arc::clone(&data);
            tokio::spawn(async move {
                while let Ok((mut s, _)) = up.accept().await {
                    let data = Arc::clone(&data_srv);
                    tokio::spawn(async move {
                        let mut req = [0u8; 1024];
                        let n = s.read(&mut req).await.unwrap_or(0);
                        let text = String::from_utf8_lossy(&req[..n]);
                        let range_val = text
                            .lines()
                            .find(|l| l.to_ascii_lowercase().starts_with("range:"))
                            .and_then(|l| l.split_once(':'))
                            .map(|(_, v)| v.trim());
                        let (from, to) = byte_range(range_val, data.len() as u64).unwrap();
                        let slice = &data[from as usize..=to as usize];
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mpeg\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{to}/{}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                            slice.len(),
                            data.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(slice).await;
                    });
                }
            });

            let id = "chaos_prefetch_die_35pct";
            let key = format!("bandcamp:{id}");
            RESOLVED.lock().unwrap().insert(
                key.clone(),
                Resolved {
                    url: format!("http://127.0.0.1:{up_port}/track.mp3"),
                    user_agent: None,
                    referer: None,
                    hls: false,
                    at: Instant::now(),
                },
            );

            let temp_path = dir.join("s256_die.prefetch.1");
            let final_path = dir.join("s256_die.audio");
            let state = PrefetchState::new(key.clone(), temp_path.clone(), final_path.clone());
            state.started.store(true, Ordering::Release);
            let mut wf = tokio::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp_path)
                .await
                .unwrap();
            state.set_ctype("audio/mpeg".to_string());
            state.total.store(payload.len() as u64, Ordering::Release);
            write_prefetch_slice(&mut wf, &state, &payload[..split])
                .await
                .unwrap();

            let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = proxy.local_addr().unwrap().port();
            let st_srv = Arc::clone(&state);
            let srv = tokio::spawn(async move {
                let (sock, _) = proxy.accept().await.unwrap();
                let rguard = st_srv.try_attach_reader().unwrap();
                match serve_from_prefetch(sock, &st_srv, rguard, "bandcamp", id, None, false).await {
                    PrefetchServeResult::Served(r) => r.unwrap(),
                    PrefetchServeResult::Fallback(_) => panic!("unexpected fallback after head_sent"),
                }
            });

            let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
            let read_task = tokio::spawn(async move {
                let mut resp = Vec::new();
                client.read_to_end(&mut resp).await.unwrap();
                resp
            });

            tokio::time::sleep(Duration::from_millis(40)).await;
            // Prefetch writer dies abruptly at 35%!
            close_file_sync(wf).await;
            state.finish_writer(false);

            let resp = read_task.await.unwrap();
            srv.await.unwrap();
            RESOLVED.lock().unwrap().remove(&key);
            let _ = std::fs::remove_dir_all(&dir);

            let hdr_end = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            let body = &resp[hdr_end + 4..];
            assert_eq!(
                body.len(),
                payload.len(),
                "serve_from_prefetch truncated at 35% when writer died! got {} of {} bytes",
                body.len(),
                payload.len()
            );
            assert_eq!(body, payload.as_slice());
        });
    }

    #[test]
    fn chaos_9_is_valid_track_id_accepts_catalog_ids() {
        for good in [
            "dz:12345",
            "it:1554197256",
            "ym:12345:67890",
            "sp:4cOdK2wGLETKBW3PvgPWqT",
            "cu:alb_1:0",
            "yt:MPREb_gjqJcAfsweZ:3",
        ] {
            assert!(
                is_valid_track_id("catalog", good),
                "expected source='catalog' id={good:?} to be valid"
            );
        }
        let too_long = format!("dz:{}", "a".repeat(97));
        for bad in [
            "",
            "dz:",
            "d:12345",
            "DZ:12345",
            "dza:12345",
            "12:12345",
            "dz:../secret",
            "dz:has space",
            too_long.as_str(),
        ] {
            assert!(
                !is_valid_track_id("catalog", bad),
                "expected source='catalog' id={bad:?} to be rejected"
            );
        }
    }

    #[test]
    fn chaos_extra_dns_pool_cache_hardlink_and_chunk0_ttl() {
        // 1) DNS cache hit/expiry + DNS_SEM bounded to 16 (well below RT's 64 blocking threads).
        let fake_addr: std::net::SocketAddr = "93.184.216.34:0".parse().unwrap();
        dns_cache_put("chaos-dns-test.example".into(), vec![fake_addr]);
        assert_eq!(dns_cache_get("chaos-dns-test.example"), Some(vec![fake_addr]));
        assert_eq!(DNS_SEM.available_permits(), 16);

        // Even if all 16 DNS_SEM permits are held simultaneously, RT blocking pool stays free!
        RT.block_on(async {
            let mut held = Vec::new();
            for _ in 0..16 {
                held.push(std::sync::Arc::clone(&DNS_SEM).acquire_owned().await.unwrap());
            }
            assert_eq!(DNS_SEM.available_permits(), 0);
            let ok = tokio::time::timeout(
                Duration::from_secs(2),
                tokio::task::spawn_blocking(|| 42u32),
            )
            .await
            .expect("RT blocking pool must NOT be starved when all 16 DNS permits are held")
            .unwrap();
            assert_eq!(ok, 42);
            drop(held);
        });

        // 2) promote_cached_to_offline keeps BOTH cached file and offline destination intact!
        let dir = unique_chaos_dir("poly_chaos_hardlink");
        let cached = dir.join("cache_track.audio");
        let offline = dir.join("offline_track.audio");
        std::fs::write(&cached, b"EXACT_AUDIO_CONTENT_FOR_HARDLINK").unwrap();
        assert!(promote_cached_to_offline(&cached, &offline));
        assert!(cached.exists(), "cached file must NOT be moved/removed during active playback!");
        assert!(offline.exists(), "offline destination must exist");
        assert_eq!(
            std::fs::read(&cached).unwrap(),
            std::fs::read(&offline).unwrap()
        );
        let _ = std::fs::remove_dir_all(&dir);

        // 3) CHUNK0_CACHE validates URL match and 10m TTL.
        let key = "youtube:chaos_chunk0_ttl_1".to_string();
        chunk0_put_with_url(
            key.clone(),
            Some("https://rr1.googlevideo.com/v1".into()),
            2048,
            "audio/mp4".into(),
            vec![0xAA; 512],
        );
        assert!(chunk0_get_validated(&key, Some("https://rr1.googlevideo.com/v1")).is_some());
        assert!(
            chunk0_get_validated(&key, Some("https://rr2.googlevideo.com/v2")).is_none(),
            "CHUNK0_CACHE must reject mismatched URL"
        );
        // Expire entry past FRESH_FOR -> must be evicted on read!
        {
            let mut q = CHUNK0_CACHE.lock().unwrap();
            for entry in q.iter_mut() {
                if entry.0 == key {
                    entry.5 = Instant::now() - FRESH_FOR - Duration::from_secs(1);
                }
            }
        }
        assert!(
            chunk0_get(&key).is_none(),
            "CHUNK0_CACHE entry older than 10m TTL must be evicted"
        );
    }

    #[test]
    fn chaos_extra_net_reset_endpoint_flushes_dns_and_rebuilds_pools() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                while let Ok((sock, _)) = listener.accept().await {
                    let _ = sock.set_nodelay(true);
                    tokio::spawn(async move {
                        let _ = serve(sock).await;
                    });
                }
            });

            let tok = PROXY_TOKEN.as_str();
            let fake_addr: std::net::SocketAddr = "198.18.0.42:443".parse().unwrap();
            dns_cache_put("reset-probe.example".into(), vec![fake_addr]);
            assert_eq!(dns_cache_get("reset-probe.example"), Some(vec![fake_addr]));
            let gen_before = NET_RESET_GEN.load(Ordering::SeqCst);

            // Wrong token -> 403
            let r403 = local_http()
                .post(format!("http://127.0.0.1:{port}/net-reset/wrongtoken"))
                .send()
                .await
                .unwrap();
            assert_eq!(r403.status().as_u16(), 403);
            assert_eq!(NET_RESET_GEN.load(Ordering::SeqCst), gen_before);
            assert!(dns_cache_get("reset-probe.example").is_some());

            // GET instead of POST -> 405
            let r405 = local_http()
                .get(format!("http://127.0.0.1:{port}/net-reset/{tok}"))
                .send()
                .await
                .unwrap();
            assert_eq!(r405.status().as_u16(), 405);
            assert_eq!(NET_RESET_GEN.load(Ordering::SeqCst), gen_before);

            // Valid authenticated POST -> 204, flushes DNS_CACHE and swaps HTTP/HLS_HTTP pools!
            let r204 = local_http()
                .post(format!("http://127.0.0.1:{port}/net-reset/{tok}"))
                .send()
                .await
                .unwrap();
            assert_eq!(r204.status().as_u16(), 204);
            assert_eq!(NET_RESET_GEN.load(Ordering::SeqCst), gen_before + 1);
            assert!(
                dns_cache_get("reset-probe.example").is_none(),
                "POST /net-reset/<tok> must flush DNS_CACHE"
            );
        });
    }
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
