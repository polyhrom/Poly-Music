//! Where the `yt-music-api` service lives.
//!
//! On the desktop it runs on the same machine, so `http://127.0.0.1:8000` is right.
//! An Android build can't: the service is a Windows-side process, and `127.0.0.1`
//! inside the app sandbox is the phone itself. So the base URL is runtime state —
//! set once at startup from the persisted setting, read by every provider.
//!
//! Resolution order: explicit `set_api_base` (the UI setting) → `POLYHROME_API_URL`
//! → `DEFAULT_API_BASE`.

use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::RwLock;
use std::time::{Duration, Instant};

pub const DEFAULT_API_BASE: &str = "http://127.0.0.1:8000";

static API_BASE: RwLock<Option<String>> = RwLock::new(None);

/// Validates an API base URL (`http://` or `https://`, no userinfo/path/query/fragment/CRLF,
/// host must be loopback, `localhost`, or an RFC 1918 private IPv4 address).
fn validate_api_base(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty()
        || trimmed.len() > 256
        || trimmed
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let (scheme, rest) = if let Some(r) = trimmed.strip_prefix("http://") {
        ("http", r)
    } else if let Some(r) = trimmed.strip_prefix("https://") {
        ("https", r)
    } else {
        return None;
    };
    if rest.is_empty()
        || rest.contains('/')
        || rest.contains('?')
        || rest.contains('#')
        || rest.contains('@')
        || rest.contains('\\')
    {
        return None;
    }
    let (host, port) = split_host_port(rest)?;
    if !is_allowed_api_host(host) {
        return None;
    }
    if let Some(p) = port {
        if p == 0 {
            return None;
        }
        Some(format!("{scheme}://{host}:{p}"))
    } else {
        Some(format!("{scheme}://{host}"))
    }
}

fn split_host_port(authority: &str) -> Option<(&str, Option<u16>)> {
    if authority.starts_with('[') {
        let end = authority.find(']')?;
        let host = &authority[..=end];
        let rem = &authority[end + 1..];
        if rem.is_empty() {
            Some((host, None))
        } else {
            let p_str = rem.strip_prefix(':')?;
            let port = p_str.parse::<u16>().ok()?;
            Some((host, Some(port)))
        }
    } else if let Some((h, p_str)) = authority.rsplit_once(':') {
        if h.is_empty() || h.contains(':') {
            return None;
        }
        let port = p_str.parse::<u16>().ok()?;
        Some((h, Some(port)))
    } else if !authority.is_empty() {
        Some((authority, None))
    } else {
        None
    }
}

fn is_allowed_api_host(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    let unbracketed = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host);
    match unbracketed.parse::<IpAddr>() {
        Ok(IpAddr::V4(v4)) => v4.is_loopback() || is_private_v4(&v4),
        Ok(IpAddr::V6(v6)) => v6.is_loopback(),
        Err(_) => false,
    }
}

/// Normalizes and stores the service root (no trailing slash, no `/api/v1` suffix).
/// An empty/blank value clears the override so the env var / default applies again.
/// Invalid or non-local/non-RFC1918 URLs are rejected.
pub fn set_api_base(url: &str) {
    let trimmed = url.trim().trim_end_matches('/');
    let value = if trimmed.is_empty() {
        None
    } else {
        match validate_api_base(trimmed) {
            Some(valid) => Some(valid),
            None => return,
        }
    };
    if let Ok(mut guard) = API_BASE.write() {
        *guard = value;
    }
}

/// Service root, e.g. `http://192.168.0.12:8000`. Never has a trailing slash.
pub fn api_base() -> String {
    if let Ok(guard) = API_BASE.read() {
        if let Some(url) = guard.as_deref() {
            return url.to_string();
        }
    }
    std::env::var("POLYHROME_API_URL")
        .ok()
        .and_then(|v| validate_api_base(&v))
        .unwrap_or_else(|| DEFAULT_API_BASE.to_string())
}

/// Port the service listens on; discovery only ever looks here.
pub const API_PORT: u16 = 8000;

/// Same check as [`probe`], but for a full base URL like `http://192.168.1.5:8000`.
pub fn probe_base(base: &str, timeout: Duration) -> bool {
    let trimmed = base.trim().trim_end_matches('/');
    let Some(rest) = trimmed.strip_prefix("http://") else {
        return false;
    };
    if rest.is_empty()
        || rest.contains('/')
        || rest.contains('?')
        || rest.contains('#')
        || rest.contains('@')
        || rest.contains('\\')
        || rest.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return false;
    }
    let Some((host, opt_port)) = split_host_port(rest) else {
        return false;
    };
    if !is_allowed_api_host(host) {
        return false;
    }
    let port = opt_port.unwrap_or(API_PORT);
    if port == 0 {
        return false;
    }
    let unbracketed = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host);
    probe(unbracketed, port, timeout)
}

