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
use std::sync::{LazyLock, Mutex as StdMutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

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

static CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(3))
        .timeout(Duration::from_secs(10))
        .pool_idle_timeout(Duration::from_secs(90))
        .tcp_nodelay(true)
        .user_agent(UA)
        .build()
        .unwrap_or_default()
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

fn net(e: impl std::fmt::Display) -> ProviderError {
    ProviderError::Network(format!("Spotify: {e}"))
}

fn note_success() {
    CONSEC_NET_FAILS.store(0, AtomicOrdering::Relaxed);
    *SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) = None;
}

fn note_network_failure() {
    let fails = CONSEC_NET_FAILS.fetch_add(1, AtomicOrdering::Relaxed) + 1;
    if fails >= 2 {
        *SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) =
            Some(Instant::now() + CIRCUIT_BREAK_FOR);
    }
}

fn is_circuit_open() -> bool {
    let mut g = SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner());
    match *g {
        Some(until) if Instant::now() < until => true,
        Some(_) => {
            *g = None;
            false
        }
        None => false,
    }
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

fn put_cached_token(slot: &StdMutex<Option<CachedToken>>, value: String, ttl: Duration) {
    if let Ok(mut g) = slot.lock() {
        *g = Some(CachedToken {
            value,
            expires_at: Instant::now() + ttl,
        });
    }
}

fn invalidate_token(slot: &StdMutex<Option<CachedToken>>) {
    if let Ok(mut g) = slot.lock() {
        *g = None;
    }
}

/// Anonymous token from a public embed page. No login, API key, or Premium needed.
async fn fetch_anonymous_token() -> Option<(String, Duration)> {
    let url = format!("https://open.spotify.com/embed/track/{EMBED_TRACK}");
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
    embed_session(&resp.text().await.ok()?)
}

