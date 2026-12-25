//! Shared SSRF IP, hostname, and DNS validation helpers used across providers
//! and the native Flutter Rust core.
//!
//! Pure `std` implementation (zero extra crate dependencies) so `polyhrome-shared`
//! stays lightweight while keeping one authoritative blocklist across server and client.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, ToSocketAddrs};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

const DNS_CACHE_MAX_ENTRIES: usize = 256;
const DNS_CACHE_TTL: Duration = Duration::from_secs(60);

struct DnsCacheEntry {
    addrs: Vec<SocketAddr>,
    expires_at: Instant,
}

static DNS_CACHE: LazyLock<Mutex<HashMap<String, DnsCacheEntry>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Returns `true` if `ip` is a non-public / reserved IPv4 address:
/// private RFC1918, loopback, link-local, unspecified (`0.0.0.0/8`), broadcast,
/// multicast, documentation, Tailscale/CGNAT (`100.64.0.0/10`), IETF protocol
/// assignments (`192.0.0.0/24`), 6to4 relay (`192.88.99.0/24`), benchmarking /
/// Fake-IP (`198.18.0.0/15`), and Class E reserved (`240.0.0.0/4`).
pub fn is_blocked_ipv4(ip: Ipv4Addr) -> bool {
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

/// Returns `true` if `ip` is non-global / reserved / internal across IPv4 and IPv6.
///
/// Enforces a strict `2000::/3` global-unicast allowlist for IPv6 (automatically
/// blocking ULA `fc00::/7`, link-local `fe80::/10`, site-local `fec0::/10`,
/// IPv4-compatible `::/96`, local-use NAT64 `64:ff9b:1::/48`, discard `100::/64`,
/// loopback `::1`, unspecified `::`, multicast `ff00::/8`, and IPv4-translated
/// `::ffff:0:0:0/96`), checks embedded IPv4 in IPv4-mapped `::ffff:0:0/96` and
/// well-known NAT64 `64:ff9b::/96`, and blocks Teredo (`2001::/32`), benchmarking
/// (`2001:2::/48`), ORCHID (`2001:10::/28`, `2001:20::/28`), documentation
/// (`2001:db8::/32`, `3fff::/20`), and 6to4 (`2002::/16`).
pub fn is_blocked_ip(ip: IpAddr) -> bool {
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

/// Same as [`is_blocked_ip`], except literal well-known NAT64 `64:ff9b::/96` is
/// unconditionally blocked (a URL literal should never specify a NAT64 prefix).
pub fn is_blocked_ip_literal(ip: IpAddr) -> bool {
    if let IpAddr::V6(v6) = ip {
        let segs = v6.segments();
        if segs[0..6] == [0x0064, 0xff9b, 0, 0, 0, 0] {
            return true;
        }
    }
    is_blocked_ip(ip)
}

/// Parses an IPv4 or (optionally bracketed) IPv6 host literal.
pub fn parse_ip_host_str(host: &str) -> Option<IpAddr> {
    if let Ok(v4) = host.parse::<Ipv4Addr>() {
        return Some(IpAddr::V4(v4));
    }
    let v6_str = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host);
    if let Ok(v6) = v6_str.parse::<std::net::Ipv6Addr>() {
        return Some(IpAddr::V6(v6));
    }
    None
}

/// Detects decimal/octal/hex IPv4 shorthand forms such as `127.1`, `0177.0.0.1`,
/// `0x7f.0.0.1`, or `2130706433`.
pub fn looks_numeric_or_hex_ip_host(host: &str) -> bool {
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

/// Returns `true` if `host` is a syntactically valid, non-internal public DNS hostname
/// (not an IP literal, not localhost/mDNS/Tailscale/LAN/home/internal/arpa).
pub fn is_public_domain_name(host: &str) -> bool {
    let h = host.trim_end_matches('.').to_ascii_lowercase();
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
        || h.ends_with(".localdomain")
        || h.ends_with(".internal")
        || h.ends_with(".arpa")
        || h.ends_with(".lan")
        || h.ends_with(".home")
        || h.ends_with(".ts.net")
        || h.ends_with(".intranet")
        || parse_ip_host_str(&h).is_some()
        || looks_numeric_or_hex_ip_host(&h)
    {
        return false;
    }
    true
}

/// Checks whether a host matches an exact domain or any subdomain of `suffix`.
pub fn host_matches_domain(host: &str, suffix: &str) -> bool {
    let h = host.trim_end_matches('.');
    h.eq_ignore_ascii_case(suffix)
        || (h.len() > suffix.len()
            && h.as_bytes()[h.len() - suffix.len() - 1] == b'.'
            && h[h.len() - suffix.len()..].eq_ignore_ascii_case(suffix))
}

/// Resolves `host` via the OS resolver (with a bounded 60s TTL cache) and rejects
/// any non-public hostname or resolution containing any blocked/private/loopback/
/// link-local/Tailscale/reserved IP address.
///
/// Intended to be invoked inside `tokio::task::spawn_blocking` gated by a bounded
/// semaphore and timeout so slow DNS servers cannot exhaust Tokio's blocking pool.
pub fn resolve_public_addrs_blocking(host: &str) -> std::io::Result<Vec<SocketAddr>> {
    let norm = host.trim_end_matches('.').to_ascii_lowercase();
    if !is_public_domain_name(&norm) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "blocked non-public host",
        ));
    }

    let now = Instant::now();
    {
        let mut cache = DNS_CACHE.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(entry) = cache.get(&norm) {
            if entry.expires_at > now {
                return Ok(entry.addrs.clone());
            }
            cache.remove(&norm);
        }
    }

    let resolved: Vec<SocketAddr> = (norm.as_str(), 443u16).to_socket_addrs()?.collect();
    if resolved.is_empty() || resolved.iter().any(|sa| is_blocked_ip(sa.ip())) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "DNS resolved to blocked non-public IP",
        ));
    }

    {
        let mut cache = DNS_CACHE.lock().unwrap_or_else(|p| p.into_inner());
        if cache.len() >= DNS_CACHE_MAX_ENTRIES {
            let now2 = Instant::now();
            cache.retain(|_, v| v.expires_at > now2);
            if cache.len() >= DNS_CACHE_MAX_ENTRIES {
                cache.clear();
            }
        }
        cache.insert(
            norm,
            DnsCacheEntry {
                addrs: resolved.clone(),
                expires_at: Instant::now() + DNS_CACHE_TTL,
            },
        );
    }

    Ok(resolved)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_all_non_global_v4_and_v6_ranges() {
        for blocked in [
            "0.0.0.0",
            "127.0.0.1",
            "10.0.0.1",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.169.254",
            "100.64.0.1",
            "100.127.255.254",
            "192.0.0.1",
            "192.88.99.1",
            "198.18.0.1",
            "198.19.255.254",
            "240.0.0.1",
            "255.255.255.255",
            "::",
            "::1",
            "::127.0.0.1",
            "::ffff:127.0.0.1",
            "::ffff:100.64.0.1",
            "::ffff:198.18.0.1",
            "::ffff:0:1.1.1.1",
            "fc00::1",
            "fd7a:115c:a1e0::1",
            "fe80::1",
            "fec0::1",
            "100::1",
            "64:ff9b:1::1",
            "64:ff9b::127.0.0.1",
            "64:ff9b::100.64.0.1",
            "2001::1",
            "2001:2::1",
            "2001:10::1",
            "2001:20::1",
            "2001:db8::1",
            "2002:7f00:1::",
            "3fff::1",
        ] {
            let ip: IpAddr = blocked.parse().unwrap();
            assert!(is_blocked_ip(ip), "expected blocked: {blocked}");
        }

        // Literal NAT64 64:ff9b::1.1.1.1 is blocked as a URL literal, allowed for DNS64.
        let nat64_pub: IpAddr = "64:ff9b::1.1.1.1".parse().unwrap();
        assert!(!is_blocked_ip(nat64_pub));
        assert!(is_blocked_ip_literal(nat64_pub));

        for allowed in ["1.1.1.1", "8.8.8.8", "100.63.255.254", "2606:4700:4700::1111"] {
            let ip: IpAddr = allowed.parse().unwrap();
            assert!(!is_blocked_ip(ip), "expected allowed: {allowed}");
            assert!(!is_blocked_ip_literal(ip), "expected literal allowed: {allowed}");
        }
    }

    #[test]
    fn public_domain_rejects_internal_suffixes_and_ip_shorthands() {
        assert!(is_public_domain_name("music.polyhrome.online"));
        assert!(is_public_domain_name("rr1---sn.googlevideo.com"));
        for bad in [
            "",
            "localhost",
            "foo.localhost",
            "printer.local",
            "box.localdomain",
            "metadata.google.internal",
            "router.home.arpa",
            "mybox.ts.net",
            "nas.lan",
            "router.home",
            "corp.intranet",
            "127.0.0.1",
            "127.1",
            "0177.0.0.1",
            "0x7f.0.0.1",
            "2130706433",
            "[::1]",
            ".example.com",
            "a..b.com",
        ] {
            assert!(!is_public_domain_name(bad), "expected rejected host: {bad}");
        }
    }
}
