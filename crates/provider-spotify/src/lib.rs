//! `provider-spotify` — fast, keyless Spotify catalog & metadata source.
//!
//! Model (Spotube-style):
//! * **Catalog & Search**: anonymous token extracted from Spotify's public embed
//!   page + Pathfinder GraphQL (`searchTracks`), with automatic 401 token refresh,
//!   in-memory TTL search cache (<1 ms repeat hits), short circuit breaker for
//!   blocked networks, and optional `SPOTIFY_CLIENT_ID`/`SPOTIFY_CLIENT_SECRET`
//!   REST v1 fallback.
//! * **Full-length playback**: handled by the player's `substitute()` via native
//!   YouTube / SoundCloud / Bandcamp; `stream_source()` remains available for
//!   explicit 30-second embed preview inspection only.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicU32, Ordering as AtomicOrdering};
use std::sync::{Arc, LazyLock, Mutex as StdMutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use polyhrome_shared::net_guard::{
    host_matches_domain, is_public_domain_name, resolve_public_addrs_blocking,
};
use polyhrome_shared::{ArtistProfile, ProviderError, SearchCandidate};
use serde_json::Value;

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) \
                  Chrome/131.0.0.0 Safari/537.36";
const EMBED_TRACK: &str = "11dFghVXANMlKmJXsNCbNl";
const GQL_ENDPOINT: &str = "https://api-partner.spotify.com/pathfinder/v2/query";
const SEARCH_TRACKS_HASH: &str =
    "bc1ca2fcd0ba1013a0fc88e6cc4f190af501851e3dafd3e1ef85840297694428";

const SEARCH_CACHE_MAX: usize = 64;
const SEARCH_CACHE_TTL: Duration = Duration::from_secs(180);
const ARTIST_CACHE_MAX: usize = 32;
const ARTIST_CACHE_TTL: Duration = Duration::from_secs(300);
const CIRCUIT_BREAK_FOR: Duration = Duration::from_secs(60);
const POLITE_PAGE_DELAY: Duration = Duration::from_millis(150);
const MAX_ARTIST_EXTRA_PAGES: usize = 3;
const MAX_SPOTIFY_BODY_BYTES: usize = 4 * 1024 * 1024;
const MIN_TOKEN_TTL_SECS: u64 = 60;
const MAX_TOKEN_TTL_SECS: u64 = 3600;
const SPOTIFY_ALLOWED_DOMAINS: &[&str] = &["spotify.com", "scdn.co", "spotifycdn.com"];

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

fn is_spotify_cdn_url(raw: &str) -> bool {
    if raw.is_empty() || raw.len() > 4096 || raw.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        return false;
    }
    let Ok(u) = reqwest::Url::parse(raw) else {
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
    SPOTIFY_ALLOWED_DOMAINS
        .iter()
        .any(|d| host_matches_domain(host, d))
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

async fn read_text_limited(resp: reqwest::Response, max_bytes: usize) -> Result<String, ProviderError> {
    let bytes = read_bytes_limited(resp, max_bytes).await?;
    String::from_utf8(bytes).map_err(|e| net(e))
}

async fn read_json_limited(resp: reqwest::Response, max_bytes: usize) -> Result<Value, ProviderError> {
    let bytes = read_bytes_limited(resp, max_bytes).await?;
    serde_json::from_slice::<Value>(&bytes).map_err(net)
}

fn sp_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects");
        }
        if !is_spotify_cdn_url(attempt.url().as_str()) {
            return attempt.error("blocked Spotify redirect host");
        }
        attempt.follow()
    })
}

static CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(6))
        .timeout(Duration::from_secs(12))
        .pool_idle_timeout(Duration::from_secs(90))
        .tcp_nodelay(true)
        .redirect(sp_redirect_policy())
        .dns_resolver(Arc::new(SafePublicDnsResolver))
        .user_agent(UA)
        .build()
        .expect("provider-spotify HTTP client")
});

#[derive(Clone)]
struct CachedToken {
    value: String,
    expires_at: Instant,
}

/// Cached anonymous embed token (works with Pathfinder GQL).
static ANON_TOKEN: LazyLock<StdMutex<Option<CachedToken>>> =
    LazyLock::new(|| StdMutex::new(None));
/// Cached dev-app `client_credentials` token (works with REST v1 `/v1/search`).
static REST_TOKEN: LazyLock<StdMutex<Option<CachedToken>>> =
    LazyLock::new(|| StdMutex::new(None));
type SearchCacheEntry = (String, Vec<SearchCandidate>, Instant);
type ArtistCacheEntry = (String, ArtistProfile, Instant);

/// Bounded TTL cache for search queries so repeated queries & chip switches are instant (<1 ms).
static SEARCH_CACHE: LazyLock<StdMutex<VecDeque<SearchCacheEntry>>> =
    LazyLock::new(|| StdMutex::new(VecDeque::new()));
/// Bounded TTL cache for full Spotify artist profiles.
static ARTIST_CACHE: LazyLock<StdMutex<VecDeque<ArtistCacheEntry>>> =
    LazyLock::new(|| StdMutex::new(VecDeque::new()));

/// Short circuit breaker for `search_tracks_fast` (used in `"all"` search mode) so
/// networks where Spotify is geo-blocked never stall SoundCloud/YouTube results.
static CONSEC_NET_FAILS: AtomicU32 = AtomicU32::new(0);
static SKIP_UNTIL: LazyLock<StdMutex<Option<Instant>>> =
    LazyLock::new(|| StdMutex::new(None));
/// Explicit 60s cooldown after HTTP 429 so we stop hammering Spotify immediately.
static RATE_LIMIT_UNTIL: LazyLock<StdMutex<Option<Instant>>> =
    LazyLock::new(|| StdMutex::new(None));

fn net(e: impl std::fmt::Display) -> ProviderError {
    ProviderError::Network(format!("Spotify: {e}"))
}

fn note_success() {
    CONSEC_NET_FAILS.store(0, AtomicOrdering::Relaxed);
    *SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) = None;
    *RATE_LIMIT_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) = None;
}

fn note_network_failure() {
    let fails = CONSEC_NET_FAILS.fetch_add(1, AtomicOrdering::Relaxed) + 1;
    if fails >= 2 {
        *SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) =
            Some(Instant::now() + CIRCUIT_BREAK_FOR);
    }
}

fn open_circuit_breaker_for_rate_limit() {
    let until = Instant::now() + CIRCUIT_BREAK_FOR;
    CONSEC_NET_FAILS.store(2, AtomicOrdering::Relaxed);
    *SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) = Some(until);
    *RATE_LIMIT_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) = Some(until);
}

fn is_rate_limited() -> bool {
    let mut g = RATE_LIMIT_UNTIL.lock().unwrap_or_else(|p| p.into_inner());
    match *g {
        Some(until) if Instant::now() < until => true,
        Some(_) => {
            *g = None;
            false
        }
        None => false,
    }
}

fn is_circuit_open() -> bool {
    let mut g = SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner());
    match *g {
        Some(until) if Instant::now() < until => true,
        Some(_) => {
            *g = None;
            CONSEC_NET_FAILS.store(0, AtomicOrdering::Relaxed);
            false
        }
        None => false,
    }
}

