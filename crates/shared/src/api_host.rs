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
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::RwLock;
use std::time::Duration;

pub const DEFAULT_API_BASE: &str = "http://127.0.0.1:8000";

static API_BASE: RwLock<Option<String>> = RwLock::new(None);

/// Normalizes and stores the service root (no trailing slash, no `/api/v1` suffix).
/// An empty/blank value clears the override so the env var / default applies again.
pub fn set_api_base(url: &str) {
    let trimmed = url.trim().trim_end_matches('/');
    let value = if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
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
        .map(|v| v.trim().trim_end_matches('/').to_string())
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| DEFAULT_API_BASE.to_string())
}

/// Port the service listens on; discovery only ever looks here.
pub const API_PORT: u16 = 8000;

/// Same check as [`probe`], but for a full base URL like `http://192.168.1.5:8000`.
pub fn probe_base(base: &str, timeout: Duration) -> bool {
    let authority = base
        .trim()
        .trim_end_matches('/')
        .rsplit("//")
        .next()
        .unwrap_or("");
    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) => (h, p.parse().unwrap_or(API_PORT)),
        None => (authority, API_PORT),
    };
    !host.is_empty() && probe(host, port, timeout)
}

/// Answers whether `base` currently has a live `yt-music-api` behind it.
///
/// Raw HTTP/1.0 over `TcpStream` on purpose: this crate has no HTTP client, the
/// check is one request with a hard deadline, and it must work identically on the
/// phone (where it runs against ~254 addresses at once) and on the desktop.
pub fn probe(host: &str, port: u16, timeout: Duration) -> bool {
    if host.is_empty() || host.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return false;
    }
    let Ok(addrs) = (host, port).to_socket_addrs() else {
        return false;
    };
    for addr in addrs {
        let Ok(mut stream) = TcpStream::connect_timeout(&addr, timeout) else {
            continue;
        };
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(timeout));
        let request = format!("GET /health HTTP/1.0\r\nHost: {host}:{port}\r\n\r\n");
        if stream.write_all(request.as_bytes()).is_err() {
            continue;
        }
        // The status line plus a few headers is all we need; `read_to_end` would wait
        // out the full body (and the service's JSON is tiny but not zero-cost).
        let mut head = [0u8; 256];
        let mut filled = 0;
        while filled < head.len() {
            match stream.read(&mut head[filled..]) {
                Ok(0) => break,
                Ok(n) => filled += n,
                Err(_) => break,
            }
            if head[..filled].windows(4).any(|w| w == b"\r\n\r\n") {
                break;
            }
        }
        if String::from_utf8_lossy(&head[..filled]).starts_with("HTTP/1.") && filled > 12 {
            let status_ok = head[9..12] == *b"200";
            if status_ok {
                return true;
            }
        }
    }
    false
}

/// Finds a reachable service on the local network and returns its base URL.
///
/// Blocking and thread-parallel (one thread per candidate, capped by chunking): the
/// phone has no way to know the desktop's DHCP address, so every host in its own /24
/// gets probed, plus `10.0.2.2` — the host loopback alias inside the Android emulator.
/// Called off the UI thread; a full sweep of a quiet /24 costs about one `timeout`.
pub fn discover_api_base(timeout: Duration) -> Option<String> {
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
    candidates.push("10.0.2.2".to_string());

    for chunk in candidates.chunks(64) {
        let handles: Vec<_> = chunk
            .iter()
            .cloned()
            .map(|host| {
                std::thread::spawn(move || probe(&host, API_PORT, timeout).then_some(host))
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
fn local_ipv4() -> Option<std::net::Ipv4Addr> {
    let socket = std::net::UdpSocket::bind(("0.0.0.0", 0)).ok()?;
    socket.connect(("8.8.8.8", 53)).ok()?;
    match socket.local_addr().ok()? {
        SocketAddr::V4(addr) => Some(*addr.ip()),
        SocketAddr::V6(_) => None,
    }
}

/// RFC 1918 plus the carrier-grade NAT block, which is what a phone gets on mobile
/// data and must never be swept.
fn is_private_v4(ip: &std::net::Ipv4Addr) -> bool {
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
        assert!(!probe_base("", quick));
        assert!(!probe("127.0.0.1\r\nX-Injected: 1", 8000, quick));
    }

    #[test]
    fn only_rfc1918_subnets_are_sweepable() {
        use std::net::Ipv4Addr;
        assert!(is_private_v4(&Ipv4Addr::new(192, 168, 1, 146)));
        assert!(is_private_v4(&Ipv4Addr::new(10, 0, 2, 15)));
        assert!(is_private_v4(&Ipv4Addr::new(172, 20, 3, 4)));
        // Carrier-grade NAT (mobile data) and public space stay untouched.
        assert!(!is_private_v4(&Ipv4Addr::new(100, 64, 0, 7)));
        assert!(!is_private_v4(&Ipv4Addr::new(172, 32, 0, 1)));
        assert!(!is_private_v4(&Ipv4Addr::new(8, 8, 8, 8)));
    }
}
