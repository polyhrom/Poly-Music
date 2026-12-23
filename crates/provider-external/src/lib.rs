//! `provider-external` — keyless, zero-registration third-party audio sources
//! for Poly Music's «Другой источник» (Switch Source) picker.
//!
//! Queries 5 open audio providers in parallel with strict per-provider timeouts,
//! first-class FLAC detection, and SSRF-safe structured external IDs (raw URLs
//! are never accepted):
//!
//! * **Internet Archive (`archive.org`)** — direct `.flac` (lossless) / `.mp3`
//! * **Audius (`api.audius.co`)** — original `.flac`/`.wav` downloads + 320 kbps MP3
//! * **Hearthis.at (`api-v2.hearthis.at`)** — lossless `.flac`/`.wav` downloads + MP3 streams
//! * **Bilibili (`api.bilibili.com`)** — public DASH AAC 192 kbps audio
//! * **Piped** — public YouTube mirror Opus/M4A audio with host circuit breaker

use std::collections::{HashMap, HashSet, VecDeque};
use std::net::IpAddr;
#[cfg(any(feature = "ssrf-dns-guard", test))]
use std::net::Ipv4Addr;
#[cfg(feature = "ssrf-dns-guard")]
use std::net::{SocketAddr, ToSocketAddrs};
use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};
#[cfg(feature = "ssrf-dns-guard")]
use std::sync::Arc;
use std::sync::{LazyLock, Mutex as StdMutex};
use std::time::{Duration, Instant};

use polyhrome_shared::{ProviderError, SearchCandidate};
use serde_json::Value;

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) \
                  Chrome/131.0.0.0 Safari/537.36";

const PROVIDER_TIMEOUT: Duration = Duration::from_millis(5500);
const ARCHIVE_META_TIMEOUT: Duration = Duration::from_millis(3500);
const PIPED_HOST_TIMEOUT: Duration = Duration::from_millis(3500);
const PIPED_OVERALL_TIMEOUT: Duration = Duration::from_secs(8);
#[cfg(feature = "ssrf-dns-guard")]
const DNS_VERIFY_TIMEOUT: Duration = Duration::from_secs(3);
const PIPED_COOLDOWN: Duration = Duration::from_secs(90);

const SEARCH_CACHE_MAX: usize = 64;
const SEARCH_CACHE_TTL: Duration = Duration::from_secs(180);
const BILI_COOKIE_TTL: Duration = Duration::from_secs(6 * 3600);
const ARCHIVE_MAX_FILE_BYTES: u64 = 180 * 1024 * 1024;

const PIPED_HOSTS: &[&str] = &[
    "https://pipedapi.kavin.rocks",
    "https://pipedapi.adminforge.de",
    "https://api.piped.private.coffee",
    "https://pipedapi.drgns.space",
];

#[cfg(any(feature = "ssrf-dns-guard", test))]
fn is_blocked_ipv4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    ip.is_private()
        || ip.is_loopback()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.is_broadcast()
        || ip.is_multicast()
        || ip.is_documentation()
        || a == 0
        || (a == 100 && (64..=127).contains(&b))
        || (a == 192 && b == 0 && c == 0)
        || (a == 192 && b == 88 && c == 99)
        || (a == 198 && (b == 18 || b == 19))
        || a >= 240
}

#[cfg(any(feature = "ssrf-dns-guard", test))]
fn is_blocked_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_blocked_ipv4(v4),
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_blocked_ipv4(v4);
            }
            let segs = v6.segments();
            // RFC 6052 well-known NAT64 prefix 64:ff9b::/96: check embedded IPv4.
            // (RFC 8215 local-use NAT64 64:ff9b:1::/48 falls through and is blocked.)
            if segs[0..6] == [0x0064, 0xff9b, 0, 0, 0, 0] {
                let embedded = Ipv4Addr::new(
                    (segs[6] >> 8) as u8,
                    (segs[6] & 0xff) as u8,
                    (segs[7] >> 8) as u8,
                    (segs[7] & 0xff) as u8,
                );
                return is_blocked_ipv4(embedded);
            }
            // Strict global unicast allowlist: 2000::/3 only.
            if (segs[0] & 0xe000) != 0x2000 {
                return true;
            }
            // Exclude non-public / tunneling / documentation blocks inside 2000::/3:
            // Teredo 2001::/32, Benchmarking 2001:2::/48, ORCHID 2001:10::/28,
            // ORCHIDv2 2001:20::/28, Documentation 2001:db8::/32, 6to4 2002::/16,
            // Documentation 3fff::/20.
            (segs[0] == 0x2001
                && (segs[1] == 0x0000
                    || (segs[1] == 0x0002 && segs[2] == 0x0000)
                    || (segs[1] & 0xfff0) == 0x0010
                    || (segs[1] & 0xfff0) == 0x0020
                    || segs[1] == 0x0db8))
                || segs[0] == 0x2002
                || (segs[0] == 0x3fff && (segs[1] & 0xf000) == 0x0000)
        }
    }
}

/// Whether DNS resolution should block `ip` under the active build configuration.
/// In client builds (default), Fake-IP TUN (`198.18.0.0/15`, `10.x`, `100.64.0.0/10`)
/// and local proxies (`127.0.0.1`) must be permitted; in server builds (`ssrf-dns-guard`),
/// all non-public IPs are strictly rejected.
#[cfg(test)]
fn dns_guard_blocks_ip(ip: IpAddr) -> bool {
    #[cfg(feature = "ssrf-dns-guard")]
    {
        is_blocked_ip(ip)
    }
    #[cfg(not(feature = "ssrf-dns-guard"))]
    {
        let _ = ip;
        false
    }
}

fn looks_numeric_or_hex_ip_host(host: &str) -> bool {
    !host.is_empty()
        && host.split('.').all(|lbl| {
            !lbl.is_empty()
                && (lbl.bytes().all(|b| b.is_ascii_digit())
                    || lbl
                        .strip_prefix("0x")
                        .or_else(|| lbl.strip_prefix("0X"))
                        .is_some_and(|hex| {
                            !hex.is_empty() && hex.bytes().all(|b| b.is_ascii_hexdigit())
                        }))
        })
}

fn is_public_domain_name(host: &str) -> bool {
    let h = host.to_ascii_lowercase();
    if h.is_empty()
        || !h.contains('.')
        || h.starts_with('.')
        || h.ends_with('.')
        || h.contains("..")
        || !h
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
    {
        return false;
    }
    if h == "localhost"
        || h.ends_with(".localhost")
        || h.ends_with(".local")
        || h.ends_with(".internal")
        || h.ends_with(".arpa")
        || h.ends_with(".lan")
        || h.ends_with(".intranet")
        || h.parse::<IpAddr>().is_ok()
        || looks_numeric_or_hex_ip_host(&h)
    {
        return false;
    }
    true
}

#[cfg(feature = "ssrf-dns-guard")]
struct SafePublicDnsResolver;

#[cfg(feature = "ssrf-dns-guard")]
impl reqwest::dns::Resolve for SafePublicDnsResolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().to_ascii_lowercase();
        Box::pin(async move {
            if !is_public_domain_name(&host) {
                return Err(Box::new(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "blocked non-public host",
                )) as Box<dyn std::error::Error + Send + Sync>);
            }
            let lookup_host = host.clone();
            let resolved = tokio::time::timeout(
                DNS_VERIFY_TIMEOUT,
                tokio::task::spawn_blocking(move || {
                    (lookup_host.as_str(), 443u16)
                        .to_socket_addrs()
                        .map(|it| it.collect::<Vec<SocketAddr>>())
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
            if resolved.is_empty() || resolved.iter().any(|sa| is_blocked_ip(sa.ip())) {
                return Err(Box::new(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "DNS resolved to blocked non-public IP",
                )) as Box<dyn std::error::Error + Send + Sync>);
            }
            let addrs: reqwest::dns::Addrs = Box::new(resolved.into_iter());
            Ok(addrs)
        })
    }
}

fn safe_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects");
        }
        if !is_safe_public_https_url(attempt.url().as_str()) {
            return attempt.error("blocked redirect target");
        }
        attempt.follow()
    })
}

async fn verify_public_https_url_dns(url: &str) -> bool {
    if !is_safe_public_https_url(url) {
        return false;
    }
    #[cfg(feature = "ssrf-dns-guard")]
    {
        let Ok(parsed) = reqwest::Url::parse(url) else {
            return false;
        };
        let Some(host) = parsed.host_str().map(str::to_ascii_lowercase) else {
            return false;
        };
        if !is_public_domain_name(&host) {
            return false;
        }
        let res = tokio::time::timeout(
            DNS_VERIFY_TIMEOUT,
            tokio::task::spawn_blocking(move || {
                (host.as_str(), 443u16)
                    .to_socket_addrs()
                    .map(|it| it.collect::<Vec<SocketAddr>>())
            }),
        )
        .await;
        match res {
            Ok(Ok(Ok(addrs))) => !addrs.is_empty() && !addrs.iter().any(|sa| is_blocked_ip(sa.ip())),
            _ => false,
        }
    }
    #[cfg(not(feature = "ssrf-dns-guard"))]
    {
        true
    }
}

static CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    let builder = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(4))
        .timeout(Duration::from_secs(10))
        .pool_idle_timeout(Duration::from_secs(90))
        .tcp_nodelay(true)
        .redirect(safe_redirect_policy())
        .user_agent(UA);
    #[cfg(feature = "ssrf-dns-guard")]
    let builder = builder.dns_resolver(Arc::new(SafePublicDnsResolver));
    builder.build().expect("provider-external HTTP client")
});

type SearchCacheEntry = (String, Vec<SearchCandidate>, Instant);

static SEARCH_CACHE: LazyLock<StdMutex<VecDeque<SearchCacheEntry>>> =
    LazyLock::new(|| StdMutex::new(VecDeque::new()));

static PIPED_COOLDOWN_UNTIL: LazyLock<StdMutex<HashMap<&'static str, Instant>>> =
    LazyLock::new(|| StdMutex::new(HashMap::new()));

static PIPED_PREFERRED_IDX: AtomicUsize = AtomicUsize::new(0);

static BILI_COOKIE: LazyLock<StdMutex<Option<(String, Instant)>>> =
    LazyLock::new(|| StdMutex::new(None));

/// Resolved audio stream returned by [`stream_source`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExternalStream {
    pub url: String,
    pub content_type: String,
    pub user_agent: Option<String>,
    pub referer: Option<String>,
    pub is_flac: bool,
}

fn net(source: &str, e: impl std::fmt::Display) -> ProviderError {
    ProviderError::Network(format!("{source}: {e}"))
}

// ---------------------------------------------------------------------------
// Strict SSRF-safe structured ID validation & helpers
// ---------------------------------------------------------------------------

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn percent_encode_segment(s: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(s.len());
    for &b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0F) as usize] as char);
        }
    }
    out
}

fn percent_decode_strict(s: &str) -> Option<String> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return None;
            }
            let hi = hex_val(bytes[i + 1])?;
            let lo = hex_val(bytes[i + 2])?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn encode_archive_filename(raw_name: &str) -> Option<String> {
    let trimmed = raw_name.trim_start_matches('/');
    if trimmed.is_empty() {
        return None;
    }
    let mut encoded_parts = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." || seg.contains("..") {
            return None;
        }
        if seg.bytes().any(|b| b < 0x20 || b == 0x7f)
            || seg.contains(['\\', '?', '#', '@'])
        {
            return None;
        }
        let enc = percent_encode_segment(seg);
        if enc.contains("..") {
            return None;
        }
        encoded_parts.push(enc);
    }
    let joined = encoded_parts.join("/");
    if joined.len() <= 360 {
        Some(joined)
    } else {
        None
    }
}