fn classify_http_status(status: u16) -> Option<ProviderError> {
    match status {
        429 => {
            open_circuit_breaker_for_rate_limit();
            Some(ProviderError::Network(
                "Spotify: слишком много запросов (429)".to_string(),
            ))
        }
        403 | 451 => Some(ProviderError::Network(
            "Spotify: недоступен из вашей сети (геоблок/VPN)".to_string(),
        )),
        _ => None,
    }
}

fn should_fetch_followup_page(page0_len: usize, next_offset: Option<u32>) -> bool {
    next_offset.is_some() && page0_len >= 45
}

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

fn artist_cache_get(key: &str) -> Option<ArtistProfile> {
    let mut q = ARTIST_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    let now = Instant::now();
    q.retain(|(_, _, at)| now.duration_since(*at) < ARTIST_CACHE_TTL);
    let pos = q.iter().position(|(k, _, _)| k == key)?;
    let entry = q.remove(pos)?;
    let res = entry.1.clone();
    q.push_back(entry);
    Some(res)
}

fn artist_cache_put(key: String, profile: ArtistProfile) {
    if key.is_empty() || profile.tracks.is_empty() {
        return;
    }
    let mut q = ARTIST_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(pos) = q.iter().position(|(k, _, _)| k == &key) {
        q.remove(pos);
    }
    while q.len() >= ARTIST_CACHE_MAX {
        q.pop_front();
    }
    q.push_back((key, profile, Instant::now()));
}

/// Free dev-app credentials from the environment
/// (developer.spotify.com → Create app → Client ID / Secret).
fn client_creds() -> Option<(String, String)> {
    let id = std::env::var("SPOTIFY_CLIENT_ID").ok()?;
    let secret = std::env::var("SPOTIFY_CLIENT_SECRET").ok()?;
    (!id.is_empty() && !secret.is_empty()).then_some((id, secret))
}

fn get_cached_token(slot: &StdMutex<Option<CachedToken>>) -> Option<String> {
    let guard = slot.lock().unwrap_or_else(|p| p.into_inner());
    guard
        .as_ref()
        .filter(|c| c.expires_at > Instant::now())
        .map(|c| c.value.clone())
}

fn clamp_token_ttl(ttl: Duration) -> Duration {
    ttl.clamp(
        Duration::from_secs(MIN_TOKEN_TTL_SECS),
        Duration::from_secs(MAX_TOKEN_TTL_SECS),
    )
}

fn put_cached_token(slot: &StdMutex<Option<CachedToken>>, value: String, ttl: Duration) {
    let safe_ttl = clamp_token_ttl(ttl);
    let now = Instant::now();
    let expires_at = now
        .checked_add(safe_ttl)
        .unwrap_or(now);
    let mut g = slot.lock().unwrap_or_else(|p| p.into_inner());
    *g = Some(CachedToken { value, expires_at });
}

fn invalidate_token(slot: &StdMutex<Option<CachedToken>>) {
    let mut g = slot.lock().unwrap_or_else(|p| p.into_inner());
    *g = None;
}

/// Anonymous token from a public embed page. No login, API key, or Premium needed.
async fn fetch_anonymous_token() -> Result<(String, Duration), ProviderError> {
    let url = format!("https://open.spotify.com/embed/track/{EMBED_TRACK}");
    let resp = CLIENT
        .get(&url)
        .header("Referer", "https://open.spotify.com/")
        .header("Accept-Language", "ru-RU,ru;q=0.9,en;q=0.8")
        .send()
        .await
        .map_err(net)?;
    let status = resp.status();
    if let Some(err) = classify_http_status(status.as_u16()) {
        return Err(err);
    }
    if !status.is_success() {
        return Err(ProviderError::Network(format!(
            "Spotify: embed HTTP {status}"
        )));
    }
    let html = read_text_limited(resp, MAX_SPOTIFY_BODY_BYTES).await?;
    embed_session(&html).ok_or_else(|| {
        ProviderError::Network(
            "Spotify: не удалось получить анонимный токен из embed".to_string(),
        )
    })
}

async fn anonymous_token(force_refresh: bool) -> Result<String, ProviderError> {
    if !force_refresh {
        if let Some(tok) = get_cached_token(&ANON_TOKEN) {
            return Ok(tok);
        }
    } else {
        invalidate_token(&ANON_TOKEN);
    }
    let (tok, ttl) = fetch_anonymous_token().await?;
    put_cached_token(&ANON_TOKEN, tok.clone(), clamp_token_ttl(ttl));
    Ok(tok)
}

async fn client_credentials_token(force_refresh: bool) -> Option<String> {
    if !force_refresh {
        if let Some(tok) = get_cached_token(&REST_TOKEN) {
            return Some(tok);
        }
    } else {
        invalidate_token(&REST_TOKEN);
    }
    let (id, secret) = client_creds()?;
    let resp = CLIENT
        .post("https://accounts.spotify.com/api/token")
        .basic_auth(id, Some(secret))
        .form(&[("grant_type", "client_credentials")])
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let v: Value = read_json_limited(resp, 512 * 1024).await.ok()?;
    let tok = v.get("access_token")?.as_str()?.to_string();
    let ttl = clamp_token_ttl(Duration::from_secs(
        v.get("expires_in")
            .and_then(Value::as_u64)
            .unwrap_or(3600)
            .saturating_sub(120),
    ));
    put_cached_token(&REST_TOKEN, tok.clone(), ttl);
    Some(tok)
}

/// Pre-warms the anonymous embed token and TLS connection pool in the background
/// so the user's very first Spotify search responds in one single RTT (~250-500 ms).
pub async fn prewarm() {
    if get_cached_token(&ANON_TOKEN).is_none() && !is_circuit_open() {
        let _ = anonymous_token(false).await;
    }
}

/// Fast search variant intended for `"all"` multi-provider searches:
/// respects the short circuit breaker, caps total wait to `budget`, and fetches
/// one fast page (up to 35 tracks) so multi-source search stays instant.
pub async fn search_tracks_fast(
    query: &str,
    budget: Duration,
) -> Result<Vec<SearchCandidate>, ProviderError> {
    let key = format!("fast:{}", cache_key(query));
    if query.trim().is_empty() {
        return Ok(Vec::new());
    }
    if let Some(hit) = cache_get(&key) {
        return Ok(hit);
    }
    if let Some(hit) = cache_get(&cache_key(query)) {
        return Ok(hit);
    }
    if is_rate_limited() {
        return Err(ProviderError::Network(
            "Spotify: слишком много запросов (429)".to_string(),
        ));
    }
    if is_circuit_open() {
        return Err(ProviderError::Network(
            "Spotify: временно пропущен (сеть недоступна)".to_string(),
        ));
    }
    match tokio::time::timeout(budget, search_tracks_pages(query, false)).await {
        Ok(Ok(list)) => {
            cache_put(key, list.clone());
            Ok(list)
        }
        Ok(Err(e)) => Err(e),
        Err(_) => {
            note_network_failure();
            Err(ProviderError::Network("Spotify: таймаут поиска".to_string()))
        }
    }
}