async fn anonymous_token(force_refresh: bool) -> Option<String> {
    if !force_refresh {
        if let Some(tok) = get_cached_token(&ANON_TOKEN) {
            return Some(tok);
        }
    } else {
        invalidate_token(&ANON_TOKEN);
    }
    let (tok, ttl) = fetch_anonymous_token().await?;
    let safe_ttl = ttl.max(Duration::from_secs(60));
    put_cached_token(&ANON_TOKEN, tok.clone(), safe_ttl);
    Some(tok)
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
    let v: Value = resp.json().await.ok()?;
    let tok = v.get("access_token")?.as_str()?.to_string();
    let ttl = Duration::from_secs(
        v.get("expires_in")
            .and_then(Value::as_u64)
            .unwrap_or(3600)
            .saturating_sub(120)
            .max(60),
    );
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
/// fetches up to 300 tracks in parallel (`limit = 100` × 3 pages) and, when the query
/// targets an artist (including Cyrillic transliterations like `"лил пип"` → `"Lil Peep"`),
/// expands with the artist's full Spotify catalog (up to Spotify's 1000-track GQL cap).
pub async fn search_tracks(query: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
    let key = cache_key(query);
    if key.is_empty() {
        return Ok(Vec::new());
    }
    if let Some(hit) = cache_get(&key) {
        return Ok(hit);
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

async fn fetch_gql_pages_range(
    tok: &str,
    query: &str,
    offsets: &[u32],
) -> Result<Vec<GqlPage>, GqlError> {
    let mut handles = Vec::with_capacity(offsets.len());
    for &off in offsets {
        let tok_c = tok.to_string();
        let q_c = query.to_string();
        handles.push(tokio::spawn(async move {
            search_gql_page(&tok_c, &q_c, off, 100).await
        }));
    }
    let mut pages = Vec::with_capacity(offsets.len());
    let mut first_err: Option<GqlError> = None;
    for (idx, h) in handles.into_iter().enumerate() {
        match h.await {
            Ok(Ok(p)) => pages.push(p),
            Ok(Err(GqlError::Unauthorized)) => return Err(GqlError::Unauthorized),
            Ok(Err(e)) => {
                if idx == 0 {
                    first_err = Some(e);
                }
            }
            Err(_) => {}
        }
    }
    if pages.is_empty() {
        if let Some(e) = first_err {
            return Err(e);
        }
    }
    Ok(pages)
}

/// Fetches up to 10 pages (`limit = 100`, max 1000 items — Spotify's GQL ceiling)
/// in at most 2 polite parallel waves of 5 requests, stopping early once Spotify
/// reports no `nextOffset`.
async fn fetch_gql_all_pages(tok: &str, query: &str) -> Result<Vec<SearchCandidate>, GqlError> {
    let wave1 = fetch_gql_pages_range(tok, query, &[0, 100, 200, 300, 400]).await?;
    let need_wave2 = wave1
        .last()
        .is_some_and(|p| p.next_offset.is_some() && !p.tracks.is_empty());
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for page in wave1 {
        for t in page.tracks {
            if seen.insert(t.external_id.clone()) {
                out.push(t);
            }
        }
    }
    if need_wave2 {
        if let Ok(wave2) = fetch_gql_pages_range(tok, query, &[500, 600, 700, 800, 900]).await {
            for page in wave2 {
                for t in page.tracks {
                    if seen.insert(t.external_id.clone()) {
                        out.push(t);
                    }
                }
            }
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
        let Some(tok) = anonymous_token(attempt > 0).await else {
            gql_err = Some(ProviderError::Network(
                "Spotify: не удалось получить анонимный токен из embed".to_string(),
            ));
            break;
        };
        let res: Result<Vec<SearchCandidate>, GqlError> = if full_catalog {
            match fetch_gql_pages_range(&tok, query, &[0, 100, 200]).await {
                Ok(wave1) => {
                    let dominant = wave1
                        .first()
                        .and_then(|p0| detect_dominant_artist(p0, query, 16, true));
                    let mut wave1_tracks = Vec::new();
                    let mut seen_w1 = HashSet::new();
                    for page in wave1 {
                        for t in page.tracks {
                            if seen_w1.insert(t.external_id.clone()) {
                                wave1_tracks.push(t);
                            }
                        }
                    }
                    if let Some((canonical, _)) = dominant {
                        let artist_q = format!("artist:\"{}\"", canonical.replace('"', ""));
                        let canonical_lc = canonical.to_lowercase();
                        let extra = fetch_gql_all_pages(&tok, &artist_q).await.unwrap_or_default();
                        let mut merged = Vec::with_capacity(wave1_tracks.len() + extra.len());
                        let mut seen = HashSet::new();
                        // 1. Top hits by the exact artist in Spotify's primary search order.
                        for t in &wave1_tracks {
                            if artist_matches_exact(t.artist.as_deref(), &canonical_lc)
                                && seen.insert(t.external_id.clone())
                            {
                                merged.push(t.clone());
                            }
                        }
                        // 2. Complete artist catalog from `artist:"<canonical>"` (up to 1000).
                        for t in extra {
                            if artist_matches_exact(t.artist.as_deref(), &canonical_lc)
                                && seen.insert(t.external_id.clone())
                            {
                                merged.push(t);
                            }
                        }
                        // 3. Remaining non-artist hits (remixes, covers, tributes, related).
                        for t in wave1_tracks {
                            if seen.insert(t.external_id.clone()) {
                                merged.push(t);
                            }
                        }
                        Ok(merged)
                    } else {
                        Ok(wave1_tracks)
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
    let resp = tokio::time::timeout(
        Duration::from_secs(3),
        CLIENT
            .get(&url)
            .header("Referer", "https://open.spotify.com/")
            .send(),
    )
    .await
    .ok()?
    .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let html = resp.text().await.ok()?;
    let v = next_data(&html)?;
    let images = v
        .pointer("/props/pageProps/state/data/entity/visualIdentity/image")
        .and_then(Value::as_array)?;
    images
        .iter()
        .filter_map(|s| {
            let u = s.get("url").and_then(Value::as_str)?;
            let w = s.get("maxWidth").and_then(Value::as_u64).unwrap_or(0);
            Some((w, u))
        })
        .max_by_key(|(w, _)| *w)
        .map(|(_, u)| normalize_cover_url(u))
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

    let tok = anonymous_token(false).await.ok_or_else(|| {
        ProviderError::Network("Spotify: не удалось получить анонимный токен".to_string())
    })?;

    let direct_q = format!("artist:\"{}\"", clean.replace('"', ""));
    let (scoped_p0, broad_p0) = tokio::join!(
        search_gql_page(&tok, &direct_q, 0, 100),
        search_gql_page(&tok, clean, 0, 100),
    );
    let scoped_p0 = scoped_p0.ok();
    let broad_p0 = broad_p0.ok();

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
            if p0_has_more {
                if let Ok(w1) =
                    fetch_gql_pages_range(&tok, &canonical_q, &[100, 200, 300, 400]).await
                {
                    let need_w2 = w1
                        .last()
                        .is_some_and(|p| p.next_offset.is_some() && !p.tracks.is_empty());
                    for p in w1 {
                        for t in p.tracks {
                            if seen.insert(t.external_id.clone()) {
                                all.push(t);
                            }
                        }
                    }
                    if need_w2 {
                        if let Ok(w2) = fetch_gql_pages_range(
                            &tok,
                            &canonical_q,
                            &[500, 600, 700, 800, 900],
                        )
                        .await
                        {
                            for p in w2 {
                                for t in p.tracks {
                                    if seen.insert(t.external_id.clone()) {
                                        all.push(t);
                                    }
                                }
                            }
                        }
                    }
                }
            }
            all
        } else {
            fetch_gql_all_pages(&tok, &canonical_q)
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
    if !status.is_success() {
        return Err(GqlError::Other(ProviderError::Network(format!(
            "Spotify GQL {status}"
        ))));
    }
    let v: Value = resp.json().await.map_err(|e| GqlError::Other(net(e)))?;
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
    if !resp.status().is_success() {
        return Err(ProviderError::Network(format!(
            "Spotify API {}: {}",
            resp.status(),
            query
        )));
    }
    let v: Value = resp.json().await.map_err(net)?;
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
            let w = s.get("width").and_then(Value::as_u64).unwrap_or(0);
            Some((w, url))
        })
        .max_by_key(|(w, _)| *w)
        .map(|(_, url)| normalize_cover_url(url))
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
    let html = resp.text().await.ok()?;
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
    let html = resp.text().await.map_err(net)?;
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
    let ttl = expires.saturating_sub(now).saturating_sub(120_000);
    Some((token, Duration::from_millis(ttl)))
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
        .map(str::to_string)
}

fn preview_from_scan(html: &str) -> Option<String> {
    let key = "\"audioPreview\":{\"url\":\"";
    let i = html.find(key)? + key.len();
    let j = html[i..].find('"')? + i;
    let u = &html[i..j];
    u.starts_with("https://").then(|| u.to_string())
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
}