fn archive_ident_ok(ident: &str) -> bool {
    if ident.is_empty() || ident.len() > 128 {
        return false;
    }
    if ident.starts_with('.') || ident.starts_with('-') || ident.contains("..") {
        return false;
    }
    ident
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn archive_encoded_path_ok(path: &str) -> bool {
    if path.is_empty() || path.len() > 360 || path.starts_with('/') || path.ends_with('/') {
        return false;
    }
    if !path
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'~' | b'%' | b'-' | b'/'))
    {
        return false;
    }
    for seg in path.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return false;
        }
        let Some(decoded) = percent_decode_strict(seg) else {
            return false;
        };
        if decoded.is_empty()
            || decoded == "."
            || decoded == ".."
            || decoded.contains("..")
            || decoded.contains(['/', '\\', '?', '#', '@'])
            || decoded.bytes().any(|b| b < 0x20 || b == 0x7f)
        {
            return false;
        }
    }
    true
}

fn slug_ok(s: &str, max_len: usize) -> bool {
    if s.is_empty() || s.len() > max_len || s == "." || s == ".." || s.contains("..") {
        return false;
    }
    s.bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn is_safe_cid(cid: &str) -> bool {
    (16..=128).contains(&cid.len()) && cid.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn is_valid_yt_video_id(id: &str) -> bool {
    id.len() == 11
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn is_valid_bvid(bvid: &str) -> bool {
    bvid.starts_with("BV")
        && (10..=16).contains(&bvid.len())
        && bvid.bytes().all(|b| b.is_ascii_alphanumeric())
}

/// Strictly validates a structured `provider-external` ID.
///
/// Rejects raw URLs, `..`, `?`, `#`, whitespace, control characters, unknown
/// prefixes, and malformed path segments so SSRF / path traversal is impossible.
pub fn id_ok(id: &str) -> bool {
    if id.is_empty() || id.len() > 512 {
        return false;
    }
    if id.contains("..") || id.contains(['?', '#', '\\', '@']) {
        return false;
    }
    if id
        .chars()
        .any(|c| c.is_whitespace() || (c as u32) < 0x20 || c as u32 == 0x7f)
    {
        return false;
    }

    if let Some(rest) = id.strip_prefix("archive-flac:") {
        let Some((ident, file)) = rest.split_once('/') else {
            return false;
        };
        if !archive_ident_ok(ident) || !archive_encoded_path_ok(file) {
            return false;
        }
        let Some(last_seg) = file.rsplit('/').next().and_then(percent_decode_strict) else {
            return false;
        };
        let lower = last_seg.to_ascii_lowercase();
        lower.ends_with(".flac") || lower.ends_with(".wav")
    } else if let Some(rest) = id.strip_prefix("archive:") {
        let Some((ident, file)) = rest.split_once('/') else {
            return false;
        };
        if !archive_ident_ok(ident) || !archive_encoded_path_ok(file) {
            return false;
        }
        let Some(last_seg) = file.rsplit('/').next().and_then(percent_decode_strict) else {
            return false;
        };
        last_seg.to_ascii_lowercase().ends_with(".mp3")
    } else if let Some(track_id) = id
        .strip_prefix("audius-flac:")
        .or_else(|| id.strip_prefix("audius:"))
    {
        (1..=64).contains(&track_id.len())
            && track_id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    } else if let Some(rest) = id
        .strip_prefix("hearthis-flac:")
        .or_else(|| id.strip_prefix("hearthis:"))
    {
        let Some((user, slug)) = rest.split_once('/') else {
            return false;
        };
        !slug.contains('/') && slug_ok(user, 128) && slug_ok(slug, 128)
    } else if let Some(vid) = id.strip_prefix("piped:") {
        is_valid_yt_video_id(vid)
    } else if let Some(bvid) = id.strip_prefix("bilibili:") {
        is_valid_bvid(bvid)
    } else {
        false
    }
}

/// Returns `true` if `id` is a valid lossless FLAC external ID.
pub fn is_flac_id(id: &str) -> bool {
    id_ok(id)
        && (id.starts_with("archive-flac:")
            || id.starts_with("audius-flac:")
            || id.starts_with("hearthis-flac:"))
}

/// Human-readable sub-source badge label for a `provider-external` ID.
pub fn sub_source_label(id: &str) -> &'static str {
    if id.starts_with("archive-flac:") || id.starts_with("archive:") {
        "Archive.org"
    } else if id.starts_with("audius-flac:") || id.starts_with("audius:") {
        "Audius"
    } else if id.starts_with("hearthis-flac:") || id.starts_with("hearthis:") {
        "Hearthis"
    } else if id.starts_with("piped:") {
        "Piped"
    } else if id.starts_with("bilibili:") {
        "Bilibili"
    } else {
        "Внешний"
    }
}

// ---------------------------------------------------------------------------
// URL allowlisting, text & duration utilities
// ---------------------------------------------------------------------------

fn https_host_is(url: &str, domain: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    if rest
        .chars()
        .any(|c| c.is_whitespace() || (c as u32) < 0x20 || c as u32 == 0x7f)
    {
        return false;
    }
    let Some(host) = rest.split(['/', '?', '#']).next() else {
        return false;
    };
    if host.is_empty() || host.contains(['@', ':', '\\']) {
        return false;
    }
    let host = host.to_ascii_lowercase();
    host == domain || host.ends_with(&format!(".{domain}"))
}

fn is_safe_public_https_url(url: &str) -> bool {
    if url.len() > 4096 {
        return false;
    }
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    if rest
        .chars()
        .any(|c| c.is_whitespace() || (c as u32) < 0x20 || c as u32 == 0x7f)
    {
        return false;
    }
    let Some(authority) = rest.split(['/', '?', '#']).next() else {
        return false;
    };
    if authority.is_empty() || authority.contains(['@', '\\', '[', ']']) {
        return false;
    }
    let raw_host = match authority.split_once(':') {
        Some((h, port)) => {
            if port != "443" {
                return false;
            }
            h
        }
        None => authority,
    };
    if !is_public_domain_name(raw_host) {
        return false;
    }
    let Ok(parsed) = reqwest::Url::parse(url) else {
        return false;
    };
    if parsed.scheme() != "https"
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.port().is_some()
    {
        return false;
    }
    let Some(parsed_host) = parsed.host_str() else {
        return false;
    };
    if parsed_host.starts_with('[')
        || parsed_host.parse::<IpAddr>().is_ok()
        || !is_public_domain_name(parsed_host)
    {
        return false;
    }
    true
}

fn normalize_https_thumb(raw: Option<&str>) -> Option<String> {
    let s = raw?.trim();
    if s.is_empty() {
        return None;
    }
    let url = if let Some(rest) = s.strip_prefix("//") {
        format!("https://{rest}")
    } else if s.starts_with("https://") {
        s.to_string()
    } else {
        return None;
    };
    is_safe_public_https_url(&url).then_some(url)
}

fn strip_html_tags(input: &str) -> String {
    let mut plain = String::with_capacity(input.len());
    let mut in_tag = false;
    for ch in input.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => plain.push(ch),
            _ => {}
        }
    }
    let unescaped = plain
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&nbsp;", " ")
        .replace("&amp;", "&");
    unescaped.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn parse_duration_str(s: &str) -> Option<f64> {
    let s = s.trim();
    if s.is_empty() {
        return None;
    }
    if s.contains(':') {
        let mut total = 0.0f64;
        let parts: Vec<&str> = s.split(':').collect();
        if !(2..=3).contains(&parts.len()) {
            return None;
        }
        for part in parts {
            let val: f64 = part.trim().parse().ok()?;
            if !val.is_finite() || val < 0.0 {
                return None;
            }
            total = total * 60.0 + val;
        }
        (total > 0.0 && total <= 86_400.0).then_some(total)
    } else {
        let val: f64 = s.parse().ok()?;
        (val.is_finite() && val > 0.0 && val <= 86_400.0).then_some(val)
    }
}

fn parse_duration_val(v: &Value) -> Option<f64> {
    if let Some(n) = v.as_f64() {
        (n.is_finite() && n > 0.0 && n <= 86_400.0).then_some(n)
    } else if let Some(s) = v.as_str() {
        parse_duration_str(s)
    } else {
        None
    }
}

fn parse_u64_val(v: &Value) -> Option<u64> {
    v.as_u64()
        .or_else(|| v.as_str().and_then(|s| s.trim().parse::<u64>().ok()))
}

fn value_first_str(v: &Value) -> Option<String> {
    if let Some(s) = v.as_str() {
        let t = s.trim();
        (!t.is_empty()).then(|| t.to_string())
    } else if let Some(arr) = v.as_array() {
        arr.iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .find(|s| !s.is_empty())
            .map(str::to_string)
    } else {
        None
    }
}

fn is_lossless_audio_filename(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    lower.ends_with(".flac") || lower.ends_with(".wav")
}

fn query_tokens(query: &str) -> Vec<String> {
    let all: Vec<String> = query
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .map(|s| s.to_lowercase())
        .collect();
    let long: Vec<String> = all
        .iter()
        .filter(|t| t.chars().count() >= 2)
        .cloned()
        .collect();
    if long.is_empty() {
        all
    } else {
        long
    }
}

// ---------------------------------------------------------------------------
// Bounded TTL Search Cache (64 entries, 180s)
// ---------------------------------------------------------------------------

fn cache_key(query: &str) -> String {
    query
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn cache_get(key: &str) -> Option<Vec<SearchCandidate>> {
    let mut q = SEARCH_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    let now = Instant::now();
    q.retain(|(_, _, at)| now.duration_since(*at) < SEARCH_CACHE_TTL);
    let pos = q.iter().position(|(k, _, _)| k == key)?;
    let entry = q.remove(pos)?;
    let res = entry.1.clone();
    q.push_back(entry);
    Some(res)
}

fn cache_put(key: String, list: Vec<SearchCandidate>) {
    if key.is_empty() || list.is_empty() {
        return;
    }
    let mut q = SEARCH_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(pos) = q.iter().position(|(k, _, _)| k == &key) {
        q.remove(pos);
    }
    while q.len() >= SEARCH_CACHE_MAX {
        q.pop_front();
    }
    q.push_back((key, list, Instant::now()));
}

// ---------------------------------------------------------------------------
// 1. Internet Archive (archive.org) — Direct FLAC / MP3
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct ArchiveDoc {
    identifier: String,
    title: String,
    creator: Option<String>,
}

fn build_archive_lucene_query(query: &str) -> Option<String> {
    let tokens = query_tokens(query);
    if tokens.is_empty() {
        return None;
    }
    let inner = tokens
        .into_iter()
        .take(8)
        .collect::<Vec<_>>()
        .join(" AND ");
    Some(format!("mediatype:audio AND format:Flac AND ({inner})"))
}

fn parse_archive_search_docs(v: &Value) -> Vec<ArchiveDoc> {
    let Some(docs) = v.pointer("/response/docs").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for doc in docs {
        let Some(identifier) = doc.get("identifier").and_then(Value::as_str) else {
            continue;
        };
        if !archive_ident_ok(identifier) {
            continue;
        }
        let title = doc
            .get("title")
            .and_then(value_first_str)
            .unwrap_or_else(|| identifier.to_string());
        let creator = doc.get("creator").and_then(value_first_str);
        out.push(ArchiveDoc {
            identifier: identifier.to_string(),
            title,
            creator,
        });
    }
    out
}

fn clean_filename_title(name: &str) -> String {
    let base = name.rsplit('/').next().unwrap_or(name);
    let stem = base
        .rsplit_once('.')
        .map(|(s, _)| s)
        .unwrap_or(base)
        .replace(['_', '+'], " ");
    stem.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn pick_archive_files(doc: &ArchiveDoc, files_json: &Value, query: &str) -> Vec<SearchCandidate> {
    let Some(files) = files_json.get("result").and_then(Value::as_array) else {
        return Vec::new();
    };
    let tokens = query_tokens(query);
    let doc_haystack = format!(
        "{} {}",
        doc.title.to_lowercase(),
        doc.creator.as_deref().unwrap_or("").to_lowercase()
    );

    let mut flac_scored: Vec<(i32, SearchCandidate)> = Vec::new();
    let mut mp3_scored: Vec<(i32, SearchCandidate)> = Vec::new();

    for f in files {
        let Some(name) = f.get("name").and_then(Value::as_str) else {
            continue;
        };
        let lower_name = name.to_ascii_lowercase();
        let format_str = f
            .get("format")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_ascii_lowercase();

        let is_flac = lower_name.ends_with(".flac")
            || (format_str.contains("flac") && lower_name.ends_with(".flac"));
        let is_mp3 = !is_flac && lower_name.ends_with(".mp3");
        if !is_flac && !is_mp3 {
            continue;
        }

        if let Some(size) = f.get("size").and_then(parse_u64_val) {
            if size == 0 || size >= ARCHIVE_MAX_FILE_BYTES {
                continue;
            }
        }

        let Some(encoded_name) = encode_archive_filename(name) else {
            continue;
        };
        let prefix = if is_flac { "archive-flac" } else { "archive" };
        let external_id = format!("{prefix}:{}/{encoded_name}", doc.identifier);
        if !id_ok(&external_id) {
            continue;
        }

        let duration_sec = f.get("length").and_then(parse_duration_val);
        let file_title = f
            .get("title")
            .and_then(value_first_str)
            .unwrap_or_else(|| {
                let cleaned = clean_filename_title(name);
                if cleaned.is_empty() {
                    doc.title.clone()
                } else {
                    cleaned
                }
            });
        let artist = f
            .get("artist")
            .and_then(value_first_str)
            .or_else(|| f.get("creator").and_then(value_first_str))
            .or_else(|| doc.creator.clone());

        let file_haystack = format!(
            "{} {} {}",
            file_title.to_lowercase(),
            lower_name,
            artist.as_deref().unwrap_or("").to_lowercase()
        );

        let mut score = 0i32;
        for tok in &tokens {
            if file_haystack.contains(tok.as_str()) {
                score += 30;
            } else if doc_haystack.contains(tok.as_str()) {
                score += 10;
            }
        }
        if let Some(d) = duration_sec {
            if (60.0..=900.0).contains(&d) {
                score += 12;
            } else if d < 20.0 {
                score -= 20;
            }
        }
        if f.get("title").and_then(value_first_str).is_some() {
            score += 5;
        }

        let description = if doc.title != file_title {
            Some(doc.title.clone())
        } else {
            None
        };

        let cand = SearchCandidate {
            external_id,
            provider_id: "external".to_string(),
            title: file_title,
            artist,
            duration_sec,
            channel_or_uploader: Some(if is_flac {
                "Archive.org · FLAC".to_string()
            } else {
                "Archive.org".to_string()
            }),
            is_live: false,
            thumbnail_url: Some(format!(
                "https://archive.org/services/img/{}",
                doc.identifier
            )),
            bitrate_kbps: Some(if is_flac { 900 } else { 256 }),
            codec: Some(if is_flac {
                "flac".to_string()
            } else {
                "mp3".to_string()
            }),
            description,
        };

        if is_flac {
            flac_scored.push((score, cand));
        } else {
            mp3_scored.push((score, cand));
        }
    }

    let mut chosen = if !flac_scored.is_empty() {
        flac_scored
    } else {
        mp3_scored
    };
    chosen.sort_by_key(|b| std::cmp::Reverse(b.0));
    chosen.into_iter().take(2).map(|(_, c)| c).collect()
}

async fn fetch_archive_item_files(doc: ArchiveDoc, query: String) -> Vec<SearchCandidate> {
    let url = format!("https://archive.org/metadata/{}/files", doc.identifier);
    let fut = async {
        let resp = CLIENT.get(&url).send().await.ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let json: Value = resp.json().await.ok()?;
        Some(pick_archive_files(&doc, &json, &query))
    };
    tokio::time::timeout(ARCHIVE_META_TIMEOUT, fut)
        .await
        .ok()
        .flatten()
        .unwrap_or_default()
}

async fn search_archive(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let Some(lucene_q) = build_archive_lucene_query(query) else {
        return Ok(Vec::new());
    };
    let resp = CLIENT
        .get("https://archive.org/advancedsearch.php")
        .query(&[
            ("q", lucene_q.as_str()),
            ("fl[]", "identifier"),
            ("fl[]", "title"),
            ("fl[]", "creator"),
            ("rows", "6"),
            ("output", "json"),
        ])
        .send()
        .await
        .map_err(|e| net("Archive.org", e))?;
    if !resp.status().is_success() {
        return Err(net("Archive.org", format!("HTTP {}", resp.status())));
    }
    let json: Value = resp.json().await.map_err(|e| net("Archive.org", e))?;
    let docs: Vec<ArchiveDoc> = parse_archive_search_docs(&json)
        .into_iter()
        .take(4)
        .collect();
    if docs.is_empty() {
        return Ok(Vec::new());
    }

    let q_owned = query.to_string();
    let mut iter = docs.into_iter();
    let f0 = iter
        .next()
        .map(|d| fetch_archive_item_files(d, q_owned.clone()));
    let f1 = iter
        .next()
        .map(|d| fetch_archive_item_files(d, q_owned.clone()));
    let f2 = iter
        .next()
        .map(|d| fetch_archive_item_files(d, q_owned.clone()));
    let f3 = iter.next().map(|d| fetch_archive_item_files(d, q_owned));

    let (r0, r1, r2, r3) = tokio::join!(
        async {
            match f0 {
                Some(f) => f.await,
                None => Vec::new(),
            }
        },
        async {
            match f1 {
                Some(f) => f.await,
                None => Vec::new(),
            }
        },
        async {
            match f2 {
                Some(f) => f.await,
                None => Vec::new(),
            }
        },
        async {
            match f3 {
                Some(f) => f.await,
                None => Vec::new(),
            }
        }
    );

    let mut out = Vec::with_capacity(r0.len() + r1.len() + r2.len() + r3.len());
    out.extend(r0);
    out.extend(r1);
    out.extend(r2);
    out.extend(r3);
    Ok(out)
}

// ---------------------------------------------------------------------------
// 2. Audius (api.audius.co) — Original FLAC/WAV + 320 kbps MP3
// ---------------------------------------------------------------------------

fn parse_audius_search(v: &Value) -> Vec<SearchCandidate> {
    let Some(items) = v.get("data").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        if item
            .get("is_stream_gated")
            .and_then(Value::as_bool)
            .unwrap_or(false)
        {
            continue;
        }
        let Some(track_id) = item.get("id").and_then(Value::as_str) else {
            continue;
        };
        let Some(title) = item.get("title").and_then(Value::as_str).map(str::trim) else {
            continue;
        };
        if title.is_empty() {
            continue;
        }

        let is_downloadable = item
            .get("is_downloadable")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let is_original_available = item
            .get("is_original_available")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let is_download_gated = item
            .get("is_download_gated")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let orig_filename = item
            .get("orig_filename")
            .and_then(Value::as_str)
            .unwrap_or("");
        let orig_cid = item
            .get("orig_file_cid")
            .and_then(Value::as_str)
            .unwrap_or("");

        let is_flac = is_downloadable
            && is_original_available
            && !is_download_gated
            && is_lossless_audio_filename(orig_filename)
            && is_safe_cid(orig_cid);

        let external_id = if is_flac {
            format!("audius-flac:{track_id}")
        } else {
            format!("audius:{track_id}")
        };
        if !id_ok(&external_id) {
            continue;
        }

        let artist = item
            .pointer("/user/name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let duration_sec = item.get("duration").and_then(parse_duration_val);
        let thumbnail_url = normalize_https_thumb(
            item.pointer("/artwork/480x480")
                .or_else(|| item.pointer("/artwork/150x150"))
                .or_else(|| item.pointer("/artwork/1000x1000"))
                .and_then(Value::as_str),
        );
        let description = item
            .get("genre")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        out.push(SearchCandidate {
            external_id,
            provider_id: "external".to_string(),
            title: title.to_string(),
            artist,
            duration_sec,
            channel_or_uploader: Some(if is_flac {
                "Audius · FLAC".to_string()
            } else {
                "Audius".to_string()
            }),
            is_live: false,
            thumbnail_url,
            bitrate_kbps: Some(if is_flac { 900 } else { 320 }),
            codec: Some(if is_flac {
                "flac".to_string()
            } else {
                "mp3".to_string()
            }),
            description,
        });
    }
    out
}

fn parse_audius_flac_stream(track_id: &str, v: &Value) -> ExternalStream {
    let mp3_fallback = ExternalStream {
        url: format!("https://api.audius.co/v1/tracks/{track_id}/stream?app_name=PolyMusic"),
        content_type: "audio/mpeg".to_string(),
        user_agent: Some(UA.to_string()),
        referer: None,
        is_flac: false,
    };
    let Some(data) = v.get("data") else {
        return mp3_fallback;
    };
    let is_downloadable = data
        .get("is_downloadable")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let is_original_available = data
        .get("is_original_available")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let is_download_gated = data
        .get("is_download_gated")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let orig_filename = data
        .get("orig_filename")
        .and_then(Value::as_str)
        .unwrap_or("");
    let orig_cid = data
        .get("orig_file_cid")
        .and_then(Value::as_str)
        .unwrap_or("");

    if !is_downloadable
        || !is_original_available
        || is_download_gated
        || !is_lossless_audio_filename(orig_filename)
        || !is_safe_cid(orig_cid)
    {
        return mp3_fallback;
    }

    // 1. Modern Audius storage v2 provides a pre-signed `data.download.url`
    //    pointing directly to `orig_file_cid`.
    let content_type = if orig_filename.to_ascii_lowercase().ends_with(".wav") {
        "audio/wav"
    } else {
        "audio/flac"
    };

    if let Some(signed_url) = data.pointer("/download/url").and_then(Value::as_str) {
        let trimmed = signed_url.trim();
        if is_safe_public_https_url(trimmed) && trimmed.contains(orig_cid) {
            return ExternalStream {
                url: trimmed.to_string(),
                content_type: content_type.to_string(),
                user_agent: Some(UA.to_string()),
                referer: None,
                is_flac: true,
            };
        }
    }

    // 2. Fallback: build direct content node URL from mirrors / creator_node_endpoint.
    let mirror_node = data
        .pointer("/download/mirrors")
        .or_else(|| data.get("orig_mirrors"))
        .and_then(Value::as_array)
        .and_then(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .find(|u| is_safe_public_https_url(u))
        })
        .or_else(|| {
            data.pointer("/user/creator_node_endpoint")
                .and_then(Value::as_str)
                .and_then(|s| {
                    s.split(',')
                        .map(str::trim)
                        .find(|u| is_safe_public_https_url(u))
                })
        });

    let Some(node) = mirror_node else {
        return mp3_fallback;
    };
    let base = node.trim_end_matches('/');
    let url = format!("{base}/content/{orig_cid}");
    if !is_safe_public_https_url(&url) {
        return mp3_fallback;
    }

    ExternalStream {
        url,
        content_type: content_type.to_string(),
        user_agent: Some(UA.to_string()),
        referer: None,
        is_flac: true,
    }
}

async fn search_audius(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let resp = CLIENT
        .get("https://api.audius.co/v1/tracks/search")
        .query(&[
            ("query", query),
            ("limit", "10"),
            ("app_name", "PolyMusic"),
        ])
        .send()
        .await
        .map_err(|e| net("Audius", e))?;
    if !resp.status().is_success() {
        return Err(net("Audius", format!("HTTP {}", resp.status())));
    }
    let json: Value = resp.json().await.map_err(|e| net("Audius", e))?;
    Ok(parse_audius_search(&json))
}

// ---------------------------------------------------------------------------
// 3. Hearthis.at (api-v2.hearthis.at) — Lossless Downloads + MP3 Streams
// ---------------------------------------------------------------------------

fn is_hearthis_host(url: &str) -> bool {
    https_host_is(url, "hearthis.at") || https_host_is(url, "hearthis.app")
}

fn hearthis_is_downloadable(v: &Value) -> bool {
    match v.get("downloadable") {
        Some(Value::String(s)) => s.trim() == "1" || s.eq_ignore_ascii_case("true"),
        Some(Value::Number(n)) => n.as_u64() == Some(1),
        Some(Value::Bool(b)) => *b,
        _ => false,
    }
}

fn parse_hearthis_search(v: &Value) -> Vec<SearchCandidate> {
    let Some(items) = v.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        let Some(user_slug) = item.pointer("/user/permalink").and_then(Value::as_str) else {
            continue;
        };
        let Some(track_slug) = item.get("permalink").and_then(Value::as_str) else {
            continue;
        };
        let Some(title) = item.get("title").and_then(Value::as_str).map(str::trim) else {
            continue;
        };
        if title.is_empty() {
            continue;
        }

        let download_filename = item
            .get("download_filename")
            .and_then(Value::as_str)
            .unwrap_or("");
        let download_url = item
            .get("download_url")
            .and_then(Value::as_str)
            .unwrap_or("");
        let stream_url = item
            .get("stream_url")
            .and_then(Value::as_str)
            .unwrap_or("");

        let has_lossless = hearthis_is_downloadable(item)
            && is_lossless_audio_filename(download_filename)
            && is_hearthis_host(download_url);
        let has_stream = is_hearthis_host(stream_url);

        if !has_lossless && !has_stream {
            continue;
        }

        let external_id = if has_lossless {
            format!("hearthis-flac:{user_slug}/{track_slug}")
        } else {
            format!("hearthis:{user_slug}/{track_slug}")
        };
        if !id_ok(&external_id) {
            continue;
        }

        let artist = item
            .pointer("/user/username")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let duration_sec = item.get("duration").and_then(parse_duration_val);
        let thumbnail_url = normalize_https_thumb(
            item.get("artwork_url")
                .or_else(|| item.get("thumb_hires"))
                .or_else(|| item.get("thumb"))
                .and_then(Value::as_str),
        );
        let description = item
            .get("genre")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        out.push(SearchCandidate {
            external_id,
            provider_id: "external".to_string(),
            title: title.to_string(),
            artist,
            duration_sec,
            channel_or_uploader: Some(if has_lossless {
                "Hearthis · FLAC".to_string()
            } else {
                "Hearthis".to_string()
            }),
            is_live: false,
            thumbnail_url,
            bitrate_kbps: Some(if has_lossless { 900 } else { 320 }),
            codec: Some(if has_lossless {
                "flac".to_string()
            } else {
                "mp3".to_string()
            }),
            description,
        });
    }
    out
}

fn parse_hearthis_stream(want_flac: bool, v: &Value) -> Result<ExternalStream, ProviderError> {
    if want_flac {
        let download_filename = v
            .get("download_filename")
            .and_then(Value::as_str)
            .unwrap_or("");
        if let Some(dl_url) = v.get("download_url").and_then(Value::as_str) {
            if hearthis_is_downloadable(v)
                && is_lossless_audio_filename(download_filename)
                && is_hearthis_host(dl_url)
            {
                let content_type = if download_filename.to_ascii_lowercase().ends_with(".wav") {
                    "audio/wav"
                } else {
                    "audio/flac"
                };
                return Ok(ExternalStream {
                    url: dl_url.to_string(),
                    content_type: content_type.to_string(),
                    user_agent: Some(UA.to_string()),
                    referer: Some("https://hearthis.at/".to_string()),
                    is_flac: true,
                });
            }
        }
    }

    let stream_url = v
        .get("stream_url")
        .and_then(Value::as_str)
        .filter(|u| is_hearthis_host(u))
        .ok_or_else(|| ProviderError::NotFound("Hearthis: допустимый поток не найден".to_string()))?;

    Ok(ExternalStream {
        url: stream_url.to_string(),
        content_type: "audio/mpeg".to_string(),
        user_agent: Some(UA.to_string()),
        referer: Some("https://hearthis.at/".to_string()),
        is_flac: false,
    })
}

async fn search_hearthis(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let resp = CLIENT
        .get("https://api-v2.hearthis.at/search/")
        .query(&[("t", query), ("page", "1"), ("count", "8")])
        .send()
        .await
        .map_err(|e| net("Hearthis", e))?;
    if !resp.status().is_success() {
        return Err(net("Hearthis", format!("HTTP {}", resp.status())));
    }
    let json: Value = resp.json().await.map_err(|e| net("Hearthis", e))?;
    Ok(parse_hearthis_search(&json))
}

// ---------------------------------------------------------------------------
// 4. Bilibili (api.bilibili.com) — Public DASH Audio (AAC 192k)
// ---------------------------------------------------------------------------

async fn bilibili_cookie() -> Option<String> {
    {
        let guard = BILI_COOKIE.lock().unwrap_or_else(|p| p.into_inner());
        if let Some((cookie, at)) = guard.as_ref() {
            if at.elapsed() < BILI_COOKIE_TTL {
                return Some(cookie.clone());
            }
        }
    }

    let resp = CLIENT
        .get("https://api.bilibili.com/x/frontend/finger/spi")
        .header("Referer", "https://www.bilibili.com/")
        .header("Origin", "https://www.bilibili.com")
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let json: Value = resp.json().await.ok()?;
    let b3 = json.pointer("/data/b_3").and_then(Value::as_str)?;
    if b3.is_empty() {
        return None;
    }
    let b4 = json.pointer("/data/b_4").and_then(Value::as_str).unwrap_or("");
    let cookie = if b4.is_empty() {
        format!("buvid3={b3}")
    } else {
        format!("buvid3={b3}; buvid4={b4}")
    };
    if let Ok(mut guard) = BILI_COOKIE.lock() {
        *guard = Some((cookie.clone(), Instant::now()));
    }
    Some(cookie)
}

fn parse_bilibili_search(v: &Value) -> Vec<SearchCandidate> {
    let Some(items) = v.pointer("/data/result").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        let Some(bvid) = item.get("bvid").and_then(Value::as_str) else {
            continue;
        };
        let external_id = format!("bilibili:{bvid}");
        if !id_ok(&external_id) {
            continue;
        }
        let Some(raw_title) = item.get("title").and_then(Value::as_str) else {
            continue;
        };
        let title = strip_html_tags(raw_title);
        if title.is_empty() {
            continue;
        }
        let artist = item
            .get("author")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let duration_sec = item.get("duration").and_then(parse_duration_val);
        let thumbnail_url = normalize_https_thumb(item.get("pic").and_then(Value::as_str));
        let description = item
            .get("description")
            .and_then(Value::as_str)
            .map(strip_html_tags)
            .filter(|s| !s.is_empty());

        out.push(SearchCandidate {
            external_id,
            provider_id: "external".to_string(),
            title,
            artist,
            duration_sec,
            channel_or_uploader: Some("Bilibili".to_string()),
            is_live: false,
            thumbnail_url,
            bitrate_kbps: Some(192),
            codec: Some("aac".to_string()),
            description,
        });
    }
    out
}