/// Full Spotify catalog search (used when the user explicitly selects Spotify):
/// fetches page 0 (`limit = 50`) first, then politely expands with either a single
/// follow-up page (`offset = 50, limit = 50`) or up to 3 spaced artist catalog pages
/// when the query targets an artist (including Cyrillic transliterations like
/// `"лил пип"` → `"Lil Peep"`).
pub async fn search_tracks(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let key = cache_key(query);
    if key.is_empty() {
        return Ok(Vec::new());
    }
    if let Some(hit) = cache_get(&key) {
        return Ok(hit);
    }
    if is_rate_limited() {
        return Err(ProviderError::Network(
            "Spotify: слишком много запросов (429)".to_string(),
        ));
    }
    let list = search_tracks_pages(query, true).await?;
    cache_put(key, list.clone());
    Ok(list)
}

/// Checks whether `canonical_lc` is one of the exact artists on a Spotify track
/// (Spotify joins artists with `", "`, so `"Lil Peepo"` will NOT match `"lil peep"`).
pub(crate) fn artist_matches_exact(track_artists: Option<&str>, canonical_lc: &str) -> bool {
    let Some(artists) = track_artists else {
        return false;
    };
    artists
        .split(", ")
        .map(|part| part.trim().to_lowercase())
        .any(|part| part == canonical_lc)
}

fn norm_word(s: &str) -> String {
    s.to_lowercase().replace('ё', "е")
}

/// Detects when a search query is an artist query (including Cyrillic transliterations
/// like `"лил пип"` → `"Lil Peep"`, `"нирвана"` → `"Nirvana"`) rather than a specific song.
/// Returns `(canonical_artist_name, optional_spotify_artist_id)`.
fn detect_dominant_artist(
    page: &GqlPage,
    query: &str,
    min_share_of_25: usize,
    reject_song_title_hits: bool,
) -> Option<(String, Option<String>)> {
    let sample_len = page.tracks.len().min(25);
    if sample_len < 6 {
        return None;
    }
    // Track (total_appearances, primary_artist_appearances, first_seen_rank, display_name)
    // so ties always favor the primary (first-listed) artist in top tracks.
    let mut counts: HashMap<String, (usize, usize, usize, String)> = HashMap::new();
    for (track_idx, t) in page.tracks.iter().take(sample_len).enumerate() {
        let Some(arts) = t.artist.as_deref() else {
            continue;
        };
        let mut seen_in_track = HashSet::new();
        for (art_pos, raw) in arts.split(", ").enumerate() {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            let lc = trimmed.to_lowercase();
            let is_primary = usize::from(art_pos == 0);
            if seen_in_track.insert(lc.clone()) {
                counts
                    .entry(lc)
                    .and_modify(|(c, p, _, _)| {
                        *c += 1;
                        *p += is_primary;
                    })
                    .or_insert_with(|| (1, is_primary, track_idx, trimmed.to_string()));
            }
        }
    }
    let (best_lc, (best_cnt, _, _, best_name)) = counts
        .into_iter()
        .max_by_key(|(_, (c, p, first, _))| (*c, *p, std::cmp::Reverse(*first)))?;
    let threshold = (min_share_of_25 * sample_len).div_ceil(25);
    if best_cnt < threshold {
        return None;
    }

    if reject_song_title_hits {
        let best_norm = norm_word(&best_name);
        let q_tokens: Vec<String> = query
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| w.chars().count() >= 2)
            .map(norm_word)
            .collect();
        // If any query word that is NOT part of the artist's own name appears in one of
        // the top 3 track titles, the user is searching for a specific song (e.g.
        // "Кино Группа крови" or "Radiohead Creep"), not the whole discography.
        let top_titles: Vec<String> = page
            .tracks
            .iter()
            .take(3)
            .map(|t| norm_word(&t.title))
            .collect();
        let has_song_word = q_tokens.iter().any(|tok| {
            !best_norm.contains(tok.as_str())
                && top_titles.iter().any(|title| title.contains(tok.as_str()))
        });
        if has_song_word {
            return None;
        }
    }

    let artist_id = page
        .artist_ids
        .iter()
        .find(|(n, _)| n.to_lowercase() == best_lc)
        .map(|(_, id)| id.clone());
    Some((best_name, artist_id))
}

/// Executes a single Pathfinder GQL search page, refreshing the anonymous token
/// once (`force_refresh = true`) and retrying on HTTP 401 so `*tok` stays valid
/// for all subsequent calls in the same operation.
async fn search_gql_page_with_refresh(
    tok: &mut String,
    query: &str,
    offset: u32,
    limit: u32,
) -> Result<GqlPage, ProviderError> {
    match search_gql_page(tok, query, offset, limit).await {
        Ok(page) => {
            note_success();
            Ok(page)
        }
        Err(GqlError::Unauthorized) => {
            let fresh = anonymous_token(true).await?;
            *tok = fresh;
            match search_gql_page(tok, query, offset, limit).await {
                Ok(page) => {
                    note_success();
                    Ok(page)
                }
                Err(GqlError::Unauthorized) => Err(ProviderError::Network(
                    "Spotify GQL: 401 Unauthorized".to_string(),
                )),
                Err(GqlError::Other(e)) => Err(e),
            }
        }
        Err(GqlError::Other(e)) => Err(e),
    }
}

/// Fetches up to `max_pages` pages (`limit = 100`) sequentially with a polite
/// `150ms` delay between requests, refreshing the token once on HTTP 401 and
/// stopping immediately when Spotify reports no `nextOffset`, returns an empty
/// page, or rejects with an error (e.g. 429/403).
async fn fetch_gql_polite_pages(
    tok: &mut String,
    query: &str,
    start_offset: u32,
    max_pages: usize,
) -> Result<Vec<SearchCandidate>, GqlError> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut refreshed = false;
    for page_idx in 0..max_pages {
        if is_rate_limited() {
            break;
        }
        tokio::time::sleep(POLITE_PAGE_DELAY).await;
        let offset = start_offset + (page_idx as u32) * 100;
        let page_res = match search_gql_page(tok, query, offset, 100).await {
            Err(GqlError::Unauthorized) if !refreshed => {
                refreshed = true;
                match anonymous_token(true).await {
                    Ok(fresh) => {
                        *tok = fresh;
                        search_gql_page(tok, query, offset, 100).await
                    }
                    Err(e) => Err(GqlError::Other(e)),
                }
            }
            other => other,
        };
        match page_res {
            Ok(page) => {
                note_success();
                let has_more = page.next_offset.is_some() && !page.tracks.is_empty();
                for t in page.tracks {
                    if seen.insert(t.external_id.clone()) {
                        out.push(t);
                    }
                }
                if !has_more {
                    break;
                }
            }
            Err(GqlError::Unauthorized) if out.is_empty() => {
                return Err(GqlError::Unauthorized);
            }
            Err(e) if out.is_empty() => return Err(e),
            Err(_) => break,
        }
    }
    Ok(out)
}