/// Answers whether `host:port` currently has a live `yt-music-api` behind it.
///
/// Only loopback and RFC 1918 private addresses are probed, under a single
/// cumulative deadline across address resolution and response reads, and the
/// response body must contain an identifiable JSON health object.
pub fn probe(host: &str, port: u16, timeout: Duration) -> bool {
    if host.is_empty()
        || port == 0
        || host.chars().any(|c| c.is_control() || c.is_whitespace())
        || !is_allowed_api_host(host)
    {
        return false;
    }
    let deadline = Instant::now() + timeout;
    let Ok(addrs) = (host, port).to_socket_addrs() else {
        return false;
    };
    let host_hdr = if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    };
    for addr in addrs.take(4) {
        let allowed_addr = match addr.ip() {
            IpAddr::V4(v4) => v4.is_loopback() || is_private_v4(&v4),
            IpAddr::V6(v6) => v6.is_loopback(),
        };
        if !allowed_addr {
            continue;
        }
        let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
            return false;
        };
        if rem.is_zero() {
            return false;
        }
        let Ok(mut stream) = TcpStream::connect_timeout(&addr, rem) else {
            continue;
        };
        let _ = stream.set_read_timeout(Some(rem));
        let _ = stream.set_write_timeout(Some(rem));
        let request = format!("GET /health HTTP/1.0\r\nHost: {host_hdr}\r\nConnection: close\r\n\r\n");
        if stream.write_all(request.as_bytes()).is_err() {
            continue;
        }
        let mut buf = [0u8; 2048];
        let mut filled = 0usize;
        while filled < buf.len() {
            let Some(read_rem) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            if read_rem.is_zero() {
                break;
            }
            let _ = stream.set_read_timeout(Some(read_rem));
            match stream.read(&mut buf[filled..]) {
                Ok(0) => break,
                Ok(n) => filled += n,
                Err(_) => break,
            }
        }
        if filled < 16 {
            continue;
        }
        let resp = String::from_utf8_lossy(&buf[..filled]);
        if !resp.starts_with("HTTP/1.") {
            continue;
        }
        let status_ok = buf.get(9..12) == Some(b"200");
        if !status_ok {
            continue;
        }
        // Require a JSON health payload with `"status"` (e.g. `{"status":"ok",...}`)
        // so arbitrary LAN HTTP servers returning 200 HTML cannot hijack `api_base()`.
        let Some((_, body)) = resp.split_once("\r\n\r\n") else {
            continue;
        };
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(body.trim()) {
            let status_field = v.get("status").and_then(|s| s.as_str());
            if matches!(status_field, Some("ok" | "healthy")) {
                return true;
            }
        }
    }
    false
}

/// Finds a reachable `yt-music-api` service on the local network and returns its base URL.
///
/// Hardened: disabled by default in production so rogue LAN hosts or `10.0.2.2` cannot
/// silently hijack the local API host. Callers must explicitly opt in via
/// `POLYHROME_ALLOW_LAN_DISCOVERY=1` (and `10.0.2.2` is only ever probed on Android).
pub fn discover_api_base(timeout: Duration) -> Option<String> {
    let opted_in = std::env::var("POLYHROME_ALLOW_LAN_DISCOVERY")
        .ok()
        .is_some_and(|v| matches!(v.trim(), "1" | "true" | "TRUE" | "yes"));
    if !opted_in {
        return None;
    }

    let mut candidates: Vec<String> = Vec::new();
    // Only ever sweep an address range the device is actually a member of and that is
    // private: on mobile data the local address belongs to the carrier, and probing 254
    // of *their* hosts is both pointless (the desktop isn't there) and hostile.
    if let Some(local) = local_ipv4().filter(is_private_v4) {
        let [a, b, c, own] = local.octets();
        // Own subnet first, starting next to this device: routers sit at .1, and a
        // desktop handed a lease near the phone's is the common case.
        let mut hosts: Vec<u8> = (1u8..=254).collect();
        hosts.sort_by_key(|h| (*h as i32 - own as i32).abs());
        candidates.extend(
            hosts
                .into_iter()
                .filter(|h| *h != own)
                .map(|h| format!("{a}.{b}.{c}.{h}")),
        );
    }
    #[cfg(target_os = "android")]
    candidates.push("10.0.2.2".to_string());

    let overall_deadline = Instant::now() + timeout.saturating_mul(6).max(Duration::from_secs(2));
    for chunk in candidates.chunks(64) {
        let Some(rem) = overall_deadline.checked_duration_since(Instant::now()) else {
            break;
        };
        if rem.is_zero() {
            break;
        }
        let per_probe = timeout.min(rem);
        let handles: Vec<_> = chunk
            .iter()
            .cloned()
            .map(|host| {
                std::thread::spawn(move || probe(&host, API_PORT, per_probe).then_some(host))
            })
            .collect();
        let mut hit = None;
        for handle in handles {
            if let Ok(Some(host)) = handle.join() {
                // Keep draining the chunk so no thread outlives this call, but remember
                // the first responder — the ordering above makes it the likeliest match.
                if hit.is_none() {
                    hit = Some(host);
                }
            }
        }
        if let Some(host) = hit {
            return Some(format!("http://{host}:{API_PORT}"));
        }
    }
    None
}