fn parse_bilibili_cid(v: &Value) -> Option<u64> {
    v.pointer("/data/cid")
        .and_then(parse_u64_val)
        .or_else(|| v.pointer("/data/pages/0/cid").and_then(parse_u64_val))
}

fn parse_bilibili_dash_audio(v: &Value) -> Option<ExternalStream> {
    let audios = v.pointer("/data/dash/audio").and_then(Value::as_array)?;
    let best = audios
        .iter()
        .filter_map(|entry| {
            let url = entry
                .get("baseUrl")
                .or_else(|| entry.get("base_url"))
                .and_then(Value::as_str)?;
            if !is_safe_public_https_url(url) {
                return None;
            }
            let bandwidth = entry.get("bandwidth").and_then(parse_u64_val).unwrap_or(0);
            let id = entry.get("id").and_then(parse_u64_val).unwrap_or(0);
            let mime = entry
                .get("mimeType")
                .or_else(|| entry.get("mime_type"))
                .and_then(Value::as_str)
                .map(|m| m.split(';').next().unwrap_or(m).trim().to_string())
                .filter(|m| m.starts_with("audio/"))
                .unwrap_or_else(|| "audio/mp4".to_string());
            Some(((bandwidth, id), url.to_string(), mime))
        })
        .max_by_key(|(rank, _, _)| *rank)?;

    Some(ExternalStream {
        url: best.1,
        content_type: best.2,
        user_agent: Some(UA.to_string()),
        referer: Some("https://www.bilibili.com/".to_string()),
        is_flac: false,
    })
}