async fn search_tracks_pages(
    query: &str,
    full_catalog: bool,
) -> Result<Vec<SearchCandidate>, ProviderError> {
    let mut gql_err: Option<ProviderError> = None;
    for attempt in 0..2 {
        let mut tok = match anonymous_token(attempt > 0).await {
            Ok(t) => t,
            Err(e) => {
                gql_err = Some(e);
                break;
            }
        };
        let res: Result<Vec<SearchCandidate>, GqlError> = if full_catalog {
            match search_gql_page(&tok, query, 0, 50).await {
                Ok(page0) => {
                    let dominant = detect_dominant_artist(&page0, query, 16, true);
                    let next_offset = page0.next_offset;
                    let page0_len = page0.tracks.len();
                    let mut base_tracks = Vec::with_capacity(page0_len);
                    let mut seen_base = HashSet::new();
                    for t in page0.tracks {
                        if seen_base.insert(t.external_id.clone()) {
                            base_tracks.push(t);
                        }
                    }
                    if next_offset.is_some() {
                        if let Some((canonical, _)) = dominant {
                            let artist_q = format!("artist:\"{}\"", canonical.replace('"', ""));
                            let canonical_lc = canonical.to_lowercase();
                            let extra = fetch_gql_polite_pages(
                                &mut tok,
                                &artist_q,
                                0,
                                MAX_ARTIST_EXTRA_PAGES,
                            )
                            .await
                            .unwrap_or_default();
                            let mut merged =
                                Vec::with_capacity(base_tracks.len() + extra.len());
                            let mut seen = HashSet::new();
                            // 1. Top hits by the exact artist in Spotify's primary search order.
                            for t in &base_tracks {
                                if artist_matches_exact(t.artist.as_deref(), &canonical_lc)
                                    && seen.insert(t.external_id.clone())
                                {
                                    merged.push(t.clone());
                                }
                            }
                            // 2. Artist catalog pages from `artist:"<canonical>"` (polite, <= 3 pages).
                            for t in extra {
                                if artist_matches_exact(t.artist.as_deref(), &canonical_lc)
                                    && seen.insert(t.external_id.clone())
                                {
                                    merged.push(t);
                                }
                            }
                            // 3. Remaining non-artist hits (remixes, covers, tributes, related).
                            for t in base_tracks {
                                if seen.insert(t.external_id.clone()) {
                                    merged.push(t);
                                }
                            }
                            Ok(merged)
                        } else if should_fetch_followup_page(page0_len, next_offset) {
                            tokio::time::sleep(POLITE_PAGE_DELAY).await;
                            if let Ok(page1) = search_gql_page(&tok, query, 50, 50).await {
                                for t in page1.tracks {
                                    if seen_base.insert(t.external_id.clone()) {
                                        base_tracks.push(t);
                                    }
                                }
                            }
                            Ok(base_tracks)
                        } else {
                            Ok(base_tracks)
                        }
                    } else {
                        Ok(base_tracks)
                    }
                }
                Err(e) => Err(e),
            }
        } else {
            search_gql_page(&tok, query, 0, 50)
                .await
                .map(|p| p.tracks)
        };
        match res {
            Ok(list) => {
                note_success();
                return Ok(list);
            }
            Err(GqlError::Unauthorized) if attempt == 0 => {
                invalidate_token(&ANON_TOKEN);
                continue;
            }
            Err(GqlError::Unauthorized) => {
                gql_err = Some(ProviderError::Network(
                    "Spotify GQL: 401 Unauthorized".to_string(),
                ));
                break;
            }
            Err(GqlError::Other(e)) => {
                gql_err = Some(e);
                break;
            }
        }
    }

    // Genuine REST v1 fallback using its own `client_credentials` token (never reuses
    // the anonymous embed token which REST v1 rejects).
    if let Some(rest_tok) = client_credentials_token(false).await {
        match search_rest(&rest_tok, query).await {
            Ok(list) => {
                note_success();
                return Ok(list);
            }
            Err(e) => {
                invalidate_token(&REST_TOKEN);
                note_network_failure();
                return Err(ProviderError::Network(format!(
                    "Spotify: GQL: {}; REST: {e}",
                    gql_err
                        .map(|x| x.to_string())
                        .unwrap_or_else(|| "unavailable".into())
                )));
            }
        }
    }

    note_network_failure();
    Err(gql_err.unwrap_or_else(|| {
        ProviderError::Network("Spotify: поиск временно недоступен".to_string())
    }))
}

/// Fetches the artist's portrait avatar from Spotify's public embed page (best-effort).
async fn fetch_artist_embed_avatar(artist_id: &str) -> Option<String> {
    if !id_ok(artist_id) {
        return None;
    }
    let url = format!("https://open.spotify.com/embed/artist/{artist_id}");
    let html = tokio::time::timeout(Duration::from_secs(3), async {
        let resp = CLIENT
            .get(&url)
            .header("Referer", "https://open.spotify.com/")
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        read_text_limited(resp, MAX_SPOTIFY_BODY_BYTES).await.ok()
    })
    .await
    .ok()??;
    let v = next_data(&html)?;
    let images = v
        .pointer("/props/pageProps/state/data/entity/visualIdentity/image")
        .and_then(Value::as_array)?;
    images
        .iter()
        .filter_map(|s| {
            let u = s.get("url").and_then(Value::as_str)?;
            if !is_spotify_cdn_url(u) {
                return None;
            }
            let w = s.get("maxWidth").and_then(Value::as_u64).unwrap_or(0);
            Some((w, u))
        })
        .max_by_key(|(w, _)| *w)
        .map(|(_, u)| normalize_cover_url(u))
        .filter(|u| is_spotify_cdn_url(u))
}