/// This device's LAN address, learned from the routing table rather than by
/// enumerating interfaces (which needs platform APIs): connecting a UDP socket
/// sends nothing but makes the kernel pick the source address it would use.
fn local_ipv4() -> Option<Ipv4Addr> {
    let socket = std::net::UdpSocket::bind(("0.0.0.0", 0)).ok()?;
    socket.connect(("8.8.8.8", 53)).ok()?;
    match socket.local_addr().ok()? {
        SocketAddr::V4(addr) => Some(*addr.ip()),
        SocketAddr::V6(_) => None,
    }
}

/// RFC 1918 private IPv4 ranges only (never carrier-grade NAT or public space).
fn is_private_v4(ip: &Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    match (a, b) {
        (10, _) => true,
        (172, 16..=31) => true,
        (192, 168) => true,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_trailing_slash_and_falls_back_when_cleared() {
        set_api_base("http://192.168.0.12:8000/");
        assert_eq!(api_base(), "http://192.168.0.12:8000");
        // Reject untrusted public / userinfo / CRLF / path overrides.
        set_api_base("https://evil.example:8000");
        assert_eq!(api_base(), "http://192.168.0.12:8000");
        set_api_base("http://user@127.0.0.1:8000");
        assert_eq!(api_base(), "http://192.168.0.12:8000");
        set_api_base("http://127.0.0.1:8000/bad");
        assert_eq!(api_base(), "http://192.168.0.12:8000");
        set_api_base("   ");
        assert_eq!(api_base(), DEFAULT_API_BASE);
    }

    #[test]
    fn probe_base_parses_authority_forms() {
        // Nothing listens on these, so a `true` here would mean the parser fed
        // `probe` a bogus host and something else answered.
        let quick = Duration::from_millis(1);
        assert!(!probe_base("http://127.0.0.1:1", quick));
        assert!(!probe_base("http://127.0.0.1:1/", quick));
        assert!(!probe_base("http://127.0.0.1:1/path", quick));
        assert!(!probe_base("http://user@127.0.0.1:1", quick));
        assert!(!probe_base("http://169.254.169.254:80", quick));
        assert!(!probe_base("http://8.8.8.8:8000", quick));
        assert!(!probe_base("", quick));
        assert!(!probe("127.0.0.1\r\nX-Injected: 1", 8000, quick));
    }

    #[test]
    fn discover_disabled_without_explicit_opt_in() {
        std::env::remove_var("POLYHROME_ALLOW_LAN_DISCOVERY");
        assert_eq!(discover_api_base(Duration::from_millis(10)), None);
    }

    #[test]
    fn only_rfc1918_subnets_are_sweepable() {
        assert!(is_private_v4(&Ipv4Addr::new(192, 168, 1, 146)));
        assert!(is_private_v4(&Ipv4Addr::new(10, 0, 2, 15)));
        assert!(is_private_v4(&Ipv4Addr::new(172, 20, 3, 4)));
        // Carrier-grade NAT (mobile data) and public space stay untouched.
        assert!(!is_private_v4(&Ipv4Addr::new(100, 64, 0, 7)));
        assert!(!is_private_v4(&Ipv4Addr::new(172, 32, 0, 1)));
        assert!(!is_private_v4(&Ipv4Addr::new(8, 8, 8, 8)));
    }
}