async fn search_bilibili(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let cookie = bilibili_cookie().await;
    let mut req = CLIENT
        .get("https://api.bilibili.com/x/web-interface/search/type")
        .query(&[
            ("search_type", "video"),
            ("keyword", query),
            ("page_size", "6"),
        ])
        .header("Referer", "https://www.bilibili.com/")
        .header("Origin", "https://www.bilibili.com");
    if let Some(c) = cookie {
        req = req.header("Cookie", c);
    }
    let resp = req.send().await.map_err(|e| net("Bilibili", e))?;
    if !resp.status().is_success() {
        return Err(net("Bilibili", format!("HTTP {}", resp.status())));
    }
    let json: Value = resp.json().await.map_err(|e| net("Bilibili", e))?;
    if json.get("code").and_then(Value::as_i64).unwrap_or(-1) != 0 {
        let msg = json
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("API error");
        return Err(net("Bilibili", msg));
    }
    Ok(parse_bilibili_search(&json))
}

// ---------------------------------------------------------------------------
// 5. Piped (YouTube fallback mirrors) — Opus / M4A with host circuit breaker
// ---------------------------------------------------------------------------

fn piped_hosts_ordered(allow_cooling_fallback: bool) -> Vec<(usize, &'static str)> {
    let start = PIPED_PREFERRED_IDX.load(AtomicOrdering::Relaxed) % PIPED_HOSTS.len();
    let now = Instant::now();
    let mut cd = PIPED_COOLDOWN_UNTIL
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    cd.retain(|_, until| *until > now);

    let mut healthy = Vec::with_capacity(PIPED_HOSTS.len());
    let mut cooling = Vec::new();
    for offset in 0..PIPED_HOSTS.len() {
        let idx = (start + offset) % PIPED_HOSTS.len();
        let host = PIPED_HOSTS[idx];
        if let Some(&until) = cd.get(host) {
            cooling.push((until, idx, host));
        } else {
            healthy.push((idx, host));
        }
    }
    if healthy.is_empty() && allow_cooling_fallback {
        cooling.sort_by_key(|(until, _, _)| *until);
        healthy.extend(cooling.into_iter().take(1).map(|(_, idx, host)| (idx, host)));
    }
    healthy
}

fn piped_note_ok(idx: usize, host: &'static str) {
    PIPED_PREFERRED_IDX.store(idx, AtomicOrdering::Relaxed);
    if let Ok(mut cd) = PIPED_COOLDOWN_UNTIL.lock() {
        cd.remove(host);
    }
}

fn piped_note_fail(host: &'static str) {
    if let Ok(mut cd) = PIPED_COOLDOWN_UNTIL.lock() {
        cd.insert(host, Instant::now() + PIPED_COOLDOWN);
    }
}