/// Spotify artist catalog page: resolves the canonical artist name (including Cyrillic
/// queries like `"лил пип"` → `"Lil Peep"`), fetches the artist's complete Spotify
/// catalog (up to Spotify's 1000-track GQL ceiling), filters strictly to exact artist
/// matches, and loads the artist portrait avatar.
pub async fn artist_profile(name: &str) -> Result<ArtistProfile, ProviderError> {
    let clean = name.trim();
    if clean.is_empty() {
        return Err(ProviderError::NotFound("Пустое имя артиста".to_string()));
    }
    let ckey = cache_key(clean);
    if let Some(hit) = artist_cache_get(&ckey) {
        return Ok(hit);
    }

    if is_rate_limited() {
        return Err(ProviderError::Network(
            "Spotify: слишком много запросов (429)".to_string(),
        ));
    }

    let mut tok = anonymous_token(false).await?;

    let direct_q = format!("artist:\"{}\"", clean.replace('"', ""));
    let mut initial_err: Option<ProviderError> = None;
    let scoped_p0 = match search_gql_page_with_refresh(&mut tok, &direct_q, 0, 100).await {
        Ok(p) => Some(p),
        Err(e) => {
            initial_err = Some(e);
            None
        }
    };
    let broad_p0 = if is_rate_limited() {
        None
    } else {
        tokio::time::sleep(POLITE_PAGE_DELAY).await;
        match search_gql_page_with_refresh(&mut tok, clean, 0, 50).await {
            Ok(p) => Some(p),
            Err(e) => {
                initial_err.get_or_insert(e);
                None
            }
        }
    };
    if scoped_p0.is_none() && broad_p0.is_none() {
        if let Some(err) = initial_err {
            return Err(err);
        }
    }

    let clean_lc = clean.to_lowercase();
    let mut canonical = clean.to_string();
    let mut artist_id: Option<String> = None;
    let mut used_direct_p0 = false;

    // 1. Check if `artist:"<clean>"` already directly matched `<clean>`.
    if let Some(ref p0) = scoped_p0 {
        let exact_cnt = p0
            .tracks
            .iter()
            .filter(|t| artist_matches_exact(t.artist.as_deref(), &clean_lc))
            .count();
        if exact_cnt > 0 {
            used_direct_p0 = true;
            if let Some((n, id)) = p0.artist_ids.iter().find(|(n, _)| n.to_lowercase() == clean_lc)
            {
                canonical = n.clone();
                artist_id = Some(id.clone());
            }
        }
    }
    // 2. Otherwise resolve canonical artist from broad search (e.g. "лил пип" -> "Lil Peep").
    if !used_direct_p0 {
        if let Some(ref bp0) = broad_p0 {
            if let Some((dom_name, dom_id)) = detect_dominant_artist(bp0, clean, 12, false) {
                canonical = dom_name;
                artist_id = dom_id;
            }
        }
    }

    let canonical_q = format!("artist:\"{}\"", canonical.replace('"', ""));
    let canonical_lc = canonical.to_lowercase();

    let avatar_fut = async {
        match artist_id.as_deref() {
            Some(id) => fetch_artist_embed_avatar(id).await,
            None => None,
        }
    };

    let catalog_fut = async {
        if used_direct_p0 {
            let mut all = Vec::new();
            let mut seen = HashSet::new();
            let p0_has_more = scoped_p0
                .as_ref()
                .is_some_and(|p| p.next_offset.is_some() && !p.tracks.is_empty());
            if let Some(ref p0) = scoped_p0 {
                for t in &p0.tracks {
                    if seen.insert(t.external_id.clone()) {
                        all.push(t.clone());
                    }
                }
            }
            if p0_has_more && !is_rate_limited() {
                if let Ok(extra) =
                    fetch_gql_polite_pages(&mut tok, &canonical_q, 100, MAX_ARTIST_EXTRA_PAGES).await
                {
                    for t in extra {
                        if seen.insert(t.external_id.clone()) {
                            all.push(t);
                        }
                    }
                }
            }
            all
        } else if is_rate_limited() {
            Vec::new()
        } else {
            fetch_gql_polite_pages(&mut tok, &canonical_q, 0, MAX_ARTIST_EXTRA_PAGES)
                .await
                .unwrap_or_default()
        }
    };

    let (embed_avatar, catalog_tracks) = tokio::join!(avatar_fut, catalog_fut);

    let mut exact = Vec::new();
    let mut partial = Vec::new();
    let mut seen = HashSet::new();

    // Prioritize top hits from broad search first (popularity order), then full artist catalog.
    let broad_iter = broad_p0
        .map(|p| p.tracks)
        .unwrap_or_default()
        .into_iter();
    for t in broad_iter.chain(catalog_tracks) {
        if !seen.insert(t.external_id.clone()) {
            continue;
        }
        if artist_matches_exact(t.artist.as_deref(), &canonical_lc) {
            exact.push(t);
        } else {
            partial.push(t);
        }
    }

    let tracks = if !exact.is_empty() { exact } else { partial };
    if tracks.is_empty() {
        return Err(ProviderError::NotFound(format!(
            "Spotify: артист «{clean}» не найден"
        )));
    }

    let avatar_url = embed_avatar.or_else(|| tracks.iter().find_map(|t| t.thumbnail_url.clone()));
    let profile = ArtistProfile {
        name: canonical.clone(),
        avatar_url,
        subtitle: None,
        tracks,
    };
    artist_cache_put(ckey, profile.clone());
    let canon_key = cache_key(&canonical);
    if canon_key != cache_key(clean) {
        artist_cache_put(canon_key, profile.clone());
    }
    Ok(profile)
}

enum GqlError {
    Unauthorized,
    Other(ProviderError),
}

struct GqlPage {
    tracks: Vec<SearchCandidate>,
    next_offset: Option<u32>,
    artist_ids: Vec<(String, String)>,
}

async fn search_gql_page(
    tok: &str,
    query: &str,
    offset: u32,
    limit: u32,
) -> Result<GqlPage, GqlError> {
    if offset + limit > 1000 {
        return Ok(GqlPage {
            tracks: Vec::new(),
            next_offset: None,
            artist_ids: Vec::new(),
        });
    }
    let body = serde_json::json!({
        "variables": {
            "searchTerm": query,
            "offset": offset,
            "limit": limit,
            "includePreReleases": true,
            "numberOfTopResults": 20,
            "includeAudiobooks": false,
            "includeAuthors": false
        },
        "operationName": "searchTracks",
        "extensions": {
            "persistedQuery": {
                "version": 1,
                "sha256Hash": SEARCH_TRACKS_HASH
            }
        }
    });
    let resp = CLIENT
        .post(GQL_ENDPOINT)
        .bearer_auth(tok)
        .header("Accept-Language", "ru-RU,ru;q=0.9,en;q=0.8")
        .header("app-platform", "WebPlayer")
        .header("Origin", "https://open.spotify.com")
        .header("Referer", "https://open.spotify.com/")
        .json(&body)
        .send()
        .await
        .map_err(|e| GqlError::Other(net(e)))?;
    let status = resp.status();
    if status.as_u16() == 401 {
        return Err(GqlError::Unauthorized);
    }
    if let Some(err) = classify_http_status(status.as_u16()) {
        return Err(GqlError::Other(err));
    }
    if !status.is_success() {
        return Err(GqlError::Other(ProviderError::Network(format!(
            "Spotify GQL {status}"
        ))));
    }
    let v: Value = read_json_limited(resp, MAX_SPOTIFY_BODY_BYTES)
        .await
        .map_err(GqlError::Other)?;
    if v.get("data").is_none() || v.get("data").is_some_and(Value::is_null) {
        if offset > 0 {
            return Ok(GqlPage {
                tracks: Vec::new(),
                next_offset: None,
                artist_ids: Vec::new(),
            });
        }
        return Err(GqlError::Other(ProviderError::Network(
            "Spotify GQL: пустой ответ".to_string(),
        )));
    }
    Ok(parse_gql_page(&v))
}

async fn search_rest(tok: &str, query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let resp = CLIENT
        .get("https://api.spotify.com/v1/search")
        .query(&[("q", query), ("type", "track"), ("limit", "50")])
        .header("Accept-Language", "ru-RU,ru;q=0.9,en;q=0.8")
        .bearer_auth(tok)
        .send()
        .await
        .map_err(net)?;
    let status = resp.status();
    if let Some(err) = classify_http_status(status.as_u16()) {
        return Err(err);
    }
    if !status.is_success() {
        return Err(ProviderError::Network(format!(
            "Spotify API {}: {}",
            status,
            query
        )));
    }
    let v: Value = read_json_limited(resp, MAX_SPOTIFY_BODY_BYTES).await?;
    let items = v
        .pointer("/tracks/items")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mut out = Vec::new();
    for it in &items {
        let Some(id) = it.get("id").and_then(Value::as_str) else {
            continue;
        };
        let Some(title) = it.get("name").and_then(Value::as_str) else {
            continue;
        };
        let artist = it
            .get("artists")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.get("name").and_then(Value::as_str))
                    .collect::<Vec<_>>()
                    .join(", ")
            })
            .filter(|s| !s.is_empty());
        let duration_sec = it
            .get("duration_ms")
            .and_then(Value::as_u64)
            .map(|ms| ms as f64 / 1000.0);
        let thumbnail_url = it
            .pointer("/album/images")
            .and_then(Value::as_array)
            .and_then(|arr| best_cover_url(arr));
        out.push(SearchCandidate {
            external_id: id.to_string(),
            provider_id: "spotify".to_string(),
            title: title.to_string(),
            artist,
            duration_sec,
            channel_or_uploader: None,
            is_live: false,
            thumbnail_url,
            bitrate_kbps: None,
            codec: None,
            description: None,
        });
    }
    Ok(out)
}