fn extract_piped_video_id(url: &str) -> Option<&str> {
    let rest = url
        .strip_prefix("/watch?v=")
        .or_else(|| url.split("?v=").nth(1))
        .or_else(|| url.split("&v=").nth(1))?;
    let id = rest.split(['&', '#', '/']).next()?;
    is_valid_yt_video_id(id).then_some(id)
}

fn parse_piped_search(v: &Value) -> Vec<SearchCandidate> {
    let Some(items) = v.get("items").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        if out.len() >= 6 {
            break;
        }
        let Some(url) = item.get("url").and_then(Value::as_str) else {
            continue;
        };
        let Some(vid) = extract_piped_video_id(url) else {
            continue;
        };
        let external_id = format!("piped:{vid}");
        if !id_ok(&external_id) {
            continue;
        }
        let Some(title) = item.get("title").and_then(Value::as_str).map(str::trim) else {
            continue;
        };
        if title.is_empty() {
            continue;
        }
        let duration_sec = item.get("duration").and_then(parse_duration_val);
        if duration_sec.is_none() {
            // Skip live streams (`duration <= 0`) or malformed entries.
            continue;
        }
        let artist = item
            .get("uploaderName")
            .and_then(Value::as_str)
            .map(str::trim)
            .map(|s| s.strip_suffix(" - Topic").unwrap_or(s).trim())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let thumbnail_url = normalize_https_thumb(item.get("thumbnail").and_then(Value::as_str));

        out.push(SearchCandidate {
            external_id,
            provider_id: "external".to_string(),
            title: title.to_string(),
            artist,
            duration_sec,
            channel_or_uploader: Some("Piped".to_string()),
            is_live: false,
            thumbnail_url,
            bitrate_kbps: Some(160),
            codec: Some("opus".to_string()),
            description: None,
        });
    }
    out
}

fn parse_piped_stream(v: &Value) -> Option<ExternalStream> {
    let streams = v.get("audioStreams").and_then(Value::as_array)?;
    let best = streams
        .iter()
        .filter_map(|entry| {
            if entry
                .get("videoOnly")
                .and_then(Value::as_bool)
                .unwrap_or(false)
            {
                return None;
            }
            let url = entry.get("url").and_then(Value::as_str)?;
            if !is_safe_public_https_url(url) {
                return None;
            }
            let raw_mime = entry
                .get("mimeType")
                .and_then(Value::as_str)
                .unwrap_or("audio/webm");
            let base_mime = raw_mime
                .split(';')
                .next()
                .unwrap_or(raw_mime)
                .trim()
                .to_ascii_lowercase();
            if !base_mime.starts_with("audio/") {
                return None;
            }
            let codec = entry
                .get("codec")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_ascii_lowercase();
            let raw_mime_lower = raw_mime.to_ascii_lowercase();
            let is_preferred = base_mime == "audio/mp4"
                || (base_mime == "audio/webm"
                    && (codec.contains("opus") || raw_mime_lower.contains("opus")));
            let bitrate = entry.get("bitrate").and_then(parse_u64_val).unwrap_or(0);
            Some(((is_preferred, bitrate), url.to_string(), base_mime))
        })
        .max_by_key(|(rank, _, _)| *rank)?;

    Some(ExternalStream {
        url: best.1,
        content_type: best.2,
        user_agent: Some(UA.to_string()),
        referer: None,
        is_flac: false,
    })
}

async fn search_piped(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let hosts = piped_hosts_ordered(false);
    if hosts.is_empty() {
        return Err(net("Piped", "узлы временно на паузе"));
    }
    tokio::time::timeout(PIPED_OVERALL_TIMEOUT, async move {
        let mut last_err = None;
        for (idx, host) in hosts {
            let url = format!("{host}/search");
            let attempt = tokio::time::timeout(
                PIPED_HOST_TIMEOUT,
                CLIENT
                    .get(&url)
                    .query(&[("q", query), ("filter", "music_songs")])
                    .send(),
            )
            .await;
            match attempt {
                Ok(Ok(resp)) if resp.status().is_success() => {
                    match tokio::time::timeout(PIPED_HOST_TIMEOUT, resp.json::<Value>()).await {
                        Ok(Ok(json)) => {
                            piped_note_ok(idx, host);
                            return Ok(parse_piped_search(&json));
                        }
                        Ok(Err(e)) => {
                            piped_note_fail(host);
                            last_err = Some(net("Piped", e));
                        }
                        Err(_) => {
                            piped_note_fail(host);
                            last_err = Some(net("Piped", "timeout"));
                        }
                    }
                }
                Ok(Ok(resp)) => {
                    piped_note_fail(host);
                    last_err = Some(net("Piped", format!("HTTP {}", resp.status())));
                }
                Ok(Err(e)) => {
                    piped_note_fail(host);
                    last_err = Some(net("Piped", e));
                }
                Err(_) => {
                    piped_note_fail(host);
                    last_err = Some(net("Piped", "timeout"));
                }
            }
        }
        Err(last_err.unwrap_or_else(|| net("Piped", "нет доступных узлов")))
    })
    .await
    .unwrap_or_else(|_| Err(net("Piped", "timeout")))
}

// ---------------------------------------------------------------------------
// Relevance scoring, deduplication & ranking (FLAC first!)
// ---------------------------------------------------------------------------

fn relevance_score(query_lower: &str, tokens: &[String], c: &SearchCandidate) -> i32 {
    let title_lower = c.title.to_lowercase();
    let artist_lower = c.artist.as_deref().unwrap_or("").to_lowercase();
    let desc_lower = c.description.as_deref().unwrap_or("").to_lowercase();
    let combined = format!("{artist_lower} {title_lower} {desc_lower}");

    let mut score = 0i32;
    if !tokens.is_empty() {
        let matched = tokens
            .iter()
            .filter(|t| combined.contains(t.as_str()))
            .count();
        score += ((matched * 100) / tokens.len()) as i32;

        let title_hits = tokens
            .iter()
            .filter(|t| title_lower.contains(t.as_str()))
            .count();
        score += ((title_hits * 25) / tokens.len()) as i32;
    }

    if !query_lower.is_empty()
        && (title_lower.contains(query_lower)
            || format!("{artist_lower} {title_lower}").contains(query_lower))
    {
        score += 30;
    }

    if let Some(d) = c.duration_sec {
        if d < 15.0 {
            score -= 20;
        }
    }

    if let Some(kbps) = c.bitrate_kbps {
        // Gentle quality tie-breaker (e.g. +3 for 320k vs +1 for 160k).
        score += (kbps / 100).clamp(0, 10);
    }

    score
}

fn rank_candidates(query: &str, candidates: Vec<SearchCandidate>) -> Vec<SearchCandidate> {
    let mut seen = HashSet::with_capacity(candidates.len());
    let mut deduped: Vec<SearchCandidate> = candidates
        .into_iter()
        .filter(|c| id_ok(&c.external_id) && seen.insert(c.external_id.clone()))
        .collect();

    let q_lower = cache_key(query);
    let tokens = query_tokens(query);

    deduped.sort_by(|a, b| {
        let a_flac = is_flac_id(&a.external_id);
        let b_flac = is_flac_id(&b.external_id);
        let a_score = relevance_score(&q_lower, &tokens, a);
        let b_score = relevance_score(&q_lower, &tokens, b);
        let a_br = a.bitrate_kbps.unwrap_or(0);
        let b_br = b.bitrate_kbps.unwrap_or(0);
        b_flac
            .cmp(&a_flac)
            .then_with(|| b_score.cmp(&a_score))
            .then_with(|| b_br.cmp(&a_br))
    });

    deduped
}

// ---------------------------------------------------------------------------
// Public API: Parallel Multi-Source Search & Stream Resolution
// ---------------------------------------------------------------------------

/// Searches all 5 keyless external audio sources in parallel (`5.5s` timeout
/// per provider) and returns deduplicated results ranked with **FLAC first**.
pub async fn search_tracks(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let q = query.trim();
    if q.is_empty() {
        return Ok(Vec::new());
    }

    let key = cache_key(q);
    if let Some(cached) = cache_get(&key) {
        return Ok(cached);
    }

    let (r_archive, r_audius, r_hearthis, r_bilibili, r_piped) = tokio::join!(
        tokio::time::timeout(PROVIDER_TIMEOUT, search_archive(q)),
        tokio::time::timeout(PROVIDER_TIMEOUT, search_audius(q)),
        tokio::time::timeout(PROVIDER_TIMEOUT, search_hearthis(q)),
        tokio::time::timeout(PROVIDER_TIMEOUT, search_bilibili(q)),
        tokio::time::timeout(PROVIDER_TIMEOUT, search_piped(q)),
    );

    let mut combined = Vec::new();
    let mut succeeded = 0usize;
    let mut first_err: Option<ProviderError> = None;

    for (name, res) in [
        ("Archive.org", r_archive),
        ("Audius", r_audius),
        ("Hearthis", r_hearthis),
        ("Bilibili", r_bilibili),
        ("Piped", r_piped),
    ] {
        match res {
            Ok(Ok(items)) => {
                succeeded += 1;
                combined.extend(items);
            }
            Ok(Err(e)) => {
                if first_err.is_none() {
                    first_err = Some(e);
                }
            }
            Err(_) => {
                if first_err.is_none() {
                    first_err = Some(net(name, "timeout"));
                }
            }
        }
    }

    if succeeded == 0 {
        return Err(first_err.unwrap_or_else(|| net("External", "все источники недоступны")));
    }

    let ranked = rank_candidates(q, combined);
    cache_put(key, ranked.clone());
    Ok(ranked)
}