/// Rewrites `i.scdn.co/image/...` (which is TLS-blocked/throttled on many Russian ISPs)
/// to Spotify's official Akamai image CDN mirror `image-cdn-ak.spotifycdn.com/image/...`.
pub fn normalize_cover_url(url: &str) -> String {
    if let Some(rest) = url.strip_prefix("https://i.scdn.co/image/") {
        return format!("https://image-cdn-ak.spotifycdn.com/image/{rest}");
    }
    url.to_string()
}

/// Picks the highest-resolution cover image (typically 640×640 instead of 64×64 or 300×300)
/// and rewrites `i.scdn.co` to the fast, globally reachable `image-cdn-ak.spotifycdn.com` host.
fn best_cover_url(sources: &[Value]) -> Option<String> {
    sources
        .iter()
        .filter_map(|s| {
            let url = s.get("url").and_then(Value::as_str)?;
            if !is_spotify_cdn_url(url) {
                return None;
            }
            let w = s.get("width").and_then(Value::as_u64).unwrap_or(0);
            Some((w, url))
        })
        .max_by_key(|(w, _)| *w)
        .map(|(_, url)| normalize_cover_url(url))
        .filter(|u| is_spotify_cdn_url(u))
}

fn parse_gql_page(v: &Value) -> GqlPage {
    let next_offset = v
        .pointer("/data/searchV2/tracksV2/pagingInfo/nextOffset")
        .and_then(Value::as_u64)
        .map(|n| n as u32);
    let Some(items) = v
        .pointer("/data/searchV2/tracksV2/items")
        .and_then(Value::as_array)
    else {
        return GqlPage {
            tracks: Vec::new(),
            next_offset: None,
            artist_ids: Vec::new(),
        };
    };
    let mut out = Vec::with_capacity(items.len());
    let mut artist_ids: Vec<(String, String)> = Vec::new();
    let mut seen_artist_ids: HashSet<String> = HashSet::new();
    for item in items {
        let Some(track) = item.pointer("/item/data") else {
            continue;
        };
        let Some(id) = track.get("id").and_then(Value::as_str) else {
            continue;
        };
        let Some(title) = track.get("name").and_then(Value::as_str) else {
            continue;
        };
        let artist = track
            .get("artists")
            .and_then(Value::as_object)
            .and_then(|a| a.get("items"))
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|x| {
                        let name = x.pointer("/profile/name").and_then(Value::as_str)?;
                        if let Some(aid) = x
                            .get("uri")
                            .and_then(Value::as_str)
                            .and_then(|u| u.strip_prefix("spotify:artist:"))
                        {
                            if seen_artist_ids.insert(aid.to_string()) {
                                artist_ids.push((name.to_string(), aid.to_string()));
                            }
                        }
                        Some(name)
                    })
                    .collect::<Vec<_>>()
                    .join(", ")
            })
            .filter(|s| !s.is_empty());
        let duration_sec = track
            .pointer("/duration/totalMilliseconds")
            .and_then(Value::as_u64)
            .map(|ms| ms as f64 / 1000.0);
        let thumbnail_url = track
            .pointer("/albumOfTrack/coverArt/sources")
            .and_then(Value::as_array)
            .and_then(|arr| best_cover_url(arr));
        out.push(SearchCandidate {
            external_id: id.to_string(),
            provider_id: "spotify".to_string(),
            title: title.to_string(),
            artist,
            duration_sec,
            channel_or_uploader: None,
            is_live: false,
            thumbnail_url,
            bitrate_kbps: None,
            codec: None,
            description: None,
        });
    }
    GqlPage {
        tracks: out,
        next_offset,
        artist_ids,
    }
}

#[cfg(test)]
fn parse_gql_tracks(v: &Value) -> Vec<SearchCandidate> {
    parse_gql_page(v).tracks
}

/// Fetches `(title, artist, duration_sec)` from a track's public embed page when
/// a caller holds only the 22-char Spotify track id (e.g. cold playback / link).
pub async fn track_meta(id: &str) -> Option<(String, String, f64)> {
    if !id_ok(id) {
        return None;
    }
    let url = format!("https://open.spotify.com/embed/track/{id}");
    let resp = CLIENT
        .get(&url)
        .header("Referer", "https://open.spotify.com/")
        .header("Accept-Language", "ru-RU,ru;q=0.9,en;q=0.8")
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let html = read_text_limited(resp, MAX_SPOTIFY_BODY_BYTES).await.ok()?;
    parse_embed_track_meta(&html)
}

fn parse_embed_track_meta(html: &str) -> Option<(String, String, f64)> {
    let v = next_data(html)?;
    let ent = v.pointer("/props/pageProps/state/data/entity")?;
    let title = ent
        .get("name")
        .or_else(|| ent.get("title"))
        .and_then(Value::as_str)?
        .trim()
        .to_string();
    if title.is_empty() {
        return None;
    }
    let artist = ent
        .get("artists")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|x| x.get("name").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join(", ")
        })
        .filter(|s| !s.is_empty())
        .or_else(|| {
            ent.get("subtitle")
                .and_then(Value::as_str)
                .map(str::trim)
                .map(str::to_string)
        })
        .unwrap_or_default();
    let dur = ent
        .get("duration")
        .and_then(Value::as_f64)
        .map(|ms| ms / 1000.0)
        .unwrap_or(0.0);
    Some((title, artist, dur))
}

/// The 30-second preview from the keyless embed page — `(url, hls = false)`.
/// Not used for full playback (the player substitutes a full copy instead).
pub async fn stream_source(id: &str) -> Result<(String, bool), ProviderError> {
    if !id_ok(id) {
        return Err(ProviderError::NotFound(format!("bad spotify id: {id}")));
    }
    let url = format!("https://open.spotify.com/embed/track/{id}");
    let resp = CLIENT
        .get(&url)
        .header("Referer", "https://open.spotify.com/")
        .send()
        .await
        .map_err(net)?;
    let status = resp.status().as_u16();
    let html = read_text_limited(resp, MAX_SPOTIFY_BODY_BYTES).await?;
    if status == 404 {
        return Err(ProviderError::NotFound(
            "трек не найден на Spotify".to_string(),
        ));
    }
    match embed_preview_url(&html) {
        Some(u) => Ok((u, false)),
        None => Err(ProviderError::NotFound(
            "у трека нет 30-сек превью — ищем полную копию на других площадках".to_string(),
        )),
    }
}

/// Spotify track ids are 22-char base62 tokens (same alphabet as YouTube's).
pub fn id_ok(id: &str) -> bool {
    !id.is_empty() && id.len() <= 40 && id.chars().all(|c| c.is_ascii_alphanumeric())
}

fn next_data(html: &str) -> Option<Value> {
    let marker = html.find("__NEXT_DATA__")?;
    let open = html[marker..].find('>')? + marker + 1;
    let close = html[open..].find("</script>")? + open;
    serde_json::from_str(html[open..close].trim()).ok()
}