/// Resolves a validated `provider-external` ID into a direct playable stream.
///
/// Only resolves against allowlisted official hosts after [`id_ok`] validation.
pub async fn stream_source(id: &str) -> Result<ExternalStream, ProviderError> {
    if !id_ok(id) {
        return Err(ProviderError::NotFound(format!(
            "External: недопустимый идентификатор '{id}'"
        )));
    }

    if let Some(rest) = id.strip_prefix("archive-flac:") {
        let content_type = if rest.to_ascii_lowercase().ends_with(".wav") {
            "audio/wav"
        } else {
            "audio/flac"
        };
        return Ok(ExternalStream {
            url: format!("https://archive.org/download/{rest}"),
            content_type: content_type.to_string(),
            user_agent: Some(UA.to_string()),
            referer: None,
            is_flac: true,
        });
    }

    if let Some(rest) = id.strip_prefix("archive:") {
        return Ok(ExternalStream {
            url: format!("https://archive.org/download/{rest}"),
            content_type: "audio/mpeg".to_string(),
            user_agent: Some(UA.to_string()),
            referer: None,
            is_flac: false,
        });
    }

    if let Some(track_id) = id.strip_prefix("audius:") {
        return Ok(ExternalStream {
            url: format!("https://api.audius.co/v1/tracks/{track_id}/stream?app_name=PolyMusic"),
            content_type: "audio/mpeg".to_string(),
            user_agent: Some(UA.to_string()),
            referer: None,
            is_flac: false,
        });
    }

    if let Some(track_id) = id.strip_prefix("audius-flac:") {
        let meta_url = format!("https://api.audius.co/v1/tracks/{track_id}?app_name=PolyMusic");
        match CLIENT.get(&meta_url).send().await {
            Ok(resp) if resp.status().is_success() => {
                if let Ok(json) = resp.json::<Value>().await {
                    let parsed = parse_audius_flac_stream(track_id, &json);
                    if !parsed.is_flac || verify_public_https_url_dns(&parsed.url).await {
                        return Ok(parsed);
                    }
                }
            }
            _ => {}
        }
        // Graceful fallback to official 320 kbps stream if metadata/content node unavailable.
        return Ok(ExternalStream {
            url: format!("https://api.audius.co/v1/tracks/{track_id}/stream?app_name=PolyMusic"),
            content_type: "audio/mpeg".to_string(),
            user_agent: Some(UA.to_string()),
            referer: None,
            is_flac: false,
        });
    }

    if let Some(rest) = id
        .strip_prefix("hearthis-flac:")
        .or_else(|| id.strip_prefix("hearthis:"))
    {
        let want_flac = id.starts_with("hearthis-flac:");
        let meta_url = format!("https://api-v2.hearthis.at/{rest}/");
        let resp = CLIENT
            .get(&meta_url)
            .send()
            .await
            .map_err(|e| net("Hearthis", e))?;
        if !resp.status().is_success() {
            return Err(net("Hearthis", format!("HTTP {}", resp.status())));
        }
        let json: Value = resp.json().await.map_err(|e| net("Hearthis", e))?;
        let stream = parse_hearthis_stream(want_flac, &json)?;
        if !verify_public_https_url_dns(&stream.url).await {
            return Err(ProviderError::NotFound(
                "Hearthis: недопустимый сетевой адрес потока".to_string(),
            ));
        }
        return Ok(stream);
    }

    if let Some(vid) = id.strip_prefix("piped:") {
        return tokio::time::timeout(PIPED_OVERALL_TIMEOUT, async move {
            let mut last_err = None;
            for (idx, host) in piped_hosts_ordered(true) {
                let url = format!("{host}/streams/{vid}");
                let attempt = tokio::time::timeout(PIPED_HOST_TIMEOUT, CLIENT.get(&url).send()).await;
                match attempt {
                    Ok(Ok(resp)) if resp.status().is_success() => {
                        match tokio::time::timeout(PIPED_HOST_TIMEOUT, resp.json::<Value>()).await {
                            Ok(Ok(json)) => {
                                if let Some(stream) = parse_piped_stream(&json) {
                                    if verify_public_https_url_dns(&stream.url).await {
                                        piped_note_ok(idx, host);
                                        return Ok(stream);
                                    }
                                    piped_note_fail(host);
                                    last_err = Some(ProviderError::NotFound(format!(
                                        "Piped: небезопасный адрес потока для {vid}"
                                    )));
                                    continue;
                                }
                                last_err = Some(ProviderError::NotFound(format!(
                                    "Piped: аудиопоток для {vid} не найден"
                                )));
                            }
                            Ok(Err(e)) => {
                                piped_note_fail(host);
                                last_err = Some(net("Piped", e));
                            }
                            Err(_) => {
                                piped_note_fail(host);
                                last_err = Some(net("Piped", "timeout"));
                            }
                        }
                    }
                    Ok(Ok(resp)) => {
                        piped_note_fail(host);
                        last_err = Some(net("Piped", format!("HTTP {}", resp.status())));
                    }
                    Ok(Err(e)) => {
                        piped_note_fail(host);
                        last_err = Some(net("Piped", e));
                    }
                    Err(_) => {
                        piped_note_fail(host);
                        last_err = Some(net("Piped", "timeout"));
                    }
                }
            }
            Err(last_err.unwrap_or_else(|| net("Piped", "нет доступных узлов")))
        })
        .await
        .unwrap_or_else(|_| Err(net("Piped", "timeout")));
    }

    if let Some(bvid) = id.strip_prefix("bilibili:") {
        let cookie = bilibili_cookie().await;
        let mut view_req = CLIENT
            .get("https://api.bilibili.com/x/web-interface/view")
            .query(&[("bvid", bvid)])
            .header("Referer", "https://www.bilibili.com/")
            .header("Origin", "https://www.bilibili.com");
        if let Some(ref c) = cookie {
            view_req = view_req.header("Cookie", c);
        }
        let view_resp = view_req.send().await.map_err(|e| net("Bilibili", e))?;
        if !view_resp.status().is_success() {
            return Err(net("Bilibili", format!("HTTP {}", view_resp.status())));
        }
        let view_json: Value = view_resp.json().await.map_err(|e| net("Bilibili", e))?;
        let cid = parse_bilibili_cid(&view_json)
            .ok_or_else(|| ProviderError::NotFound(format!("Bilibili: cid для {bvid} не найден")))?;
        let cid_str = cid.to_string();

        let mut play_req = CLIENT
            .get("https://api.bilibili.com/x/player/playurl")
            .query(&[("bvid", bvid), ("cid", cid_str.as_str()), ("fnval", "16")])
            .header("Referer", "https://www.bilibili.com/")
            .header("Origin", "https://www.bilibili.com");
        if let Some(ref c) = cookie {
            play_req = play_req.header("Cookie", c);
        }
        let play_resp = play_req.send().await.map_err(|e| net("Bilibili", e))?;
        if !play_resp.status().is_success() {
            return Err(net("Bilibili", format!("HTTP {}", play_resp.status())));
        }
        let play_json: Value = play_resp.json().await.map_err(|e| net("Bilibili", e))?;
        let stream = parse_bilibili_dash_audio(&play_json).ok_or_else(|| {
            ProviderError::NotFound(format!("Bilibili: DASH-аудио для {bvid} не найдено"))
        })?;
        if !verify_public_https_url_dns(&stream.url).await {
            return Err(ProviderError::NotFound(format!(
                "Bilibili: небезопасный адрес потока для {bvid}"
            )));
        }
        return Ok(stream);
    }

    Err(ProviderError::NotFound(format!(
        "External: неподдерживаемый идентификатор '{id}'"
    )))
}

// ---------------------------------------------------------------------------
// Unit & Live Smoke Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn id_ok_accepts_valid_structured_ids() {
        assert!(id_ok("archive-flac:gd1977-05-08.sbd/gd77-05-08d1t01.flac"));
        assert!(id_ok("archive-flac:my_item_1/Disc%201/01%20-%20Loser.flac"));
        assert!(id_ok("archive:my_item_1/01%20Track.mp3"));
        assert!(id_ok("audius-flac:D7KyD"));
        assert!(id_ok("audius:eJ4kR_9-x"));
        assert!(id_ok("hearthis-flac:dj-artist/deep-mix-2025"));
        assert!(id_ok("hearthis:user.one/track_2"));
        assert!(id_ok("piped:dQw4w9WgXcQ"));
        assert!(id_ok("bilibili:BV1xx411c7mD"));
    }

    #[test]
    fn id_ok_rejects_ssrf_and_traversal() {
        let bad = [
            "",
            "http://127.0.0.1:8080/secret.flac",
            "https://archive.org/download/a/b.flac",
            "file:///etc/passwd",
            "unknown:12345",
            "archive-flac:../etc/passwd",
            "archive-flac:ident/../../etc/passwd",
            "archive-flac:ident/%2e%2e/etc/passwd",
            "archive-flac:ident/%2E%2E%2Fsecret",
            "archive-flac:ident/file.flac?x=1",
            "archive-flac:ident/file.flac%3Fx=1",
            "archive-flac:ident/file.flac#frag",
            "archive-flac:ident/file.flac%23frag",
            "archive-flac:ident/file with space.flac",
            "archive-flac:ident/file\nheader.flac",
            "archive-flac:ident/file%0d%0a.flac",
            "archive-flac:ident/file%ZZ.flac",
            "archive-flac:ident/",
            "archive-flac:/file.flac",
            "archive-flac:ident@evil.com/file.flac",
            "audius:../admin",
            "audius:D7KyD?app_name=evil",
            "audius:D7KyD#x",
            "audius-flac:",
            "hearthis:user/track/extra",
            "hearthis:../track",
            "hearthis:user/..",
            "hearthis-flac:user/track?dl=1",
            "piped:short",
            "piped:dQw4w9WgXcQ1",
            "piped:dQw4w9WgX?Q",
            "bilibili:AV1234567890",
            "bilibili:BV123",
            "bilibili:BV1xx411c7mD?p=2",
        ];
        for id in bad {
            assert!(!id_ok(id), "expected id_ok({id:?}) == false");
        }
    }

    #[test]
    fn is_flac_id_and_sub_source_label_work() {
        assert!(is_flac_id("archive-flac:gd77/01.flac"));
        assert!(is_flac_id("audius-flac:D7KyD"));
        assert!(is_flac_id("hearthis-flac:user/track"));

        assert!(!is_flac_id("archive:gd77/01.mp3"));
        assert!(!is_flac_id("audius:D7KyD"));
        assert!(!is_flac_id("hearthis:user/track"));
        assert!(!is_flac_id("piped:dQw4w9WgXcQ"));
        assert!(!is_flac_id("bilibili:BV1xx411c7mD"));
        assert!(!is_flac_id("archive-flac:../evil.flac"));

        assert_eq!(sub_source_label("archive-flac:gd77/01.flac"), "Archive.org");
        assert_eq!(sub_source_label("archive:gd77/01.mp3"), "Archive.org");
        assert_eq!(sub_source_label("audius-flac:D7KyD"), "Audius");
        assert_eq!(sub_source_label("audius:D7KyD"), "Audius");
        assert_eq!(sub_source_label("hearthis-flac:u/t"), "Hearthis");
        assert_eq!(sub_source_label("hearthis:u/t"), "Hearthis");
        assert_eq!(sub_source_label("piped:dQw4w9WgXcQ"), "Piped");
        assert_eq!(sub_source_label("bilibili:BV1xx411c7mD"), "Bilibili");
        assert_eq!(sub_source_label("other:123"), "Внешний");
    }

    #[test]
    fn public_https_url_guard_blocks_internal_hosts() {
        assert!(is_safe_public_https_url("https://creatornode2.audius.co/content/Qm123"));
        assert!(is_safe_public_https_url("https://upos-sz-mirrorcos.bilivideo.com:443/v.m4s"));
        assert!(!is_safe_public_https_url("http://creatornode2.audius.co/content/Qm123"));
        assert!(!is_safe_public_https_url("https://creatornode2.audius.co:8080/content/Qm123"));
        assert!(!is_safe_public_https_url("https://creatornode2.audius.co:8091/admin"));
        assert!(!is_safe_public_https_url("https://127.0.0.1/secret"));
        assert!(!is_safe_public_https_url("https://127.1/secret"));
        assert!(!is_safe_public_https_url("https://0177.0.0.1/secret"));
        assert!(!is_safe_public_https_url("https://0x7f.0.0.1/secret"));
        assert!(!is_safe_public_https_url("https://2130706433/secret"));
        assert!(!is_safe_public_https_url("https://169.254.169.254/latest/meta-data"));
        assert!(!is_safe_public_https_url("https://100.64.0.1/admin"));
        assert!(!is_safe_public_https_url("https://[::1]/secret"));
        assert!(!is_safe_public_https_url("https://[::ffff:127.0.0.1]/secret"));
        assert!(!is_safe_public_https_url("https://localhost/secret"));
        assert!(!is_safe_public_https_url("https://metadata.google.internal/x"));
        assert!(!is_safe_public_https_url("https://good.com@127.0.0.1/x"));

        // Verify IP classifier blocks RFC1918, loopback, link-local, Tailscale/CGNAT, Fake-IP,
        // 6to4 relay, ULA, IPv4-mapped IPv6, and reserved IPv6 blocks.
        for blocked in [
            "127.0.0.1",
            "10.0.0.1",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.169.254",
            "100.64.0.1",
            "100.127.255.254",
            "192.88.99.1",
            "198.18.0.1",
            "198.19.255.254",
            "0.0.0.0",
            "::1",
            "::",
            "fc00::1",
            "fd12::1",
            "fe00::1",
            "fe80::1",
            "fec0::1",
            "100::1",
            "64:ff9b:1::1",
            "64:ff9b::127.0.0.1",
            "2001::1",
            "2001:2::1",
            "2001:10::1",
            "2001:20::1",
            "2001:db8::1",
            "2002:7f00:1::",
            "3fff::1",
            "::ffff:127.0.0.1",
            "::ffff:100.64.0.1",
            "::ffff:169.254.169.254",
            "::ffff:0:1.1.1.1",
        ] {
            let ip: IpAddr = blocked.parse().unwrap();
            assert!(is_blocked_ip(ip), "expected is_blocked_ip({blocked}) == true");
        }
        for allowed in [
            "1.1.1.1",
            "8.8.8.8",
            "100.63.255.254",
            "100.128.0.1",
            "2606:4700:4700::1111",
            "64:ff9b::1.1.1.1",
            "::ffff:1.1.1.1",
        ] {
            let ip: IpAddr = allowed.parse().unwrap();
            assert!(!is_blocked_ip(ip), "expected is_blocked_ip({allowed}) == false");
        }

        // Verify Fake-IP TUN & loopback proxy behavior per Cargo feature mode.
        let fake_ip: IpAddr = "198.18.0.1".parse().unwrap();
        let loopback: IpAddr = "127.0.0.1".parse().unwrap();
        let ipv6_doc: IpAddr = "2001:db8::1".parse().unwrap();
        #[cfg(feature = "ssrf-dns-guard")]
        {
            assert!(dns_guard_blocks_ip(fake_ip));
            assert!(dns_guard_blocks_ip(loopback));
            assert!(dns_guard_blocks_ip(ipv6_doc));
        }
        #[cfg(not(feature = "ssrf-dns-guard"))]
        {
            assert!(!dns_guard_blocks_ip(fake_ip));
            assert!(!dns_guard_blocks_ip(loopback));
            assert!(!dns_guard_blocks_ip(ipv6_doc));
        }

        // Archive extension enforcement in id_ok.
        assert!(id_ok("archive-flac:gd77/track.flac"));
        assert!(id_ok("archive-flac:gd77/track.WAV"));
        assert!(id_ok("archive:gd77/track.mp3"));
        assert!(!id_ok("archive-flac:gd77/readme.txt"));
        assert!(!id_ok("archive-flac:gd77/track.mp3"));
        assert!(!id_ok("archive:gd77/page.html"));
        assert!(!id_ok("archive:gd77/track.flac"));
    }

    #[tokio::test]
    async fn verify_public_https_url_mode_behavior() {
        // Bad schemes/hosts/ports are ALWAYS blocked in both client and server modes.
        assert!(!verify_public_https_url_dns("http://creatornode2.audius.co/content/Qm123").await);
        assert!(!verify_public_https_url_dns("https://127.0.0.1/secret").await);
        assert!(!verify_public_https_url_dns("https://localhost/secret").await);
        assert!(!verify_public_https_url_dns("https://creatornode2.audius.co:8080/x").await);
        // In client mode (ssrf-dns-guard OFF), public HTTPS hostnames pass without direct DNS
        // lookup so Fake-IP TUN VPNs (198.18.0.0/15) and local HTTP proxies work seamlessly.
        #[cfg(not(feature = "ssrf-dns-guard"))]
        assert!(verify_public_https_url_dns("https://fakeip-vpn-only.invalid/content/Qm123").await);
        // In server mode (ssrf-dns-guard ON), unresolvable / private DNS is rejected.
        #[cfg(feature = "ssrf-dns-guard")]
        assert!(!verify_public_https_url_dns("https://fakeip-vpn-only.invalid/content/Qm123").await);
    }

    #[test]
    fn archive_parser_picks_best_flac_and_skips_oversized() {
        let search_json = json!({
            "response": {
                "docs": [
                    {
                        "identifier": "gd1977-05-08.sbd",
                        "title": "Grateful Dead Live at Barton Hall",
                        "creator": ["Grateful Dead"]
                    }
                ]
            }
        });
        let docs = parse_archive_search_docs(&search_json);
        assert_eq!(docs.len(), 1);
        assert_eq!(docs[0].creator.as_deref(), Some("Grateful Dead"));

        let files_json = json!({
            "result": [
                {
                    "name": "huge_concert.flac",
                    "format": "24bit Flac",
                    "size": "250000000",
                    "length": "3600.0",
                    "title": "Loser Full Tape"
                },
                {
                    "name": "gd77-05-08d1t01.flac",
                    "format": "Flac",
                    "size": "38000000",
                    "length": "412.5",
                    "title": "New Minglewood Blues"
                },
                {
                    "name": "gd77-05-08 d1t03.flac",
                    "format": "Flac",
                    "size": "42000000",
                    "length": "07:15",
                    "title": "Loser",
                    "artist": "Grateful Dead"
                },
                {
                    "name": "gd77-05-08d1t03.mp3",
                    "format": "VBR MP3",
                    "size": "8000000",
                    "length": "435.0",
                    "title": "Loser"
                }
            ]
        });

        let picked = pick_archive_files(&docs[0], &files_json, "Grateful Dead Loser");
        assert_eq!(picked.len(), 2);
        // "Loser" FLAC should rank first; oversized 250MB file is skipped.
        assert_eq!(
            picked[0].external_id,
            "archive-flac:gd1977-05-08.sbd/gd77-05-08%20d1t03.flac"
        );
        assert_eq!(picked[0].provider_id, "external");
        assert_eq!(picked[0].title, "Loser");
        assert_eq!(picked[0].codec.as_deref(), Some("flac"));
        assert_eq!(picked[0].bitrate_kbps, Some(900));
        assert_eq!(picked[0].duration_sec, Some(435.0));
        assert_eq!(
            picked[0].channel_or_uploader.as_deref(),
            Some("Archive.org · FLAC")
        );
        assert!(id_ok(&picked[0].external_id));
    }

    #[test]
    fn audius_parser_detects_flac_vs_mp3_and_resolves_content_node() {
        let payload = json!({
            "data": [
                {
                    "id": "D7KyD",
                    "title": "Lossless Track",
                    "duration": 215,
                    "user": { "name": "Synth Artist" },
                    "artwork": { "480x480": "https://creatornode.audius.co/img.jpg" },
                    "is_downloadable": true,
                    "is_original_available": true,
                    "is_download_gated": false,
                    "is_stream_gated": false,
                    "orig_filename": "master_24bit.FLAC",
                    "orig_file_cid": "QmYwAPJzv5CZsnAzt8auVZRn2n8rY9x1234567890"
                },
                {
                    "id": "eJ4kR",
                    "title": "Standard 320k Track",
                    "duration": 180,
                    "user": { "name": "Beatmaker" },
                    "artwork": { "150x150": "https://creatornode.audius.co/small.jpg" },
                    "is_downloadable": true,
                    "is_original_available": true,
                    "is_download_gated": true,
                    "orig_filename": "gated.flac",
                    "orig_file_cid": "QmYwAPJzv5CZsnAzt8auVZRn2n8rY9x1234567890"
                },
                {
                    "id": "gated9",
                    "title": "Locked Track",
                    "duration": 200,
                    "is_stream_gated": true
                }
            ]
        });

        let cands = parse_audius_search(&payload);
        assert_eq!(cands.len(), 2);
        assert_eq!(cands[0].external_id, "audius-flac:D7KyD");
        assert_eq!(cands[0].codec.as_deref(), Some("flac"));
        assert_eq!(cands[0].bitrate_kbps, Some(900));
        assert_eq!(cands[1].external_id, "audius:eJ4kR");
        assert_eq!(cands[1].codec.as_deref(), Some("mp3"));
        assert_eq!(cands[1].bitrate_kbps, Some(320));

        // Direct signed download URL resolution (Audius storage v2)
        let v2_meta = json!({
            "data": {
                "is_downloadable": true,
                "is_original_available": true,
                "is_download_gated": false,
                "orig_filename": "master.wav",
                "orig_file_cid": "baeaaaiqseahrcvetu475hb5xsc6dvlnglvmrh5aog3grgjavyphrimvixspde",
                "download": {
                    "url": "https://audius-creator-8.theblueprint.xyz/tracks/cidstream/baeaaaiqseahrcvetu475hb5xsc6dvlnglvmrh5aog3grgjavyphrimvixspde?signature=abc",
                    "mirrors": ["https://v.monophonic.digital"]
                }
            }
        });
        let v2_stream = parse_audius_flac_stream("D7KyD", &v2_meta);
        assert!(v2_stream.is_flac);
        assert_eq!(v2_stream.content_type, "audio/wav");
        assert!(v2_stream.url.starts_with("https://audius-creator-8.theblueprint.xyz/tracks/cidstream/"));

        // Direct content node resolution for FLAC (legacy creator_node_endpoint)
        let track_meta = json!({
            "data": {
                "is_downloadable": true,
                "is_original_available": true,
                "is_download_gated": false,
                "orig_filename": "master.flac",
                "orig_file_cid": "QmYwAPJzv5CZsnAzt8auVZRn2n8rY9x1234567890",
                "user": {
                    "creator_node_endpoint": "https://cn1.audius.co,https://cn2.audius.co"
                }
            }
        });
        let stream = parse_audius_flac_stream("D7KyD", &track_meta);
        assert!(stream.is_flac);
        assert_eq!(stream.content_type, "audio/flac");
        assert_eq!(
            stream.url,
            "https://cn1.audius.co/content/QmYwAPJzv5CZsnAzt8auVZRn2n8rY9x1234567890"
        );

        // Graceful fallback when content node / download URL is local or untrusted
        let evil_meta = json!({
            "data": {
                "is_downloadable": true,
                "is_original_available": true,
                "is_download_gated": false,
                "orig_filename": "master.flac",
                "orig_file_cid": "QmYwAPJzv5CZsnAzt8auVZRn2n8rY9x1234567890",
                "download": { "url": "https://127.0.0.1/QmYwAPJzv5CZsnAzt8auVZRn2n8rY9x1234567890" },
                "user": { "creator_node_endpoint": "https://127.0.0.1" }
            }
        });
        let fallback = parse_audius_flac_stream("D7KyD", &evil_meta);
        assert!(!fallback.is_flac);
        assert_eq!(
            fallback.url,
            "https://api.audius.co/v1/tracks/D7KyD/stream?app_name=PolyMusic"
        );
    }

    #[test]
    fn hearthis_parser_detects_flac_and_enforces_host_allowlist() {
        let payload = json!([
            {
                "permalink": "ambient-wav",
                "title": "Ambient Session",
                "duration": "310",
                "artwork_url": "https://images.hearthis.at/cover.jpg",
                "user": { "permalink": "dj-zen", "username": "DJ Zen" },
                "downloadable": "1",
                "download_filename": "Ambient_Session.flac",
                "download_url": "https://hearthis.at/dj-zen/ambient-wav/download/",
                "stream_url": "https://hearthis.at/dj-zen/ambient-wav/listen/"
            },
            {
                "permalink": "club-edit",
                "title": "Club Edit",
                "duration": 240,
                "thumb_hires": "https://img.hearthis.at/hires.jpg",
                "user": { "permalink": "dj-zen", "username": "DJ Zen" },
                "downloadable": "0",
                "stream_url": "https://hearthis.app/dj-zen/club-edit/listen/?s=abc"
            },
            {
                "permalink": "wav-app-cdn",
                "title": "Rave Lossless",
                "duration": "400",
                "user": { "permalink": "dj-rave", "username": "DJ Rave" },
                "downloadable": "1",
                "download_filename": "Rave.wav",
                "download_url": "https://hearthis.app/dj-rave/wav-app-cdn/download/?secret=xyz",
                "stream_url": "https://hearthis.app/dj-rave/wav-app-cdn/listen/?s=xyz"
            },
            {
                "permalink": "evil-track",
                "title": "SSRF Attempt",
                "duration": 100,
                "user": { "permalink": "bad", "username": "Bad" },
                "downloadable": "1",
                "download_filename": "x.flac",
                "download_url": "https://evilhearthis.app/x.flac",
                "stream_url": "https://127.0.0.1/listen"
            }
        ]);

        let cands = parse_hearthis_search(&payload);
        assert_eq!(cands.len(), 3);
        assert_eq!(cands[0].external_id, "hearthis-flac:dj-zen/ambient-wav");
        assert_eq!(cands[0].codec.as_deref(), Some("flac"));
        assert_eq!(cands[0].bitrate_kbps, Some(900));
        assert_eq!(cands[1].external_id, "hearthis:dj-zen/club-edit");
        assert_eq!(cands[1].codec.as_deref(), Some("mp3"));
        assert_eq!(cands[1].bitrate_kbps, Some(320));
        assert_eq!(cands[2].external_id, "hearthis-flac:dj-rave/wav-app-cdn");
        assert_eq!(cands[2].codec.as_deref(), Some("flac"));

        let flac_stream = parse_hearthis_stream(true, &payload[0]).unwrap();
        assert!(flac_stream.is_flac);
        assert_eq!(flac_stream.content_type, "audio/flac");
        let wav_stream = parse_hearthis_stream(true, &payload[2]).unwrap();
        assert!(wav_stream.is_flac);
        assert_eq!(wav_stream.content_type, "audio/wav");
        assert!(parse_hearthis_stream(true, &payload[3]).is_err());
    }

    #[test]
    fn bilibili_parser_strips_em_tags_parses_duration_and_picks_best_dash_audio() {
        let search_json = json!({
            "code": 0,
            "data": {
                "result": [
                    {
                        "bvid": "BV1xx411c7mD",
                        "title": "Tame Impala - <em class=\"keyword\">Loser</em> (HQ &amp; Uncensored)",
                        "author": "MusicArchiveCN",
                        "duration": "4:08",
                        "pic": "//i0.hdslb.com/bfs/archive/cover.jpg"
                    }
                ]
            }
        });
        let cands = parse_bilibili_search(&search_json);
        assert_eq!(cands.len(), 1);
        assert_eq!(cands[0].external_id, "bilibili:BV1xx411c7mD");
        assert_eq!(cands[0].title, "Tame Impala - Loser (HQ & Uncensored)");
        assert_eq!(cands[0].artist.as_deref(), Some("MusicArchiveCN"));
        assert_eq!(cands[0].duration_sec, Some(248.0));
        assert_eq!(
            cands[0].thumbnail_url.as_deref(),
            Some("https://i0.hdslb.com/bfs/archive/cover.jpg")
        );
        assert_eq!(cands[0].codec.as_deref(), Some("aac"));
        assert_eq!(cands[0].bitrate_kbps, Some(192));

        let play_json = json!({
            "code": 0,
            "data": {
                "dash": {
                    "audio": [
                        {
                            "id": 30216,
                            "bandwidth": 65000,
                            "mimeType": "audio/mp4",
                            "baseUrl": "https://upos-sz-mirrorcos.bilivideo.com/low.m4s"
                        },
                        {
                            "id": 30280,
                            "bandwidth": 192000,
                            "mimeType": "audio/mp4",
                            "baseUrl": "https://upos-sz-mirrorcos.bilivideo.com/high.m4s"
                        },
                        {
                            "id": 30299,
                            "bandwidth": 999999,
                            "mimeType": "audio/mp4",
                            "baseUrl": "http://127.0.0.1/evil.m4s"
                        }
                    ]
                }
            }
        });
        let stream = parse_bilibili_dash_audio(&play_json).unwrap();
        assert_eq!(stream.url, "https://upos-sz-mirrorcos.bilivideo.com/high.m4s");
        assert_eq!(stream.content_type, "audio/mp4");
        assert_eq!(stream.referer.as_deref(), Some("https://www.bilibili.com/"));
        assert!(!stream.is_flac);

        assert_eq!(parse_bilibili_cid(&json!({"data": {"cid": 123456}})), Some(123456));
        assert_eq!(
            parse_bilibili_cid(&json!({"data": {"pages": [{"cid": 654321}]}})),
            Some(654321)
        );
    }

    #[test]
    fn archive_parser_falls_back_to_mp3_when_no_flac() {
        let doc = ArchiveDoc {
            identifier: "old-radio-1970".to_string(),
            title: "Old Radio Show".to_string(),
            creator: Some("DJ Classic".to_string()),
        };
        let files = json!({
            "result": [
                {
                    "name": "01_intro.mp3",
                    "format": "VBR MP3",
                    "size": "4500000",
                    "length": "185.0",
                    "title": "Intro Jam"
                }
            ]
        });
        let picked = pick_archive_files(&doc, &files, "Intro Jam");
        assert_eq!(picked.len(), 1);
        assert_eq!(picked[0].external_id, "archive:old-radio-1970/01_intro.mp3");
        assert_eq!(picked[0].codec.as_deref(), Some("mp3"));
        assert_eq!(picked[0].bitrate_kbps, Some(256));
        assert!(!is_flac_id(&picked[0].external_id));
    }

    #[test]
    fn piped_parser_extracts_songs_and_picks_highest_bitrate_audio() {
        let search_json = json!({
            "items": [
                {
                    "url": "/watch?v=dQw4w9WgXcQ&list=RD1",
                    "title": "Never Gonna Give You Up",
                    "uploaderName": "Rick Astley - Topic",
                    "duration": 213,
                    "thumbnail": "https://pipedproxy.kavin.rocks/vi/dQw4w9WgXcQ/hqdefault.jpg"
                },
                {
                    "url": "/watch?v=live1234567",
                    "title": "24/7 Lofi Radio",
                    "uploaderName": "Live",
                    "duration": -1
                }
            ]
        });
        let cands = parse_piped_search(&search_json);
        assert_eq!(cands.len(), 1);
        assert_eq!(cands[0].external_id, "piped:dQw4w9WgXcQ");
        assert_eq!(cands[0].artist.as_deref(), Some("Rick Astley"));
        assert_eq!(cands[0].duration_sec, Some(213.0));
        assert_eq!(cands[0].codec.as_deref(), Some("opus"));
        assert_eq!(cands[0].bitrate_kbps, Some(160));

        let streams_json = json!({
            "audioStreams": [
                {
                    "url": "https://rr1.googlevideo.com/audio_low",
                    "mimeType": "audio/webm; codecs=\"opus\"",
                    "codec": "opus",
                    "bitrate": 64000,
                    "videoOnly": false
                },
                {
                    "url": "https://rr1.googlevideo.com/audio_opus_hq",
                    "mimeType": "audio/webm; codecs=\"opus\"",
                    "codec": "opus",
                    "bitrate": 162000,
                    "videoOnly": false
                },
                {
                    "url": "https://rr1.googlevideo.com/audio_m4a",
                    "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                    "codec": "mp4a.40.2",
                    "bitrate": 131000,
                    "videoOnly": false
                },
                {
                    "url": "https://127.0.0.1/bad",
                    "mimeType": "audio/webm; codecs=\"opus\"",
                    "codec": "opus",
                    "bitrate": 999999,
                    "videoOnly": false
                }
            ]
        });
        let stream = parse_piped_stream(&streams_json).unwrap();
        assert_eq!(stream.url, "https://rr1.googlevideo.com/audio_opus_hq");
        assert_eq!(stream.content_type, "audio/webm");
        assert!(!stream.is_flac);
    }

    #[test]
    fn ranking_puts_flac_before_lossy_and_deduplicates() {
        let mk = |id: &str, title: &str, artist: &str, codec: &str, br: i32| SearchCandidate {
            external_id: id.to_string(),
            provider_id: "external".to_string(),
            title: title.to_string(),
            artist: Some(artist.to_string()),
            duration_sec: Some(240.0),
            channel_or_uploader: Some(sub_source_label(id).to_string()),
            is_live: false,
            thumbnail_url: None,
            bitrate_kbps: Some(br),
            codec: Some(codec.to_string()),
            description: None,
        };

        let input = vec![
            mk("piped:dQw4w9WgXcQ", "Loser", "Tame Impala", "opus", 160),
            mk("audius:abc123", "Loser", "Tame Impala", "mp3", 320),
            mk("audius:abc123", "Loser", "Tame Impala", "mp3", 320), // dup
            mk("archive-flac:tame-live/unrelated.flac", "Other Song", "Tame Impala", "flac", 900),
            mk("archive-flac:tame-live/loser.flac", "Loser", "Tame Impala", "flac", 900),
            mk("bilibili:BV1xx411c7mD", "Loser", "Tame Impala", "aac", 192),
        ];

        let ranked = rank_candidates("Tame Impala Loser", input);
        assert_eq!(ranked.len(), 5);
        // Both FLAC items come first, with the more relevant "Loser" FLAC #1.
        assert_eq!(ranked[0].external_id, "archive-flac:tame-live/loser.flac");
        assert_eq!(ranked[1].external_id, "archive-flac:tame-live/unrelated.flac");
        // Among lossy matches with identical text match, higher bitrate (320k) wins.
        assert_eq!(ranked[2].external_id, "audius:abc123");
        assert_eq!(ranked[3].external_id, "bilibili:BV1xx411c7mD");
        assert_eq!(ranked[4].external_id, "piped:dQw4w9WgXcQ");
    }

    /// Live smoke test across all 5 keyless sources:
    /// `$env:CARGO_PROFILE_TEST_DEBUG='0'; cargo test --manifest-path P:\crates\provider-external\Cargo.toml -- --ignored --nocapture`
    #[tokio::test]
    #[ignore]
    async fn live_smoke_search_and_streams() {
        for q in ["Tame Impala Loser", "Grateful Dead"] {
            let started = Instant::now();
            let results = search_tracks(q).await.expect("search_tracks failed");
            let elapsed = started.elapsed();

            let mut by_source: HashMap<&'static str, usize> = HashMap::new();
            let mut flac_count = 0usize;
            for c in &results {
                assert_eq!(c.provider_id, "external");
                assert!(id_ok(&c.external_id), "invalid id emitted: {}", c.external_id);
                *by_source.entry(sub_source_label(&c.external_id)).or_insert(0) += 1;
                if is_flac_id(&c.external_id) {
                    flac_count += 1;
                }
            }

            println!(
                "=== QUERY {:?} ({:.2}s): total={}, flac={}, breakdown={:?} ===",
                q,
                elapsed.as_secs_f64(),
                results.len(),
                flac_count,
                by_source
            );
            for (i, c) in results.iter().take(6).enumerate() {
                println!(
                    "  [{}] {} | {} — {} | codec={:?} br={:?} dur={:?}",
                    i + 1,
                    c.external_id,
                    c.artist.as_deref().unwrap_or("?"),
                    c.title,
                    c.codec,
                    c.bitrate_kbps,
                    c.duration_sec
                );
            }

            // Try resolving the top FLAC stream (if any), an Audius FLAC (if any), and one lossy stream
            if let Some(first) = results.first() {
                let s = stream_source(&first.external_id).await;
                println!("  top stream_source({}) => {:?}", first.external_id, s);
            }
            if let Some(audius_flac) = results.iter().find(|c| c.external_id.starts_with("audius-flac:")) {
                let s = stream_source(&audius_flac.external_id).await;
                println!("  audius-flac stream_source({}) => {:?}", audius_flac.external_id, s);
            }
            if let Some(lossy) = results.iter().find(|c| !is_flac_id(&c.external_id)) {
                let s = stream_source(&lossy.external_id).await;
                println!("  lossy stream_source({}) => {:?}", lossy.external_id, s);
            }
        }
    }
}