/// Anonymous session token and its remaining lifetime from the embed page.
fn embed_session(html: &str) -> Option<(String, Duration)> {
    let v = next_data(html)?;
    let session = v.pointer("/props/pageProps/state/settings/session")?;
    let token = session.get("accessToken")?.as_str()?.to_string();
    let expires = session.get("accessTokenExpirationTimestampMs")?.as_u64()?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_millis() as u64;
    let ttl_ms = expires.saturating_sub(now).saturating_sub(120_000);
    Some((token, clamp_token_ttl(Duration::from_millis(ttl_ms))))
}

/// Pulls `audioPreview.url` out of the embed page's `__NEXT_DATA__` JSON,
/// falling back to a direct string scan when the JSON shape differs.
fn embed_preview_url(html: &str) -> Option<String> {
    if let Some(u) = preview_from_next_data(html) {
        return Some(u);
    }
    preview_from_scan(html)
}

fn preview_from_next_data(html: &str) -> Option<String> {
    next_data(html)?
        .pointer("/props/pageProps/state/data/entity/audioPreview/url")
        .and_then(Value::as_str)
        .filter(|u| is_spotify_cdn_url(u))
        .map(str::to_string)
}

fn preview_from_scan(html: &str) -> Option<String> {
    let key = "\"audioPreview\":{\"url\":\"";
    let i = html.find(key)? + key.len();
    let j = html[i..].find('"')? + i;
    let u = &html[i..j];
    is_spotify_cdn_url(u).then(|| u.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_preview_from_next_data() {
        let html = r#"<script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"audioPreview":{"url":"https://p.scdn.co/mp3-preview/abc123"}}}}}}}</script>"#;
        assert_eq!(
            embed_preview_url(html).as_deref(),
            Some("https://p.scdn.co/mp3-preview/abc123")
        );
    }

    #[test]
    fn parses_preview_via_string_fallback() {
        let html = r#"garbage "audioPreview":{"url":"https://p.scdn.co/mp3-preview/xyz789"} more"#;
        assert_eq!(
            embed_preview_url(html).as_deref(),
            Some("https://p.scdn.co/mp3-preview/xyz789")
        );
    }

    #[test]
    fn no_preview_returns_none() {
        assert_eq!(embed_preview_url("<html>no preview here</html>"), None);
    }

    #[test]
    fn parses_gql_track_search_and_picks_highest_resolution_cover() {
        let v = serde_json::json!({
            "data": {"searchV2": {"tracksV2": {"items": [{
                "item": {"data": {
                    "id": "4jvjzW7Hm0yK4LvvE0Paz9",
                    "name": "Falling Down - Bonus Track",
                    "artists": {"items": [{"profile": {"name": "Lil Peep"}}, {"profile": {"name": "XXXTENTACION"}}]},
                    "duration": {"totalMilliseconds": 196400},
                    "albumOfTrack": {"coverArt": {"sources": [
                        {"url": "https://i.scdn.co/image/small64", "width": 64},
                        {"url": "https://i.scdn.co/image/large640", "width": 640},
                        {"url": "https://i.scdn.co/image/med300", "width": 300}
                    ]}}
                }}
            }]}}
        }});
        let list = parse_gql_tracks(&v);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].external_id, "4jvjzW7Hm0yK4LvvE0Paz9");
        assert_eq!(list[0].title, "Falling Down - Bonus Track");
        assert_eq!(list[0].artist.as_deref(), Some("Lil Peep, XXXTENTACION"));
        assert_eq!(list[0].duration_sec, Some(196.4));
        assert_eq!(
            list[0].thumbnail_url.as_deref(),
            Some("https://image-cdn-ak.spotifycdn.com/image/large640")
        );
    }

    #[test]
    fn parses_embed_track_meta_for_cold_substitution() {
        let html = r#"<script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"name":"Bohemian Rhapsody","artists":[{"name":"Queen"}],"duration":354947}}}}}}</script>"#;
        let (title, artist, dur) = parse_embed_track_meta(html).expect("meta");
        assert_eq!(title, "Bohemian Rhapsody");
        assert_eq!(artist, "Queen");
        assert!((dur - 354.947).abs() < 0.01);
    }

    #[test]
    fn id_guard_accepts_base62_and_rejects_junk() {
        assert!(id_ok("11dFghVXANMlKmJXsNCbNl"));
        assert!(id_ok("0KZi2EIPlUGzm75Mcp9MGo"));
        assert!(!id_ok(""));
        assert!(!id_ok("../../etc/passwd"));
        assert!(!id_ok("has space"));
        assert!(!id_ok(&"x".repeat(41)));
    }

    #[test]
    fn exact_artist_matcher_excludes_lookalikes() {
        assert!(artist_matches_exact(Some("Lil Peep"), "lil peep"));
        assert!(artist_matches_exact(
            Some("Lil Peep, XXXTENTACION"),
            "lil peep"
        ));
        assert!(artist_matches_exact(
            Some("rainy bear, Lil Peep"),
            "lil peep"
        ));
        assert!(!artist_matches_exact(Some("Lil Peepo"), "lil peep"));
        assert!(!artist_matches_exact(Some("Lil Bo Peep"), "lil peep"));
        assert!(!artist_matches_exact(Some("Lil Javi Peep"), "lil peep"));
    }

    #[test]
    fn dominant_artist_detects_cyrillic_artist_and_skips_song_queries() {
        let make_track = |id: usize, title: &str, artist: &str| SearchCandidate {
            external_id: format!("id{id}"),
            provider_id: "spotify".into(),
            title: title.into(),
            artist: Some(artist.into()),
            duration_sec: Some(180.0),
            channel_or_uploader: None,
            is_live: false,
            thumbnail_url: None,
            bitrate_kbps: None,
            codec: None,
            description: None,
        };
        let peep_page = GqlPage {
            tracks: (0..25)
                .map(|i| make_track(i, &format!("Track {i}"), "Lil Peep, Lil Tracy"))
                .collect(),
            next_offset: Some(100),
            artist_ids: vec![("Lil Peep".into(), "2kCcBybjl3SAtIcwdWpUe3".into())],
        };
        let detected = detect_dominant_artist(&peep_page, "лил пип", 16, true);
        assert_eq!(
            detected,
            Some(("Lil Peep".into(), Some("2kCcBybjl3SAtIcwdWpUe3".into())))
        );

        let kino_song_page = GqlPage {
            tracks: (0..25)
                .map(|i| {
                    make_track(
                        i,
                        if i == 0 { "Группа крови" } else { "Звезда" },
                        "Кино",
                    )
                })
                .collect(),
            next_offset: Some(100),
            artist_ids: vec![("Кино".into(), "2jkl2xJVm71azWAgZKyf42".into())],
        };
        // Song query must NOT trigger full artist expansion.
        assert_eq!(
            detect_dominant_artist(&kino_song_page, "Кино Группа крови", 16, true),
            None
        );
        // Pure artist query MUST trigger full artist expansion.
        assert_eq!(
            detect_dominant_artist(&kino_song_page, "Кино", 16, true),
            Some(("Кино".into(), Some("2jkl2xJVm71azWAgZKyf42".into())))
        );
    }

    static BREAKER_TEST_LOCK: LazyLock<StdMutex<()>> = LazyLock::new(|| StdMutex::new(()));

    #[test]
    fn classifies_429_and_403_451_and_trips_circuit_breaker() {
        let _guard = BREAKER_TEST_LOCK.lock().unwrap_or_else(|p| p.into_inner());
        note_success();
        assert!(!is_circuit_open());
        assert!(!is_rate_limited());

        let err403 = classify_http_status(403).expect("403 classified");
        assert!(err403
            .to_string()
            .contains("Spotify: недоступен из вашей сети (геоблок/VPN)"));
        let err451 = classify_http_status(451).expect("451 classified");
        assert!(err451
            .to_string()
            .contains("Spotify: недоступен из вашей сети (геоблок/VPN)"));
        assert!(classify_http_status(200).is_none());
        assert!(classify_http_status(500).is_none());

        let err429 = classify_http_status(429).expect("429 classified");
        assert!(err429
            .to_string()
            .contains("Spotify: слишком много запросов (429)"));
        assert!(is_circuit_open());
        assert!(is_rate_limited());

        // Reset shared circuit breaker state after test.
        note_success();
        assert!(!is_circuit_open());
        assert!(!is_rate_limited());
    }

    #[test]
    fn polite_followup_page_only_runs_when_page0_is_full_and_has_next() {
        assert!(!should_fetch_followup_page(44, Some(50)));
        assert!(!should_fetch_followup_page(50, None));
        assert!(should_fetch_followup_page(45, Some(50)));
        assert!(should_fetch_followup_page(50, Some(50)));
    }

    #[test]
    fn circuit_breaker_resets_consec_fails_on_expiry() {
        let _guard = BREAKER_TEST_LOCK.lock().unwrap_or_else(|p| p.into_inner());
        note_success();
        note_network_failure();
        note_network_failure();
        assert!(is_circuit_open());
        assert!(CONSEC_NET_FAILS.load(AtomicOrdering::Relaxed) >= 2);
        // Simulate cooldown expiry: next `is_circuit_open()` must clear SKIP_UNTIL and reset fails to 0.
        *SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) =
            Some(Instant::now() - Duration::from_secs(1));
        assert!(!is_circuit_open());
        assert_eq!(CONSEC_NET_FAILS.load(AtomicOrdering::Relaxed), 0);
        // One subsequent failure must NOT immediately re-trip the breaker.
        note_network_failure();
        assert!(!is_circuit_open());
        note_success();
    }

    #[test]
    fn token_ttl_overflow_clamped_and_untrusted_urls_rejected() {
        let slot: StdMutex<Option<CachedToken>> = StdMutex::new(None);
        // u64::MAX duration must NOT panic on Instant::now() + ttl.
        put_cached_token(&slot, "tok".to_string(), Duration::from_secs(u64::MAX));
        assert_eq!(get_cached_token(&slot).as_deref(), Some("tok"));

        // Embed session with u64::MAX expiration timestamp clamps safely.
        let html = format!(
            r#"<script id="__NEXT_DATA__" type="application/json">{{"props":{{"pageProps":{{"state":{{"settings":{{"session":{{"accessToken":"abc","accessTokenExpirationTimestampMs":{}}}}}}}}}}}}}</script>"#,
            u64::MAX
        );
        let (tok, ttl) = embed_session(&html).expect("session");
        assert_eq!(tok, "abc");
        assert!(ttl <= Duration::from_secs(MAX_TOKEN_TTL_SECS));

        // Preview/cover URLs pinned to Spotify CDN hosts only.
        assert!(is_spotify_cdn_url("https://p.scdn.co/mp3-preview/abc"));
        assert!(is_spotify_cdn_url("https://image-cdn-ak.spotifycdn.com/image/xyz"));
        assert!(!is_spotify_cdn_url("https://127.0.0.1/mp3-preview/abc"));
        assert!(!is_spotify_cdn_url("https://evil.example/cover.jpg"));
        assert!(!is_spotify_cdn_url("http://p.scdn.co/mp3-preview/abc"));
        assert!(!is_spotify_cdn_url("https://p.scdn.co:8443/mp3-preview/abc"));

        let evil_preview = r#"<script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"audioPreview":{"url":"https://127.0.0.1/ssrf"}}}}}}}</script>"#;
        assert_eq!(embed_preview_url(evil_preview), None);
    }

    /// Network stress test:
    /// `cargo test --manifest-path P:\crates\provider-spotify\Cargo.toml live_spotify_30_queries -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn live_spotify_30_queries() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let queries = [
            "loser tame impala",
            "Tame Impala",
            "Скриптонит Цепи",
            "OG Buda Пассивка",
            "Lil Peep",
            "$uicideboy$ Antarctica",
            "Кино Группа крови",
            "MORGENSHTERN",
            "ЛСП Монетка",
            "Miyagi Captain",
            "Twenty One Pilots Stressed Out",
            "Radiohead Creep",
            "Linkin Park Numb",
            "Три дня дождя Отпускай",
            "Pharaoh Black Siemens",
            "zhanulka кискис",
            "Daft Punk Instant Crush",
            "Arctic Monkeys 505",
            "The Weeknd Blinding Lights",
            "Macan ASPHALT 8",
            "Баста Сансара",
            "Nirvana Lithium",
            "Juice WRLD Lucid Dreams",
            "Travis Scott 90210",
            "Playboi Carti Sky",
            "Kendrick Lamar HUMBLE",
            "Billie Eilish bad guy",
            "Eminem Lose Yourself",
            "Kanye West Flashing Lights",
            "Король и Шут Лесник",
        ];
        assert_eq!(queries.len(), 30);

        rt.block_on(async {
            note_success();
            let t_all = Instant::now();
            let mut hits = 0usize;
            let mut err_429 = 0usize;
            let mut failed: Vec<String> = Vec::new();
            for (idx, q) in queries.iter().enumerate() {
                if idx > 0 {
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
                let t0 = Instant::now();
                match search_tracks(q).await {
                    Ok(list) if !list.is_empty() => {
                        hits += 1;
                        let top = &list[0];
                        println!(
                            "SPOTIFY [{:02}/30] OK   ({:3} hits, {:4}ms) {:?} -> {} — {}",
                            idx + 1,
                            list.len(),
                            t0.elapsed().as_millis(),
                            q,
                            top.artist.as_deref().unwrap_or("?"),
                            top.title
                        );
                    }
                    Ok(_) => {
                        println!(
                            "SPOTIFY [{:02}/30] ZERO ({:4}ms) {:?}",
                            idx + 1,
                            t0.elapsed().as_millis(),
                            q
                        );
                        failed.push(format!("{q} (0 hits)"));
                    }
                    Err(e) => {
                        let msg = e.to_string();
                        if msg.contains("429") {
                            err_429 += 1;
                        }
                        println!(
                            "SPOTIFY [{:02}/30] ERR  ({:4}ms) {:?} -> {msg}",
                            idx + 1,
                            t0.elapsed().as_millis(),
                            q
                        );
                        failed.push(format!("{q} ({msg})"));
                    }
                }
            }
            println!(
                "=== SPOTIFY SUMMARY: {hits}/30 hits, {err_429} x 429, elapsed {:.1}s ===",
                t_all.elapsed().as_secs_f64()
            );
            assert_eq!(err_429, 0, "got {err_429} HTTP 429 rate limits! Failed: {failed:?}");
            assert_eq!(hits, 30, "only {hits}/30 Spotify queries succeeded! Failed: {failed:?}");
        });
    }
}
