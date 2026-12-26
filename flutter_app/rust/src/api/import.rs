//! Moving in from other services: a link to a playlist / album / likes on YouTube
//! (Music), SoundCloud, Spotify, Apple Music, VK Music or Yandex Music → its name and tracks.
//!
//! YouTube and SoundCloud tracks are playable as they are. Spotify, Apple Music, VK
//! and Yandex only give "artist — title" lists; the app then matches each line with
//! [`import_match`] (YouTube Music first, SoundCloud second) and shows progress.
//!
//! Links come from users, so only fixed API hosts of the services are requested and
//! only ids parsed from the link go into those requests.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering as AtomicOrdering};
use std::sync::{LazyLock, Mutex as StdMutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use super::core::{
    flush_subst_cache, host_is, https_host, is_safe_redirect_url, is_valid_spotify_id,
    make_spotify_track, on_local, remember_substitution, to_track, SafePublicDnsResolver, Track,
    RT,
};

const LIMIT: usize = 1000;
const MAX_IMPORT_BODY_BYTES: usize = 10 * 1024 * 1024;
const MAX_CSV_INPUT_BYTES: usize = 8 * 1024 * 1024;
const MAX_CSV_RECORDS: usize = LIMIT + 500;

fn build_scoped_import_client(allowed_domains: &'static [&'static str]) -> reqwest::Client {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(15))
        .dns_resolver(std::sync::Arc::new(SafePublicDnsResolver))
        .redirect(reqwest::redirect::Policy::custom(move |attempt| {
            if attempt.previous().len() >= 5 {
                return attempt.error("too many redirects");
            }
            let u = attempt.url();
            if !is_safe_redirect_url(u) {
                return attempt.error("blocked import redirect target");
            }
            let host_ok = u
                .host_str()
                .is_some_and(|h| allowed_domains.iter().any(|d| host_is(h, d)));
            if !host_ok {
                return attempt.error("blocked cross-service import redirect");
            }
            attempt.follow()
        }))
        .build()
        .expect("scoped import http client")
}

static SPOTIFY_IMPORT_HTTP: LazyLock<reqwest::Client> =
    LazyLock::new(|| build_scoped_import_client(&["spotify.com", "scdn.co", "spotifycdn.com"]));
static YANDEX_IMPORT_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    build_scoped_import_client(&["yandex.ru", "yandex.net", "yandex.com", "yandex.by", "yandex.kz"])
});
static VK_IMPORT_HTTP: LazyLock<reqwest::Client> =
    LazyLock::new(|| build_scoped_import_client(&["vk.com", "vk.ru", "vk.me", "userapi.com"]));
static APPLE_IMPORT_HTTP: LazyLock<reqwest::Client> =
    LazyLock::new(|| build_scoped_import_client(&["apple.com", "mzstatic.com"]));

async fn read_bytes_bounded(mut resp: reqwest::Response, max_bytes: usize) -> anyhow::Result<Vec<u8>> {
    if resp.content_length().is_some_and(|n| n > max_bytes as u64) {
        anyhow::bail!("Ответ сервиса слишком большой");
    }
    let mut out = Vec::new();
    while let Some(chunk) = resp.chunk().await? {
        if out.len().saturating_add(chunk.len()) > max_bytes {
            anyhow::bail!("Ответ сервиса слишком большой");
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

async fn read_text_bounded(resp: reqwest::Response, max_bytes: usize) -> anyhow::Result<String> {
    let bytes = read_bytes_bounded(resp, max_bytes).await?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

static NO_REDIRECT_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .dns_resolver(std::sync::Arc::new(SafePublicDnsResolver))
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(12))
        .build()
        .expect("no-redirect http client")
});

/// Lightweight per-run circuit breaker: if YouTube Music is blocked/throttled
/// on the user's network (e.g. Russia without VPN/Zapret), switch straight to
/// SoundCloud instead of hanging on every single track.
/// Only triggered by consecutive network/search errors (NOT stream resolve failures).
static YT_CONSEC_FAILS: AtomicU32 = AtomicU32::new(0);
static YT_SKIP_UNTIL: LazyLock<StdMutex<Option<Instant>>> = LazyLock::new(|| StdMutex::new(None));

/// Atomic round-robin index so consecutive tracks alternate primary provider
/// (even: YouTube -> SoundCloud, odd: SoundCloud -> YouTube), halving burst load.
static RR_IDX: AtomicUsize = AtomicUsize::new(0);

const PACE_BASE_MS: u64 = 350;
const PACE_BACKOFF_MS: u64 = 1500;

struct ProviderPacer {
    next_at: Instant,
    interval: Duration,
}

impl ProviderPacer {
    fn new() -> Self {
        Self {
            next_at: Instant::now(),
            interval: Duration::from_millis(PACE_BASE_MS),
        }
    }

    fn reserve_wait(&mut self, now: Instant) -> Duration {
        let target = if self.next_at > now { self.next_at } else { now };
        self.next_at = target + self.interval;
        target.saturating_duration_since(now)
    }

    fn note_ok(&mut self) {
        self.interval = Duration::from_millis(PACE_BASE_MS);
    }

    fn note_err(&mut self, now: Instant) {
        let backoff = Duration::from_millis(PACE_BACKOFF_MS);
        self.interval = backoff;
        let floor = now + backoff;
        if self.next_at < floor {
            self.next_at = floor;
        }
    }

    fn reset(&mut self) {
        self.interval = Duration::from_millis(PACE_BASE_MS);
        self.next_at = Instant::now();
    }
}

static NEXT_YT_AT: LazyLock<StdMutex<ProviderPacer>> = LazyLock::new(|| StdMutex::new(ProviderPacer::new()));
static NEXT_SC_AT: LazyLock<StdMutex<ProviderPacer>> = LazyLock::new(|| StdMutex::new(ProviderPacer::new()));
static NEXT_BC_AT: LazyLock<StdMutex<ProviderPacer>> = LazyLock::new(|| StdMutex::new(ProviderPacer::new()));
static NEXT_EXT_AT: LazyLock<StdMutex<ProviderPacer>> = LazyLock::new(|| StdMutex::new(ProviderPacer::new()));

fn pacer_for(source: &str) -> &'static StdMutex<ProviderPacer> {
    match source {
        "youtube" | "youtube_us" | "youtube_videos" => &NEXT_YT_AT,
        "bandcamp" => &NEXT_BC_AT,
        "external" => &NEXT_EXT_AT,
        _ => &NEXT_SC_AT,
    }
}

async fn pace_provider(source: &str) {
    let wait = {
        let mut g = pacer_for(source).lock().unwrap_or_else(|p| p.into_inner());
        g.reserve_wait(Instant::now())
    };
    if !wait.is_zero() {
        tokio::time::sleep(wait).await;
    }
}

fn note_provider_ok(source: &str) {
    pacer_for(source).lock().unwrap_or_else(|p| p.into_inner()).note_ok();
}

fn note_provider_err(source: &str) {
    pacer_for(source)
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .note_err(Instant::now());
}

/// Per-run Spotify catalog circuit breaker for plain-text imports on the Spotify tab:
/// any 429/403/timeout/network failure immediately disables further Spotify identity
/// lookups for the remainder of the import run so transfer speed stays unaffected.
static SP_SKIP_IN_IMPORT: AtomicBool = AtomicBool::new(false);
static NEXT_SP_AT: LazyLock<StdMutex<Instant>> = LazyLock::new(|| StdMutex::new(Instant::now()));
const SP_IMPORT_PACE_MS: u64 = 650;

fn reset_sp_import_circuit() {
    SP_SKIP_IN_IMPORT.store(false, AtomicOrdering::SeqCst);
    *NEXT_SP_AT.lock().unwrap_or_else(|p| p.into_inner()) = Instant::now();
}

fn next_provider_order(idx: usize) -> [&'static str; 2] {
    if idx % 2 == 0 {
        ["youtube", "soundcloud"]
    } else {
        ["soundcloud", "youtube"]
    }
}

fn provider_order_for(preferred: Option<&str>, rr_idx: usize) -> [&'static str; 2] {
    match preferred {
        Some("youtube") => ["youtube", "soundcloud"],
        Some("soundcloud") => ["soundcloud", "youtube"],
        _ => next_provider_order(rr_idx),
    }
}

fn reset_yt_circuit() {
    YT_CONSEC_FAILS.store(0, AtomicOrdering::Relaxed);
    *YT_SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) = None;
    for src in ["youtube", "soundcloud", "bandcamp", "external"] {
        pacer_for(src).lock().unwrap_or_else(|p| p.into_inner()).reset();
    }
}

fn yt_is_skipped() -> bool {
    let mut g = YT_SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner());
    match *g {
        Some(until) if Instant::now() < until => true,
        Some(_) => {
            *g = None;
            false
        }
        None => false,
    }
}

fn note_yt_success() {
    YT_CONSEC_FAILS.store(0, AtomicOrdering::Relaxed);
}

fn note_yt_failure() {
    let fails = YT_CONSEC_FAILS.fetch_add(1, AtomicOrdering::Relaxed) + 1;
    if fails >= 4 {
        *YT_SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) =
            Some(Instant::now() + Duration::from_secs(45));
    }
}

#[derive(Debug, Clone)]
pub struct ImportItem {
    pub title: String,
    pub artist: String,
    pub duration_sec: f64,
    /// Already playable (YouTube / SoundCloud); None = match it with `import_match`.
    pub track: Option<Track>,
}

#[derive(Debug, Clone)]
pub struct ImportList {
    /// youtube | soundcloud | spotify | apple | yandex | vk | text
    pub service: String,
    pub name: String,
    pub items: Vec<ImportItem>,
}

fn playable(t: Track) -> ImportItem {
    ImportItem { title: t.title.clone(), artist: t.artist.clone(), duration_sec: t.duration_sec, track: Some(t) }
}

fn trim_url_token(mut url: String) -> String {
    let scheme_skip = if url.starts_with("https://") {
        8
    } else if url.starts_with("http://") {
        7
    } else {
        0
    };
    if scheme_skip > 0 && url.len() > scheme_skip {
        let rest = &url[scheme_skip..];
        if let Some(dup) = rest.find("https://").or_else(|| rest.find("http://")) {
            url.truncate(scheme_skip + dup);
        }
    }
    while url.ends_with(['.', ',', ';', ')', ']', '>', '"', '\'', '»']) {
        url.pop();
    }
    url
}

/// The first link in a shared text ("Послушай … https://…"), or a bare
/// supported domain ("vk.com/music/playlist/…").
fn first_url(text: &str) -> Option<String> {
    let cleaned: String = text
        .chars()
        .filter(|c| !matches!(*c, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}' | '\u{2060}'))
        .collect();
    if let Some(uri_start) = cleaned.find("spotify:") {
        let mut raw: String = cleaned[uri_start..].chars().take_while(|c| !c.is_whitespace()).collect();
        if raw.len() > 8 {
            if let Some(dup) = raw[8..].find("spotify:") {
                raw.truncate(8 + dup);
            }
        }
        let parts: Vec<&str> = raw.split(':').collect();
        if let ["spotify", kind, id] = parts.as_slice() {
            if matches!(*kind, "playlist" | "album" | "track") && id_ok(id) {
                return Some(format!("https://open.spotify.com/{kind}/{id}"));
            }
        }
    }
    if let Some(i) = cleaned.find("https://").or_else(|| cleaned.find("http://")) {
        let raw: String = cleaned[i..].chars().take_while(|c| !c.is_whitespace()).collect();
        let url = trim_url_token(raw);
        return Some(url.replacen("http://", "https://", 1));
    }
    // Support pasting bare links without scheme (e.g. "vk.com/music/playlist/...").
    // Use `.to_ascii_lowercase()` so UTF-8 byte offsets stay 1:1 with `cleaned`
    // (`.to_lowercase()` expands characters like 'İ' from 2 to 3 bytes and panics on slice).
    let lower = cleaned.to_ascii_lowercase();
    for prefix in [
        "www.vk.com/",
        "vk.com/",
        "m.vk.com/",
        "www.vk.ru/",
        "vk.ru/",
        "m.vk.ru/",
        "music.vk.com/",
        "vk.cc/",
        "music.yandex.ru/",
        "music.yandex.com/",
        "music.yandex.by/",
        "music.yandex.kz/",
        "open.spotify.com/",
        "play.spotify.com/",
        "spotify.link/",
        "spoti.fi/",
        "spotify.app.link/",
        "spotify.onelink.me/",
        "music.apple.com/",
        "geo.music.apple.com/",
        "embed.music.apple.com/",
        "itunes.apple.com/",
        "music.youtube.com/",
        "www.youtube.com/",
        "m.youtube.com/",
        "youtube.com/",
        "youtu.be/",
        "www.soundcloud.com/",
        "on.soundcloud.com/",
        "soundcloud.com/",
    ] {
        if let Some(i) = lower.find(prefix) {
            if i == 0 || cleaned[..i].chars().last().is_some_and(|c| c.is_whitespace() || matches!(c, '(' | '[' | '"' | '\'' | '«')) {
                let raw: String = cleaned[i..].chars().take_while(|c| !c.is_whitespace()).collect();
                let mut url = trim_url_token(raw);
                let url_lower = url.to_ascii_lowercase();
                if url_lower.len() > prefix.len() {
                    if let Some(dup) = url_lower[prefix.len()..].find(prefix) {
                        url.truncate(prefix.len() + dup);
                    }
                }
                return Some(format!("https://{url}"));
            }
        }
    }
    None
}

fn query_param(url: &str, key: &str) -> Option<String> {
    let q = url.split_once('?')?.1.split('#').next()?;
    q.split('&').find_map(|kv| kv.split_once('=').filter(|(k, _)| *k == key).map(|(_, v)| v.to_string()))
}

/// Path segments after the host, without query/fragment.
fn segments(url: &str) -> Vec<String> {
    let rest = url.strip_prefix("https://").unwrap_or(url);
    let path = rest.split_once('/').map(|(_, p)| p).unwrap_or("");
    path.split(['?', '#']).next().unwrap_or("").split('/').filter(|s| !s.is_empty()).map(str::to_string).collect()
}

fn id_ok(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 100
        && s != "."
        && s != ".."
        && !s.contains("..")
        && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.')
}

/// Reads a playlist (or album / likes) from a link, or parses an Exportify CSV /
/// plain-text tracklist ("Artist — Title" per line).
pub async fn import_fetch(link: String) -> anyhow::Result<ImportList> {
    // Detect Exportify CSV BEFORE `first_url` so CSVs containing Spotify track URLs
    // (`https://open.spotify.com/track/...` or `spotify:track:...`) are parsed as a full
    // tracklist rather than treated as a single URL.
    if let Some(csv_list) = parse_exportify_csv(&link) {
        return Ok(csv_list);
    }
    let Some(url) = first_url(&link) else {
        if let Some(list) = parse_text_tracklist(&link) {
            return Ok(list);
        }
        anyhow::bail!("Вставь ссылку на плейлист или список треков (Исполнитель — Название)");
    };
    let host = https_host(&url).ok_or_else(|| anyhow::anyhow!("Не похоже на ссылку"))?;
    let seg = segments(&url);

    if host_is(&host, "youtube.com") || host == "youtu.be" {
        let id = query_param(&url, "list").filter(|l| id_ok(l)).ok_or_else(|| anyhow::anyhow!("Нужна ссылка на плейлист (с list=…)"))?;
        let (name, list) = RT.spawn(async move { polyhrome_provider_youtube::playlist(&id, LIMIT).await }).await??;
        return Ok(ImportList {
            service: "youtube".into(),
            name: if name.is_empty() { "YouTube".into() } else { name },
            items: list.into_iter().map(to_track).map(playable).collect(),
        });
    }
    if host_is(&host, "soundcloud.com") {
        // on.soundcloud.com short links redirect to the real page; SoundCloud's own
        // resolver takes the canonical soundcloud.com URL.
        let canonical = if host == "on.soundcloud.com" { follow_redirect(&url).await? } else { url.clone() };
        anyhow::ensure!(
            https_host(&canonical).is_some_and(|h| {
                matches!(h.as_str(), "soundcloud.com" | "m.soundcloud.com" | "www.soundcloud.com")
            }),
            "Не получилось открыть ссылку SoundCloud"
        );
        let canonical = canonical
            .replacen("://m.soundcloud.com", "://soundcloud.com", 1)
            .replacen("://www.soundcloud.com", "://soundcloud.com", 1);
        let (name, list) = RT.spawn(async move { polyhrome_provider_soundcloud::collection(&canonical, LIMIT).await }).await??;
        anyhow::ensure!(!list.is_empty(), "В этой ссылке нет треков");
        return Ok(ImportList {
            service: "soundcloud".into(),
            name: if name.is_empty() { "SoundCloud".into() } else { name },
            // DRM-only label tracks can't play from SoundCloud: they get matched elsewhere.
            items: list
                .into_iter()
                .map(|(c, ok)| {
                    let t = to_track(c);
                    if ok {
                        playable(t)
                    } else {
                        ImportItem { title: t.title, artist: t.artist, duration_sec: t.duration_sec, track: None }
                    }
                })
                .collect(),
        });
    }
    if is_spotify_redirect_host(&host) {
        let canonical = if host == "open.spotify.com" || host == "play.spotify.com" {
            url.clone()
        } else {
            follow_spotify_redirects(&url).await?
        };
        let c_host = https_host(&canonical).unwrap_or_default();
        anyhow::ensure!(
            c_host == "open.spotify.com" || c_host == "play.spotify.com",
            "Не получилось открыть короткую ссылку Spotify"
        );
        let c_seg = segments(&canonical);
        let (kind, id) = parse_spotify_target(&c_seg)
            .ok_or_else(|| anyhow::anyhow!("Нужна ссылка на плейлист или альбом Spotify"))?;
        return RT.spawn(spotify(kind, id)).await?;
    }
    if host_is(&host, "music.yandex.ru")
        || host_is(&host, "music.yandex.com")
        || host_is(&host, "music.yandex.by")
        || host_is(&host, "music.yandex.kz")
        || ((host_is(&host, "yandex.ru") || host_is(&host, "yandex.com"))
            && seg.first().map(String::as_str) == Some("music"))
    {
        let ya_seg = if seg.first().map(String::as_str) == Some("music") {
            seg[1..].to_vec()
        } else {
            seg
        };
        return RT.spawn(yandex(ya_seg)).await?;
    }
    if is_vk_host(&host) || host == "vk.cc" {
        let canonical = if host == "vk.cc" {
            follow_vk_redirects(&url).await?
        } else {
            url.clone()
        };
        let c_host = https_host(&canonical).unwrap_or_default();
        anyhow::ensure!(
            is_vk_host(&c_host),
            "Не получилось открыть короткую ссылку VK"
        );
        let target = parse_vk_target(&canonical).ok_or_else(|| {
            anyhow::anyhow!(
                "Нужна ссылка на плейлист, альбом или открытые аудиозаписи VK (vk.com/music/playlist/… или vk.com/audios…)"
            )
        })?;
        return RT.spawn(vk_fetch(target)).await?;
    }
    if host_is(&host, "music.apple.com") || host_is(&host, "itunes.apple.com") {
        if seg.iter().any(|s| s == "library") {
            anyhow::bail!(
                "Это приватная ссылка на медиатеку Apple Music — поделись публичной ссылкой на плейлист"
            );
        }
        let target = parse_apple_target(&url).ok_or_else(|| {
            anyhow::anyhow!(
                "Нужна ссылка на плейлист, альбом или трек Apple Music (music.apple.com/…)"
            )
        })?;
        return RT.spawn(apple_fetch(target)).await?;
    }
    anyhow::bail!("Поддерживаются VK Музыка, Яндекс Музыка, Spotify, Apple Music, YouTube и SoundCloud")
}

fn is_soundcloud_redirect_host(host: &str) -> bool {
    matches!(
        host,
        "on.soundcloud.com" | "soundcloud.com" | "m.soundcloud.com" | "www.soundcloud.com"
    )
}

/// Resolves a `Location` header (relative or absolute) against `base_url` via `Url::join`,
/// safely upgrading cleartext `http://` (default port 80 only) to `https://`, and validates
/// the resulting hop against the service's strict host allowlist.
fn resolve_redirect_location(
    base_url: &str,
    loc: &str,
    allowed: fn(&str) -> bool,
    err_msg: &str,
) -> anyhow::Result<String> {
    let loc = loc.trim();
    if loc.is_empty() || loc.len() > 2048 || loc.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        anyhow::bail!("{err_msg}");
    }
    let base = reqwest::Url::parse(base_url).map_err(|_| anyhow::anyhow!("{err_msg}"))?;
    let mut joined = base.join(loc).map_err(|_| anyhow::anyhow!("{err_msg}"))?;
    match joined.scheme() {
        "https" => {}
        "http" => {
            if joined.port().is_some_and(|p| p != 80) {
                anyhow::bail!("{err_msg}");
            }
            let _ = joined.set_port(None);
            let _ = joined.set_scheme("https");
        }
        _ => anyhow::bail!("{err_msg}"),
    }
    if !joined.username().is_empty() || joined.password().is_some() || joined.port().is_some() {
        anyhow::bail!("{err_msg}");
    }
    let next = joined.to_string();
    validate_redirect_hop(&next, allowed, err_msg)?;
    Ok(next)
}

/// Short-link redirect resolution for SoundCloud (`on.soundcloud.com`), without fetching
/// the final target page.
async fn follow_redirect(url: &str) -> anyhow::Result<String> {
    let err_msg = "Недопустимый хост перенаправления SoundCloud";
    let mut cur = url.to_string();
    for _ in 0..4 {
        let host = validate_redirect_hop(&cur, is_soundcloud_redirect_host, err_msg)?;
        if matches!(host.as_str(), "soundcloud.com" | "m.soundcloud.com" | "www.soundcloud.com") {
            return Ok(cur.split('?').next().unwrap_or(&cur).to_string());
        }
        let r = NO_REDIRECT_HTTP.get(&cur).send().await?;
        let Some(loc) = r.headers().get("location").and_then(|v| v.to_str().ok()) else {
            break;
        };
        cur = resolve_redirect_location(&cur, loc, is_soundcloud_redirect_host, err_msg)?;
    }
    Ok(cur.split('?').next().unwrap_or(&cur).to_string())
}

fn is_spotify_redirect_host(host: &str) -> bool {
    matches!(
        host,
        "open.spotify.com"
            | "play.spotify.com"
            | "spotify.link"
            | "spoti.fi"
            | "spotify.app.link"
            | "spotify.onelink.me"
            | "spotify.com"
            | "www.spotify.com"
    )
}

fn validate_redirect_hop(url: &str, allowed: fn(&str) -> bool, err_msg: &str) -> anyhow::Result<String> {
    if url.len() > 2048 || url.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        anyhow::bail!("{err_msg}");
    }
    let Some(host) = https_host(url) else {
        anyhow::bail!("{err_msg}");
    };
    if !allowed(&host) {
        anyhow::bail!("{err_msg}");
    }
    let Ok(parsed) = reqwest::Url::parse(url) else {
        anyhow::bail!("{err_msg}");
    };
    if parsed.scheme() != "https"
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.port().is_some()
    {
        anyhow::bail!("{err_msg}");
    }
    let p_host = parsed.host_str().unwrap_or("").trim_end_matches('.').to_ascii_lowercase();
    if p_host != host {
        anyhow::bail!("{err_msg}");
    }
    Ok(host)
}

fn parse_spotify_target(seg: &[String]) -> Option<(String, String)> {
    let s: Vec<&str> = seg
        .iter()
        .map(String::as_str)
        .filter(|p| !p.starts_with("intl-") && *p != "embed" && *p != "embed-legacy")
        .collect();
    match s.as_slice() {
        [k, id, ..] if matches!(*k, "playlist" | "album" | "track") && id_ok(id) => {
            Some(((*k).to_string(), (*id).to_string()))
        }
        ["user", _, k, id, ..] if matches!(*k, "playlist" | "album" | "track") && id_ok(id) => {
            Some(((*k).to_string(), (*id).to_string()))
        }
        _ => None,
    }
}

async fn follow_spotify_redirects(url: &str) -> anyhow::Result<String> {
    let err_msg = "Не получилось открыть короткую ссылку Spotify";
    let mut cur = url.to_string();
    for _ in 0..4 {
        let host = validate_redirect_hop(&cur, is_spotify_redirect_host, err_msg)?;
        if host == "open.spotify.com" || host == "play.spotify.com" {
            return Ok(cur);
        }
        let r = NO_REDIRECT_HTTP
            .get(&cur)
            .header(
                reqwest::header::USER_AGENT,
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            )
            .send()
            .await?;
        let Some(loc) = r.headers().get("location").and_then(|v| v.to_str().ok()) else {
            break;
        };
        cur = resolve_redirect_location(&cur, loc, is_spotify_redirect_host, err_msg)?;
    }
    Ok(cur)
}

fn find_spotify_entity<'a>(node: &'a Value, depth: usize) -> Option<&'a Value> {
    if depth > 14 {
        return None;
    }
    match node {
        Value::Object(m) => {
            if let Some(ent) = m.get("entity").filter(|v| v.is_object()) {
                if ent.get("trackList").is_some() || ent.get("name").is_some() || ent.get("title").is_some() {
                    return Some(ent);
                }
            }
            if m.get("trackList").and_then(Value::as_array).is_some() {
                return Some(node);
            }
            m.values().find_map(|v| find_spotify_entity(v, depth + 1))
        }
        Value::Array(a) => a.iter().find_map(|v| find_spotify_entity(v, depth + 1)),
        _ => None,
    }
}

fn extract_next_data_json(html: &str) -> Option<Value> {
    let start = html.find("id=\"__NEXT_DATA__\"").or_else(|| html.find("id='__NEXT_DATA__'"))?;
    let json_start = html[start..].find('>').map(|i| start + i + 1)?;
    let json_end = html[json_start..].find("</script>").map(|i| json_start + i)?;
    serde_json::from_str::<Value>(&html[json_start..json_end]).ok()
}

fn clean_spotify_text(s: &str) -> String {
    s.replace('\u{00a0}', " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn extract_spotify_track_id(node: &Value) -> Option<String> {
    if let Some(uri) = node
        .get("uri")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|u| !u.is_empty())
    {
        if let Some(id) = uri.strip_prefix("spotify:track:") {
            let id = id.split(['?', '#', ':', '/']).next().unwrap_or("");
            if is_valid_spotify_id(id) {
                return Some(id.to_string());
            }
        }
        if uri.starts_with("spotify:") {
            return None;
        }
    }
    if let Some(kind) = node.get("type").and_then(Value::as_str) {
        if !kind.eq_ignore_ascii_case("track") {
            return None;
        }
    }
    if let Some(id) = node.get("id").and_then(Value::as_str).map(str::trim) {
        if is_valid_spotify_id(id) {
            return Some(id.to_string());
        }
    }
    None
}

fn best_spotify_image(arr: &[Value]) -> Option<String> {
    arr.iter()
        .filter_map(|img| {
            let url = img.get("url").and_then(Value::as_str)?.trim();
            if url.is_empty() {
                return None;
            }
            let width = img
                .get("maxWidth")
                .or_else(|| img.get("width"))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            Some((width, url.to_string()))
        })
        .max_by_key(|(w, _)| *w)
        .map(|(_, url)| url)
}

fn extract_spotify_cover(node: &Value) -> Option<String> {
    let candidates = [
        node.pointer("/visualIdentity/image"),
        node.pointer("/coverArt/sources"),
        node.get("images"),
        node.pointer("/album/images"),
        node.pointer("/albumOfTrack/coverArt/sources"),
    ];
    for arr in candidates.into_iter().flatten().filter_map(Value::as_array) {
        if let Some(url) = best_spotify_image(arr) {
            return Some(url);
        }
    }
    None
}

fn parse_spotify_entity(entity: &Value) -> anyhow::Result<ImportList> {
    let name = entity
        .get("name")
        .or_else(|| entity.get("title"))
        .and_then(Value::as_str)
        .map(clean_spotify_text)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Spotify".to_string());
    let entity_type = entity.get("type").and_then(Value::as_str).unwrap_or("");
    let has_track_list = entity.get("trackList").and_then(Value::as_array).is_some();
    // Artwork from entity applies ONLY to albums and single tracks — NEVER stamp a playlist cover
    // onto individual playlist tracks (each track will inherit real HD cover during audio match).
    let entity_art = if entity_type.eq_ignore_ascii_case("album") || !has_track_list {
        extract_spotify_cover(entity)
    } else {
        None
    };

    let items: Vec<ImportItem> = match entity.get("trackList").and_then(Value::as_array) {
        Some(list) => list
            .iter()
            .filter_map(|t| {
                let raw_title = clean_spotify_text(
                    t.get("title")
                        .or_else(|| t.get("name"))
                        .and_then(Value::as_str)?,
                );
                if raw_title.is_empty() {
                    return None;
                }
                let title = match t
                    .get("version")
                    .or_else(|| t.get("contentVersion"))
                    .and_then(Value::as_str)
                    .map(clean_spotify_text)
                    .filter(|v| !v.is_empty())
                {
                    Some(ver) => append_version_if_missing(&raw_title, &ver),
                    None => raw_title,
                };
                let artist = t
                    .get("subtitle")
                    .and_then(Value::as_str)
                    .map(clean_spotify_text)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        t.get("artists").and_then(Value::as_array).map(|arr| {
                            arr.iter()
                                .filter_map(|a| a.get("name").and_then(Value::as_str))
                                .map(clean_spotify_text)
                                .filter(|s| !s.is_empty())
                                .collect::<Vec<_>>()
                                .join(", ")
                        })
                    })
                    .unwrap_or_default();
                let duration_sec = t
                    .get("duration")
                    .or_else(|| t.get("duration_ms"))
                    .and_then(Value::as_f64)
                    .unwrap_or(0.0)
                    / 1000.0;
                let art = extract_spotify_cover(t).or_else(|| entity_art.clone());
                let track = extract_spotify_track_id(t).map(|sp_id| {
                    make_spotify_track(sp_id, title.clone(), artist.clone(), art, duration_sec)
                });
                Some(ImportItem {
                    title,
                    artist,
                    duration_sec,
                    track,
                })
            })
            .collect(),
        None => {
            let title = match entity
                .get("version")
                .or_else(|| entity.get("contentVersion"))
                .and_then(Value::as_str)
                .map(clean_spotify_text)
                .filter(|v| !v.is_empty())
            {
                Some(ver) => append_version_if_missing(&name, &ver),
                None => name.clone(),
            };
            let artist = entity
                .get("artists")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|a| a.get("name").and_then(Value::as_str))
                        .map(clean_spotify_text)
                        .filter(|s| !s.is_empty())
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    entity
                        .get("subtitle")
                        .and_then(Value::as_str)
                        .map(clean_spotify_text)
                        .filter(|s| !s.is_empty())
                })
                .unwrap_or_default();
            let duration_sec = entity
                .get("duration")
                .or_else(|| entity.get("duration_ms"))
                .and_then(Value::as_f64)
                .unwrap_or(0.0)
                / 1000.0;
            let track = extract_spotify_track_id(entity).map(|sp_id| {
                make_spotify_track(sp_id, title.clone(), artist.clone(), entity_art.clone(), duration_sec)
            });
            vec![ImportItem {
                title,
                artist,
                duration_sec,
                track,
            }]
        }
    };
    anyhow::ensure!(!items.is_empty(), "В плейлисте нет доступных треков");
    Ok(ImportList { service: "spotify".into(), name, items })
}

const SP_GQL_ENDPOINT: &str = "https://api-partner.spotify.com/pathfinder/v2/query";
const SP_FETCH_PLAYLIST_HASH: &str =
    "bb67e0af06e8d6f52b531f97468ee4acd44cd0f82b988e15c2ea47b1148efc77";
const SP_GQL_PLAYLIST_PAGE_LIMIT: usize = 250;
const SP_GQL_PLAYLIST_MAX_PAGES: usize = 12;
const SP_EMBED_TRACK: &str = "11dFghVXANMlKmJXsNCbNl";
const SP_GQL_UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

struct SpCachedToken {
    value: String,
    expires_at: Instant,
}

static SP_ANON_TOKEN: LazyLock<StdMutex<Option<SpCachedToken>>> =
    LazyLock::new(|| StdMutex::new(None));
static SP_ANON_REFRESH: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));

/// Bounded in-memory cache mapping `(title_lower, artist_lower) -> album_name`
/// populated during Spotify playlist parsing so OSTs (`MiSide Soundtrack`) and
/// symbolic-artist tracks (`vidzombie`) retain album context during matching
/// without modifying any FRB public struct.
static IMPORT_ALBUM_HINTS: LazyLock<StdMutex<HashMap<(String, String), String>>> =
    LazyLock::new(|| StdMutex::new(HashMap::new()));

fn remember_import_album_hint(title: &str, artist: &str, album: &str) {
    let alb = album.trim();
    if alb.is_empty() || title.trim().is_empty() {
        return;
    }
    let key = (title.trim().to_lowercase(), artist.trim().to_lowercase());
    let mut g = IMPORT_ALBUM_HINTS.lock().unwrap_or_else(|p| p.into_inner());
    if g.len() >= 4096 {
        g.clear();
    }
    g.insert(key, alb.to_string());
}

fn get_import_album_hint(title: &str, artist: &str) -> Option<String> {
    let key = (title.trim().to_lowercase(), artist.trim().to_lowercase());
    IMPORT_ALBUM_HINTS
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(&key)
        .cloned()
}

fn sp_parse_embed_token(html: &str) -> Result<(String, Duration), String> {
    let data = extract_next_data_json(html)
        .ok_or_else(|| "Spotify: missing __NEXT_DATA__".to_string())?;
    let session = data
        .pointer("/props/pageProps/state/settings/session")
        .ok_or_else(|| "Spotify: embed session missing".to_string())?;
    let token = session
        .get("accessToken")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "Spotify: embed accessToken missing".to_string())?
        .to_string();
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let expires_ms = session
        .get("accessTokenExpirationTimestampMs")
        .and_then(Value::as_i64)
        .unwrap_or(now_ms + 30 * 60 * 1000);
    let ttl_secs = ((expires_ms - now_ms) / 1000).clamp(120, 3300) as u64;
    Ok((token, Duration::from_secs(ttl_secs)))
}

async fn sp_anon_token(force_refresh: bool) -> Result<String, String> {
    let seen_before = if !force_refresh {
        if let Some(tok) = SP_ANON_TOKEN
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
            .filter(|t| t.expires_at > Instant::now() + Duration::from_secs(30))
            .map(|t| t.value.clone())
        {
            return Ok(tok);
        }
        None
    } else {
        SP_ANON_TOKEN
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
            .map(|t| t.value.clone())
    };
    let _refresh = SP_ANON_REFRESH.lock().await;
    if let Some(tok) = SP_ANON_TOKEN
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .as_ref()
        .filter(|t| t.expires_at > Instant::now() + Duration::from_secs(30))
        .filter(|t| !force_refresh || seen_before.as_deref() != Some(t.value.as_str()))
        .map(|t| t.value.clone())
    {
        return Ok(tok);
    }
    if force_refresh {
        *SP_ANON_TOKEN.lock().unwrap_or_else(|p| p.into_inner()) = None;
    }
    let url = format!("https://open.spotify.com/embed/track/{SP_EMBED_TRACK}");
    let resp = SPOTIFY_IMPORT_HTTP
        .get(&url)
        .header(reqwest::header::USER_AGENT, SP_GQL_UA)
        .header(reqwest::header::ACCEPT, "text/html,application/xhtml+xml")
        .header(reqwest::header::ACCEPT_LANGUAGE, "en-US,en;q=0.9")
        .send()
        .await
        .map_err(|e| format!("Spotify embed: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("Spotify embed HTTP {}", resp.status()));
    }
    let html = read_text_bounded(resp, 4 * 1024 * 1024)
        .await
        .map_err(|e| format!("Spotify embed body: {e}"))?;
    let (token, ttl) = sp_parse_embed_token(&html)?;
    let safe_ttl = ttl.clamp(Duration::from_secs(60), Duration::from_secs(3600));
    let now = Instant::now();
    *SP_ANON_TOKEN.lock().unwrap_or_else(|p| p.into_inner()) = Some(SpCachedToken {
        value: token.clone(),
        expires_at: now.checked_add(safe_ttl).unwrap_or(now),
    });
    Ok(token)
}

fn decode_spotify_local_component(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                if let (Ok(hex_str), true) = (
                    std::str::from_utf8(&bytes[i + 1..i + 3]),
                    bytes[i + 1].is_ascii_hexdigit() && bytes[i + 2].is_ascii_hexdigit(),
                ) {
                    if let Ok(v) = u8::from_str_radix(hex_str, 16) {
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

/// Decodes `spotify:local:<artist>:<album>:<title>:<duration_sec>`.
fn parse_spotify_local_uri(uri: &str) -> Option<(String, String, String, f64)> {
    let rest = uri.strip_prefix("spotify:local:")?;
    let parts: Vec<&str> = rest.split(':').collect();
    if parts.len() < 4 {
        return None;
    }
    let artist = decode_spotify_local_component(parts[0]);
    let album = decode_spotify_local_component(parts[1]);
    let dur_str = parts.last().copied().unwrap_or("");
    let title_joined = parts[2..parts.len() - 1].join(":");
    let title = decode_spotify_local_component(&title_joined);
    let dur_sec = dur_str
        .trim()
        .parse::<f64>()
        .ok()
        .filter(|d| d.is_finite() && *d >= 0.0)
        .unwrap_or(0.0);
    Some((artist, album, title, dur_sec))
}

fn normalize_fullwidth_preserve_case(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        let cp = ch as u32;
        if (0xFF01..=0xFF5E).contains(&cp) {
            out.push(((cp - 0xFF01 + 0x21) as u8) as char);
        } else if ch == '\u{3000}' || ch == '\u{00a0}' {
            out.push(' ');
        } else {
            out.push(ch);
        }
    }
    out
}

fn is_pure_qualifier_side(s: &str) -> bool {
    let low = fold_diacritics_and_lower(s);
    let no_br = strip_brackets(&low);
    let toks = split_words_preserve_dot(&no_br);
    if toks.is_empty() {
        return true;
    }
    toks.iter().all(|w| {
        is_unambiguous_variant_or_noise_tok(w)
            || is_trailing_qualifier_tok(w)
            || matches!(
                w.as_str(),
                "speed" | "sped" | "up" | "down" | "slow" | "fast" | "and" | "plus" | "by"
            )
    })
}

fn clean_local_track_fields(
    raw_title: &str,
    raw_artist: &str,
    raw_album: &str,
) -> (String, String, String) {
    let mut artist = clean_spotify_text(&normalize_fullwidth_preserve_case(raw_artist));
    let album = clean_spotify_text(&normalize_fullwidth_preserve_case(raw_album));
    let mut title = normalize_fullwidth_preserve_case(raw_title);

    let low_t = title.trim().to_ascii_lowercase();
    for ext in [".mp3", ".m4a", ".wav", ".flac", ".ogg", ".opus"] {
        if low_t.ends_with(ext) && title.trim().len() > ext.len() {
            let trimmed_len = title.trim().len() - ext.len();
            title = title.trim()[..trimmed_len].to_string();
            break;
        }
    }

    for pat in ["(klickaud)", "[klickaud]", "_klickaud", " klickaud", "klickaud"] {
        loop {
            let low_cur = title.to_ascii_lowercase();
            let Some(pos) = low_cur.find(pat) else { break };
            let end = pos + pat.len();
            let prev_ok = pos == 0 || !title.as_bytes()[pos - 1].is_ascii_alphanumeric();
            let next_ok = end == title.len() || !title.as_bytes()[end].is_ascii_alphanumeric();
            if prev_ok && next_ok {
                let mut rebuilt = String::with_capacity(title.len());
                rebuilt.push_str(&title[..pos]);
                rebuilt.push(' ');
                rebuilt.push_str(&title[end..]);
                title = rebuilt;
            } else {
                break;
            }
        }
    }

    title = clean_spotify_text(&title.replace('_', " "));

    let low_check = title.to_ascii_lowercase();
    if low_check.contains("slowed")
        || low_check.contains("reverb")
        || low_check.contains("sped up")
        || low_check.contains("speed up")
    {
        let has_latin = title.chars().any(|c| c.is_ascii_alphabetic());
        if has_latin {
            let mut toks: Vec<&str> = title.split_whitespace().collect();
            while toks.len() >= 3
                && toks.last().is_some_and(|w| {
                    !w.is_empty()
                        && w.chars().all(|c| {
                            ('\u{3040}'..='\u{30FF}').contains(&c)
                                || ('\u{4E00}'..='\u{9FFF}').contains(&c)
                                || ('\u{3400}'..='\u{4DBF}').contains(&c)
                        })
                })
            {
                toks.pop();
            }
            title = toks.join(" ");
        }
    }

    if let Some(pos) = title.to_ascii_lowercase().find("prod ") {
        if pos > 0 {
            let prev_ch = title[..pos].chars().last();
            if prev_ch.is_some_and(|c| c.is_alphabetic() && !c.is_ascii_uppercase()) {
                let mut detached = String::with_capacity(title.len() + 1);
                detached.push_str(&title[..pos]);
                detached.push(' ');
                detached.push_str(&title[pos..]);
                title = clean_spotify_text(&detached);
            }
        }
    }

    if artist.is_empty() {
        for sep in [" - ", " — ", " – "] {
            if let Some((left, right)) = title.split_once(sep) {
                let l = left.trim();
                let r = right.trim();
                if !l.is_empty() && !r.is_empty() && !is_pure_qualifier_side(r) {
                    artist = l.to_string();
                    title = r.to_string();
                    break;
                }
            }
        }
    }

    if !album.is_empty() {
        let alb_low = album.to_ascii_lowercase();
        let is_ost = alb_low.contains("soundtrack") || alb_low.contains("ost");
        if is_ost {
            let alb_core = strip_channel_suffixes(&album);
            let t_low = title.to_lowercase();
            let a_low = artist.to_lowercase();
            if !alb_core.is_empty() && !t_low.contains(&alb_core) && !a_low.contains(&alb_core) {
                artist = if artist.is_empty() {
                    album.clone()
                } else {
                    format!("{artist} ({album})")
                };
            }
        }
    }

    (title, artist, album)
}

fn parse_spotify_gql_playlist_item(raw: &Value) -> Option<ImportItem> {
    let data = raw
        .pointer("/itemV2/data")
        .or_else(|| raw.pointer("/item/data"))
        .or_else(|| raw.get("item"))?;
    let typename = data.get("__typename").and_then(Value::as_str).unwrap_or("");
    if typename.eq_ignore_ascii_case("LocalTrack") {
        let uri_parts = data
            .get("uri")
            .and_then(Value::as_str)
            .and_then(parse_spotify_local_uri);
        let raw_title = data
            .get("name")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string)
            .or_else(|| uri_parts.as_ref().map(|p| p.2.clone()))?;
        let raw_artist = data
            .get("artistName")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string)
            .or_else(|| uri_parts.as_ref().map(|p| p.0.clone()))
            .unwrap_or_default();
        let raw_album = data
            .get("albumName")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string)
            .or_else(|| uri_parts.as_ref().map(|p| p.1.clone()))
            .unwrap_or_default();
        let mut duration_sec = data
            .pointer("/localTrackDuration/totalMilliseconds")
            .or_else(|| data.pointer("/duration/totalMilliseconds"))
            .and_then(Value::as_f64)
            .unwrap_or(0.0)
            / 1000.0;
        if duration_sec <= 0.0 {
            if let Some(d) = uri_parts.as_ref().map(|p| p.3).filter(|d| *d > 0.0) {
                duration_sec = d;
            }
        }
        let (title, artist, album) = clean_local_track_fields(&raw_title, &raw_artist, &raw_album);
        if title.is_empty() {
            return None;
        }
        if !album.is_empty() {
            remember_import_album_hint(&title, &artist, &album);
        }
        return Some(ImportItem {
            title,
            artist,
            duration_sec,
            track: None,
        });
    }
    if !typename.is_empty()
        && !typename.eq_ignore_ascii_case("Track")
        && !typename.eq_ignore_ascii_case("RestrictedContent")
    {
        return None;
    }
    let title = clean_spotify_text(data.get("name").and_then(Value::as_str)?);
    if title.is_empty() {
        return None;
    }
    let artist = data
        .pointer("/artists/items")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|a| {
                    a.pointer("/profile/name")
                        .or_else(|| a.get("name"))
                        .and_then(Value::as_str)
                })
                .map(clean_spotify_text)
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(", ")
        })
        .unwrap_or_default();
    let album = data
        .pointer("/albumOfTrack/name")
        .and_then(Value::as_str)
        .map(clean_spotify_text)
        .unwrap_or_default();
    if !album.is_empty() {
        remember_import_album_hint(&title, &artist, &album);
    }
    let duration_sec = data
        .pointer("/trackDuration/totalMilliseconds")
        .or_else(|| data.pointer("/duration/totalMilliseconds"))
        .and_then(Value::as_f64)
        .unwrap_or(0.0)
        / 1000.0;
    let art = data
        .pointer("/albumOfTrack/coverArt/sources")
        .and_then(Value::as_array)
        .and_then(|arr| best_spotify_image(arr));
    let track = extract_spotify_track_id(data).map(|sp_id| {
        make_spotify_track(sp_id, title.clone(), artist.clone(), art, duration_sec)
    });
    Some(ImportItem {
        title,
        artist,
        duration_sec,
        track,
    })
}

fn parse_spotify_gql_playlist_page(
    body: &Value,
) -> Option<(Option<String>, usize, usize, Vec<ImportItem>)> {
    let pl = body.pointer("/data/playlistV2")?;
    let typename = pl.get("__typename").and_then(Value::as_str).unwrap_or("");
    if typename.eq_ignore_ascii_case("NotFound")
        || typename.eq_ignore_ascii_case("GenericError")
    {
        return None;
    }
    let content = pl.get("content")?;
    let raw_items = content.get("items").and_then(Value::as_array)?;
    let total_count = content
        .get("totalCount")
        .and_then(Value::as_u64)
        .map(|n| n as usize)
        .unwrap_or(raw_items.len());
    let name = pl
        .get("name")
        .and_then(Value::as_str)
        .map(clean_spotify_text)
        .filter(|s| !s.is_empty());
    let parsed = raw_items
        .iter()
        .filter_map(parse_spotify_gql_playlist_item)
        .collect();
    Some((name, total_count, raw_items.len(), parsed))
}

/// Fetches a public Spotify playlist via Pathfinder `fetchPlaylist` with full
/// pagination (bypasses the `/embed/playlist` 100-track cap so 200–1000+ track
/// playlists transfer intact in their original order directly on the client).
async fn spotify_playlist_gql(id: &str) -> anyhow::Result<Option<ImportList>> {
    let mut token = match sp_anon_token(false).await {
        Ok(t) => t,
        Err(_) => return Ok(None),
    };
    let uri = format!("spotify:playlist:{id}");
    let mut playlist_name: Option<String> = None;
    let mut items: Vec<ImportItem> = Vec::new();
    let mut offset: usize = 0;
    let mut total_count: usize = usize::MAX;
    let mut refreshed_token = false;

    for page in 0..SP_GQL_PLAYLIST_MAX_PAGES {
        if items.len() >= LIMIT || offset >= total_count {
            break;
        }
        if page > 0 {
            tokio::time::sleep(Duration::from_millis(120)).await;
        }
        let payload = json!({
            "variables": {
                "uri": uri,
                "offset": offset,
                "limit": SP_GQL_PLAYLIST_PAGE_LIMIT,
                "enableWatchFeedEntrypoint": false,
            },
            "operationName": "fetchPlaylist",
            "extensions": {
                "persistedQuery": {
                    "version": 1,
                    "sha256Hash": SP_FETCH_PLAYLIST_HASH,
                }
            }
        });

        let mut resp = match SPOTIFY_IMPORT_HTTP
            .post(SP_GQL_ENDPOINT)
            .header(reqwest::header::USER_AGENT, SP_GQL_UA)
            .header(reqwest::header::ACCEPT, "application/json")
            .header(reqwest::header::ORIGIN, "https://open.spotify.com")
            .header(reqwest::header::REFERER, "https://open.spotify.com/")
            .header("app-platform", "WebPlayer")
            .bearer_auth(&token)
            .json(&payload)
            .send()
            .await
        {
            Ok(r) => r,
            Err(_) => break,
        };

        if resp.status().as_u16() == 401 && !refreshed_token {
            refreshed_token = true;
            if let Ok(fresh) = sp_anon_token(true).await {
                token = fresh;
                resp = match SPOTIFY_IMPORT_HTTP
                    .post(SP_GQL_ENDPOINT)
                    .header(reqwest::header::USER_AGENT, SP_GQL_UA)
                    .header(reqwest::header::ACCEPT, "application/json")
                    .header(reqwest::header::ORIGIN, "https://open.spotify.com")
                    .header(reqwest::header::REFERER, "https://open.spotify.com/")
                    .header("app-platform", "WebPlayer")
                    .bearer_auth(&token)
                    .json(&payload)
                    .send()
                    .await
                {
                    Ok(r) => r,
                    Err(_) => break,
                };
            }
        }

        if !resp.status().is_success() {
            break;
        }
        let text = match read_text_bounded(resp, 8 * 1024 * 1024).await {
            Ok(t) => t,
            Err(_) => break,
        };
        let body: Value = match serde_json::from_str(&text) {
            Ok(v) => v,
            Err(_) => break,
        };
        let Some((name, page_total, raw_len, page_items)) = parse_spotify_gql_playlist_page(&body)
        else {
            break;
        };
        if playlist_name.is_none() {
            playlist_name = name;
        }
        if page_total > 0 {
            total_count = page_total;
        }
        items.extend(page_items);
        if raw_len == 0 {
            break;
        }
        offset = offset.saturating_add(raw_len);
    }

    if items.is_empty() {
        return Ok(None);
    }
    items.truncate(LIMIT);
    Ok(Some(ImportList {
        service: "spotify".into(),
        name: playlist_name.unwrap_or_else(|| "Spotify".to_string()),
        items,
    }))
}

/// Spotify without an API key: playlists use paginated Pathfinder GraphQL first
/// (handles 200–1000+ tracks without the 100-track embed cap), falling back to
/// the public embed page JSON for albums, single tracks, or GraphQL outages.
async fn spotify(kind: String, id: String) -> anyhow::Result<ImportList> {
    if kind == "playlist" {
        if let Ok(Some(list)) = spotify_playlist_gql(&id).await {
            return Ok(list);
        }
    }
    let attempts = [
        (
            format!("https://open.spotify.com/embed/{kind}/{id}"),
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        ),
        (
            format!("https://open.spotify.com/embed/{kind}/{id}?utm_source=generator"),
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
        ),
    ];

    let mut saw_rate_or_block = false;
    let mut saw_not_found = false;
    let mut last_err: Option<anyhow::Error> = None;

    for (idx, (url, ua)) in attempts.iter().enumerate() {
        if idx > 0 {
            tokio::time::sleep(std::time::Duration::from_millis(650)).await;
        }
        let resp = match SPOTIFY_IMPORT_HTTP
            .get(url)
            .header(reqwest::header::USER_AGENT, *ua)
            .header(reqwest::header::ACCEPT, "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8")
            .header(reqwest::header::ACCEPT_LANGUAGE, "en-US,en;q=0.9")
            .header(reqwest::header::REFERER, "https://open.spotify.com/")
            .send()
            .await
        {
            Ok(r) => r,
            Err(e) => {
                last_err = Some(e.into());
                continue;
            }
        };

        let status = resp.status().as_u16();
        let html = match read_text_bounded(resp, MAX_IMPORT_BODY_BYTES).await {
            Ok(t) => t,
            Err(e) => {
                last_err = Some(e);
                continue;
            }
        };

        if let Some(data) = extract_next_data_json(&html) {
            let entity = data
                .pointer("/props/pageProps/state/data/entity")
                .or_else(|| find_spotify_entity(&data, 0));
            if let Some(ent) = entity {
                if let Ok(list) = parse_spotify_entity(ent) {
                    return Ok(list);
                }
            }
            let page_status = data
                .pointer("/props/pageProps/statusCode")
                .or_else(|| data.pointer("/props/pageProps/state/data/status"))
                .and_then(Value::as_u64)
                .unwrap_or(status as u64);
            if matches!(page_status, 403 | 429 | 451 | 500..=599) || matches!(status, 403 | 429 | 451 | 500..=599) {
                saw_rate_or_block = true;
            } else if page_status == 404 || status == 404 {
                saw_not_found = true;
            }
        } else if matches!(status, 403 | 429 | 451 | 500..=599) {
            saw_rate_or_block = true;
        } else if status == 404 {
            saw_not_found = true;
        }
    }

    if saw_rate_or_block {
        anyhow::bail!("Spotify временно ограничил доступ с этой сети — попробуй ещё раз");
    }
    if saw_not_found {
        anyhow::bail!("Плейлист закрыт или не найден");
    }
    if let Some(e) = last_err {
        return Err(e);
    }
    anyhow::bail!("Плейлист закрыт или не найден")
}

fn parse_yandex_target(seg: &[String]) -> Option<(String, Option<(String, String)>)> {
    let s: Vec<&str> = seg
        .iter()
        .map(String::as_str)
        .filter(|p| !matches!(*p, "iframe" | "ru" | "en" | "kz" | "by"))
        .collect();
    match s.as_slice() {
        ["users", owner, "playlists" | "playlist", kind, ..] if id_ok(owner) && id_ok(kind) => Some((
            format!("https://api.music.yandex.net/users/{owner}/playlists/{kind}"),
            Some(((*owner).to_string(), (*kind).to_string())),
        )),
        ["playlists" | "playlist", uuid, ..] if id_ok(uuid) => {
            Some((format!("https://api.music.yandex.net/playlist/{uuid}"), None))
        }
        ["album" | "albums", _, "track" | "tracks", tid, ..] if id_ok(tid) => {
            Some((format!("https://api.music.yandex.net/tracks/{tid}"), None))
        }
        ["track" | "tracks", tid, ..] if id_ok(tid) => {
            Some((format!("https://api.music.yandex.net/tracks/{tid}"), None))
        }
        ["album" | "albums", id, ..] if id_ok(id) => {
            Some((format!("https://api.music.yandex.net/albums/{id}/with-tracks"), None))
        }
        _ => None,
    }
}

fn yandex_track_to_item(t: &Value) -> Option<ImportItem> {
    let t = t.get("track").unwrap_or(t);
    let raw_title = t.get("title")?.as_str()?.trim();
    if raw_title.is_empty() {
        return None;
    }
    let title = match t
        .get("version")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|v| !v.is_empty())
    {
        Some(ver) => append_version_if_missing(raw_title, ver),
        None => raw_title.to_string(),
    };
    Some(ImportItem {
        title,
        artist: t
            .get("artists")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(|x| x.get("name").and_then(Value::as_str)).collect::<Vec<_>>().join(", "))
            .unwrap_or_default(),
        duration_sec: t
            .get("durationMs")
            .and_then(Value::as_f64)
            .filter(|d| d.is_finite() && *d >= 0.0)
            .map(|d| d / 1000.0)
            .unwrap_or(0.0),
        track: None,
    })
}

fn parse_yandex_json(json: &Value) -> anyhow::Result<ImportList> {
    let r = json
        .get("result")
        .or_else(|| json.get("playlist"))
        .ok_or_else(|| anyhow::anyhow!("Плейлист закрыт или не найден"))?;
    if let Some(arr) = r.as_array() {
        let items: Vec<ImportItem> = arr.iter().take(LIMIT).filter_map(yandex_track_to_item).collect();
        anyhow::ensure!(!items.is_empty(), "В плейлисте нет доступных треков");
        let name = items
            .first()
            .map(|it| it.title.clone())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Яндекс Музыка".into());
        return Ok(ImportList { service: "yandex".into(), name, items });
    }
    let raw_name = r
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Яндекс Музыка");
    let name = match r
        .get("version")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|v| !v.is_empty())
    {
        Some(ver) => append_version_if_missing(raw_name, ver),
        None => raw_name.to_string(),
    };
    let items: Vec<ImportItem> = if let Some(tracks) = r.get("tracks").and_then(Value::as_array) {
        tracks.iter().take(LIMIT).filter_map(yandex_track_to_item).collect()
    } else if let Some(volumes) = r.get("volumes").and_then(Value::as_array) {
        volumes.iter().filter_map(Value::as_array).flatten().take(LIMIT).filter_map(yandex_track_to_item).collect()
    } else if let Some(single) = yandex_track_to_item(r) {
        vec![single]
    } else {
        Vec::new()
    };
    anyhow::ensure!(!items.is_empty(), "В плейлисте нет доступных треков");
    Ok(ImportList { service: "yandex".into(), name, items })
}

/// Yandex Music public API (no account needed for public playlists and albums).
async fn yandex(seg: Vec<String>) -> anyhow::Result<ImportList> {
    let (api, legacy_owner_kind) = parse_yandex_target(&seg)
        .ok_or_else(|| anyhow::anyhow!("Нужна ссылка на плейлист или альбом Яндекс Музыки"))?;

    // Try native Android API client identity first (less prone to SmartCaptcha),
    // then calm retry with Mobile Chrome UA, then web handler fallback for user playlists.
    let mut json = Value::Null;
    let mut last_err: Option<anyhow::Error> = None;
    let attempts = [
        ("Yandex-Music-API", Some("YandexMusicAndroid/24023621")),
        ("Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/126 Mobile Safari/537.36", None),
    ];
    for (attempt, (ua, ym_client)) in attempts.iter().enumerate() {
        if attempt > 0 {
            tokio::time::sleep(Duration::from_millis(900)).await;
        }
        let mut req = YANDEX_IMPORT_HTTP
            .get(&api)
            .header(reqwest::header::USER_AGENT, *ua)
            .header(reqwest::header::ACCEPT, "application/json")
            .header(reqwest::header::ACCEPT_LANGUAGE, "ru-RU,ru;q=0.9");
        if let Some(cli) = ym_client {
            req = req.header("X-Yandex-Music-Client", *cli);
        }
        match req.send().await {
            Ok(resp) => match read_text_bounded(resp, MAX_IMPORT_BODY_BYTES).await {
                Ok(body) => {
                    if let Ok(v) = serde_json::from_str::<Value>(&body) {
                        if v.get("result").is_some() {
                            json = v;
                            break;
                        }
                        if json.is_null() {
                            json = v;
                        }
                    }
                }
                Err(e) => last_err = Some(e),
            },
            Err(e) => last_err = Some(e.into()),
        }
    }

    // Legacy web handler fallback for `users/<owner>/playlists/<kind>` when API hits captcha.
    if json.get("result").is_none() {
        if let Some((owner, kind)) = legacy_owner_kind {
            let web_url = format!("https://music.yandex.ru/handlers/playlist.jsx?owner={owner}&kinds={kind}");
            if let Ok(resp) = YANDEX_IMPORT_HTTP
                .get(&web_url)
                .header(reqwest::header::USER_AGENT, "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36")
                .header(reqwest::header::REFERER, "https://music.yandex.ru/")
                .header("X-Retpath-Y", "https://music.yandex.ru/")
                .send()
                .await
            {
                if let Ok(body) = read_text_bounded(resp, MAX_IMPORT_BODY_BYTES).await {
                    if let Ok(v) = serde_json::from_str::<Value>(&body) {
                        if let Some(pl) = v.get("playlist") {
                            json = serde_json::json!({ "result": pl });
                        }
                    }
                }
            }
        }
    }

    if json.is_null() {
        if let Some(e) = last_err {
            return Err(e);
        }
        anyhow::bail!("Яндекс Музыка не ответила, попробуй через минуту");
    }
    parse_yandex_json(&json)
}

fn is_vk_host(host: &str) -> bool {
    matches!(
        host,
        "vk.com" | "www.vk.com" | "m.vk.com" | "vk.ru" | "www.vk.ru" | "m.vk.ru" | "music.vk.com"
    )
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct VkTarget {
    owner_id: String,
    playlist_id: String,
    access_hash: Option<String>,
    is_all_audios: bool,
}

fn vk_int_ok(s: &str) -> bool {
    let rest = s.strip_prefix('-').unwrap_or(s);
    !rest.is_empty() && rest.len() <= 20 && rest.bytes().all(|b| b.is_ascii_digit())
}

fn vk_hash_ok(s: &str) -> bool {
    !s.is_empty() && s.len() <= 64 && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn parse_vk_playlist_spec(raw: &str, extra_hash: Option<String>) -> Option<VkTarget> {
    let decoded = raw.replace("%2F", "/").replace("%2f", "/");
    let (head, slash_hash) = match decoded.split_once('/') {
        Some((a, b)) => (a, Some(b)),
        None => (decoded.as_str(), None),
    };
    let parts: Vec<&str> = head.split('_').collect();
    if parts.len() < 2 {
        return None;
    }
    let owner_id = parts[0];
    let playlist_id = parts[1];
    if !vk_int_ok(owner_id) || !vk_int_ok(playlist_id) {
        return None;
    }
    let hash = parts
        .get(2)
        .copied()
        .or(slash_hash)
        .filter(|h| vk_hash_ok(h))
        .map(str::to_string)
        .or_else(|| extra_hash.filter(|h| vk_hash_ok(h)));
    Some(VkTarget {
        owner_id: owner_id.to_string(),
        playlist_id: playlist_id.to_string(),
        access_hash: hash,
        is_all_audios: false,
    })
}

/// Parses all VK Music link shapes:
/// - `vk.com/music/playlist/<owner>_<id>[_<hash>]`
/// - `vk.com/music/album/<owner>_<id>[_<hash>]`
/// - `vk.com/audio_playlist<owner>_<id>[_<hash>|/<hash>]`
/// - `vk.com/audio?z=audio_playlist<owner>_<id>[/<hash>]`
/// - `m.vk.com/audio?act=audio_playlist<owner>_<id>&access_hash=<hash>`
/// - `vk.com/audios<owner>` (public user/community audio library)
fn parse_vk_target(url: &str) -> Option<VkTarget> {
    let q_hash = query_param(url, "access_hash");
    // Priority 1: explicit modal playlist param `?z=audio_playlist...` or `?act=audio_playlist...`
    for key in ["z", "act"] {
        if let Some(val) = query_param(url, key) {
            if let Some(spec) = val.strip_prefix("audio_playlist") {
                if let Some(t) = parse_vk_playlist_spec(spec, q_hash.clone()) {
                    return Some(t);
                }
            }
        }
    }
    let seg = segments(url);
    let s: Vec<&str> = seg.iter().map(String::as_str).collect();
    match s.as_slice() {
        ["music", "playlist" | "album", spec, rest @ ..] => {
            let tail_hash = rest.first().copied().map(str::to_string).or(q_hash);
            parse_vk_playlist_spec(spec, tail_hash)
        }
        [first, rest @ ..] if first.starts_with("audio_playlist") => {
            let spec = first.strip_prefix("audio_playlist")?;
            let tail_hash = rest.first().copied().map(str::to_string).or(q_hash);
            parse_vk_playlist_spec(spec, tail_hash)
        }
        [first, ..] if first.starts_with("audios") => {
            let owner = first.strip_prefix("audios")?;
            if vk_int_ok(owner) {
                Some(VkTarget {
                    owner_id: owner.to_string(),
                    playlist_id: "-1".into(),
                    access_hash: None,
                    is_all_audios: true,
                })
            } else {
                None
            }
        }
        _ => None,
    }
}

fn is_vk_redirect_host(host: &str) -> bool {
    host == "vk.cc" || is_vk_host(host)
}

async fn follow_vk_redirects(url: &str) -> anyhow::Result<String> {
    let err_msg = "Не получилось открыть короткую ссылку VK";
    let mut cur = url.to_string();
    for _ in 0..4 {
        let host = validate_redirect_hop(&cur, is_vk_redirect_host, err_msg)?;
        if is_vk_host(&host) {
            return Ok(cur);
        }
        let r = NO_REDIRECT_HTTP
            .get(&cur)
            .header(
                reqwest::header::USER_AGENT,
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            )
            .send()
            .await?;
        let Some(loc) = r.headers().get("location").and_then(|v| v.to_str().ok()) else {
            break;
        };
        cur = resolve_redirect_location(&cur, loc, is_vk_redirect_host, err_msg)?;
    }
    Ok(cur)
}

fn decode_cp1251(bytes: &[u8]) -> String {
    const HIGH: [u16; 64] = [
        // 0x80..=0x8F
        0x0402, 0x0403, 0x201A, 0x0453, 0x201E, 0x2026, 0x2020, 0x2021,
        0x20AC, 0x2030, 0x0409, 0x2039, 0x040A, 0x040C, 0x040B, 0x040F,
        // 0x90..=0x9F
        0x0452, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0xFFFD, 0x2122, 0x0459, 0x203A, 0x045A, 0x045C, 0x045B, 0x045F,
        // 0xA0..=0xAF
        0x00A0, 0x040E, 0x045E, 0x0408, 0x00A4, 0x0490, 0x00A6, 0x00A7,
        0x0401, 0x00A9, 0x0404, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x0407,
        // 0xB0..=0xBF
        0x00B0, 0x00B1, 0x0406, 0x0456, 0x0491, 0x00B5, 0x00B6, 0x00B7,
        0x0451, 0x2116, 0x0454, 0x00BB, 0x0458, 0x0405, 0x0455, 0x0457,
    ];
    let mut out = String::with_capacity(bytes.len());
    for &b in bytes {
        if b < 0x80 {
            out.push(b as char);
        } else if b < 0xC0 {
            let code = HIGH[(b - 0x80) as usize];
            out.push(char::from_u32(code as u32).unwrap_or('\u{FFFD}'));
        } else {
            let code = 0x0410u32 + (b - 0xC0) as u32;
            out.push(char::from_u32(code).unwrap_or('\u{FFFD}'));
        }
    }
    out
}

fn decode_vk_body(bytes: &[u8], content_type: &str) -> String {
    let ct_lower = content_type.to_ascii_lowercase();
    if ct_lower.contains("1251") {
        decode_cp1251(bytes)
    } else if let Ok(s) = std::str::from_utf8(bytes) {
        s.to_string()
    } else {
        decode_cp1251(bytes)
    }
}

fn decode_html_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp..];
        let Some(semi) = rest.find(';').filter(|&i| i <= 12) else {
            out.push('&');
            rest = &rest[1..];
            continue;
        };
        let ent = &rest[1..semi];
        let decoded = match ent {
            "amp" => Some('&'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "nbsp" => Some(' '),
            "ndash" => Some('–'),
            "mdash" => Some('—'),
            _ if ent.starts_with('#') => {
                let num = &ent[1..];
                let code = if let Some(hex) = num.strip_prefix('x').or_else(|| num.strip_prefix('X')) {
                    u32::from_str_radix(hex, 16).ok()
                } else {
                    num.parse::<u32>().ok()
                };
                code.and_then(char::from_u32)
            }
            _ => None,
        };
        if let Some(ch) = decoded {
            out.push(ch);
            rest = &rest[semi + 1..];
        } else {
            out.push('&');
            rest = &rest[1..];
        }
    }
    out.push_str(rest);
    out
}

fn vk_subtitle_is_version(sub: &str) -> bool {
    let trimmed = sub.trim();
    if trimmed.is_empty() || is_non_variant_content_flag(trimmed) {
        return false;
    }
    if !extract_variant_tags(trimmed).is_empty() {
        return true;
    }
    let l = trimmed.to_lowercase().replace('ё', "е");
    let words = split_words_preserve_dot(&l);
    if words.iter().any(|w| {
        matches!(
            w.as_str(),
            "live" | "vip" | "mix" | "edit" | "bass" | "8d" | "flip" | "cover" | "piano" | "jersey"
        )
    }) {
        return true;
    }
    [
        "remix",
        "ремикс",
        "slowed",
        "замедл",
        "sped up",
        "speed up",
        "speedup",
        "spedup",
        "спидап",
        "спид ап",
        "ускор",
        "acoustic",
        "акуст",
        "лайв",
        "instrumental",
        "инструм",
        "минус",
        "nightcore",
        "найткор",
        "phonk",
        "фонк",
        "кавер",
        "extended",
        "radio edit",
        "эдит",
        "version",
        "версия",
        "remaster",
        "ремастер",
        "reverb",
        "реверб",
        "chopped",
        "screwed",
        "karaoke",
        "караоке",
        "bootleg",
        "hardstyle",
    ]
    .iter()
    .any(|kw| l.contains(kw))
}

/// Fetches a public / shared VK Music playlist, album, or open user/group audio library
/// via VK's internal `al_audio.php` section endpoint (no login or token required).
async fn vk_fetch(target: VkTarget) -> anyhow::Result<ImportList> {
    let mut items: Vec<ImportItem> = Vec::new();
    let mut seen: std::collections::HashSet<(i64, i64)> = std::collections::HashSet::new();
    let mut name = String::new();
    let mut offset: usize = 0;

    for page in 0..5 {
        if items.len() >= LIMIT {
            break;
        }
        if page > 0 {
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        let mut form = format!(
            "al=1&act=load_section&owner_id={}&playlist_id={}&type=playlist&is_loading_all=1&offset={}",
            target.owner_id, target.playlist_id, offset
        );
        if let Some(ref hash) = target.access_hash {
            form.push_str("&access_hash=");
            form.push_str(hash);
        }

        let mut resp_opt = None;
        let mut last_err: Option<anyhow::Error> = None;
        for host in ["vk.com", "vk.ru"] {
            let url = format!("https://{host}/al_audio.php");
            match VK_IMPORT_HTTP
                .post(&url)
                .header(
                    reqwest::header::USER_AGENT,
                    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                )
                .header(reqwest::header::CONTENT_TYPE, "application/x-www-form-urlencoded")
                .header("X-Requested-With", "XMLHttpRequest")
                .header(reqwest::header::ORIGIN, format!("https://{host}"))
                .header(reqwest::header::REFERER, format!("https://{host}/audio"))
                .body(form.clone())
                .send()
                .await
            {
                Ok(r) if r.status().is_success() => {
                    resp_opt = Some(r);
                    break;
                }
                Ok(r) => {
                    last_err = Some(anyhow::anyhow!("VK вернул статус {}", r.status()));
                }
                Err(e) => {
                    last_err = Some(e.into());
                }
            }
        }

        let resp = match resp_opt {
            Some(r) => r,
            None => {
                if !items.is_empty() {
                    break;
                }
                return Err(last_err.unwrap_or_else(|| anyhow::anyhow!("VK Музыка не ответила")));
            }
        };
        let ct = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        let bytes = read_bytes_bounded(resp, MAX_IMPORT_BODY_BYTES).await?;
        let text = decode_vk_body(&bytes, &ct);
        let trimmed = text.trim_start().strip_prefix("<!--").unwrap_or(text.trim_start());
        let json: Value = serde_json::from_str(trimmed).map_err(|_| {
            anyhow::anyhow!("Не удалось разобрать ответ VK Музыки — проверь, что плейлист открыт")
        })?;

        let Some(pl) = json.pointer("/payload/1/0").and_then(Value::as_object) else {
            if !items.is_empty() {
                break;
            }
            if target.is_all_audios {
                anyhow::bail!(
                    "Аудиозаписи закрыты в настройках приватности VK. Открой доступ «Кто видит мои аудиозаписи → Все пользователи» в VK или вставь треки списком"
                );
            }
            anyhow::bail!(
                "Плейлист VK закрыт или не найден. Скопируй ссылку через «Поделиться» в VK или проверь приватность"
            );
        };

        if name.is_empty() {
            if let Some(t) = pl.get("title").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
                name = decode_html_entities(t);
            }
        }

        let Some(list) = pl.get("list").and_then(Value::as_array) else {
            break;
        };
        if list.is_empty() {
            break;
        }
        let before = items.len();
        for entry in list {
            if items.len() >= LIMIT {
                break;
            }
            let Some(arr) = entry.as_array() else { continue };
            let id = arr.first().and_then(Value::as_i64).unwrap_or(0);
            let owner = arr.get(1).and_then(Value::as_i64).unwrap_or(0);
            if id != 0 && !seen.insert((owner, id)) {
                continue;
            }
            let raw_title = arr.get(3).and_then(Value::as_str).unwrap_or("").trim();
            if raw_title.is_empty() {
                continue;
            }
            let mut title = decode_html_entities(raw_title);
            let artist = decode_html_entities(arr.get(4).and_then(Value::as_str).unwrap_or("").trim());
            let duration_sec = arr
                .get(5)
                .and_then(Value::as_f64)
                .filter(|d| d.is_finite() && *d >= 0.0)
                .unwrap_or(0.0);
            if let Some(sub_raw) = arr.get(16).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
                let sub = decode_html_entities(sub_raw);
                if vk_subtitle_is_version(&sub) {
                    title = append_version_if_missing(&title, &sub);
                }
            }
            items.push(ImportItem { title, artist, duration_sec, track: None });
        }

        let has_more = pl
            .get("hasMore")
            .map(|v| v.as_bool().unwrap_or(false) || v.as_i64().unwrap_or(0) != 0)
            .unwrap_or(false);
        let next_offset = pl
            .get("nextOffset")
            .and_then(Value::as_u64)
            .map(|n| n as usize)
            .unwrap_or(offset + list.len());
        if !has_more || next_offset <= offset || items.len() == before {
            break;
        }
        offset = next_offset;
    }

    anyhow::ensure!(
        !items.is_empty(),
        if target.is_all_audios {
            "В аудиозаписях VK нет доступных треков (или список скрыт приватностью)"
        } else {
            "В плейлисте VK нет доступных треков"
        }
    );
    Ok(ImportList {
        service: "vk".into(),
        name: if name.is_empty() { "VK Музыка".into() } else { name },
        items,
    })
}

const APPLE_AMP_LIMIT: usize = 500;
const APPLE_JWT_TTL: Duration = Duration::from_secs(6 * 3600);
const APPLE_UA: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

static APPLE_JWT_CACHE: LazyLock<StdMutex<Option<(String, Instant)>>> =
    LazyLock::new(|| StdMutex::new(None));

#[derive(Debug, Clone, PartialEq, Eq)]
enum AppleKind {
    Playlist,
    Album,
    Song,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct AppleTarget {
    storefront: String,
    kind: AppleKind,
    id: String,
    song_id: Option<String>,
    canonical_url: String,
}

#[derive(Debug, Default)]
struct AppleParsed {
    name: String,
    items: Vec<ImportItem>,
    next_url: Option<String>,
    expected_total: Option<usize>,
}

fn apple_numeric_id(raw: &str) -> Option<String> {
    let cleaned = raw.strip_prefix("id").unwrap_or(raw);
    if !cleaned.is_empty() && cleaned.len() <= 24 && cleaned.bytes().all(|b| b.is_ascii_digit()) {
        Some(cleaned.to_string())
    } else {
        None
    }
}

fn apple_playlist_id(raw: &str) -> Option<String> {
    if id_ok(raw) && (raw.starts_with("pl.") || raw.bytes().all(|b| b.is_ascii_digit())) {
        Some(raw.to_string())
    } else {
        None
    }
}

/// Parses public `music.apple.com` and `itunes.apple.com` playlist, album, and song URLs.
fn parse_apple_target(url: &str) -> Option<AppleTarget> {
    let seg = segments(url);
    let mut s: Vec<&str> = seg.iter().map(String::as_str).collect();
    if s.first() == Some(&"embed") {
        s.remove(0);
    }
    let storefront = if s
        .first()
        .is_some_and(|p| p.len() == 2 && p.bytes().all(|b| b.is_ascii_alphabetic()))
    {
        s.remove(0).to_ascii_lowercase()
    } else {
        "us".to_string()
    };
    if s.first() == Some(&"embed") {
        s.remove(0);
    }
    let song_param = query_param(url, "i").and_then(|v| apple_numeric_id(&v));
    match s.as_slice() {
        ["playlist", a, b, ..] => {
            let id = apple_playlist_id(b).or_else(|| apple_playlist_id(a))?;
            Some(AppleTarget {
                canonical_url: format!("https://music.apple.com/{storefront}/playlist/{id}"),
                storefront,
                kind: AppleKind::Playlist,
                id,
                song_id: None,
            })
        }
        ["playlist", a] => {
            let id = apple_playlist_id(a)?;
            Some(AppleTarget {
                canonical_url: format!("https://music.apple.com/{storefront}/playlist/{id}"),
                storefront,
                kind: AppleKind::Playlist,
                id,
                song_id: None,
            })
        }
        ["album", a, b, ..] => {
            let id = apple_numeric_id(b).or_else(|| apple_numeric_id(a))?;
            if let Some(sid) = song_param {
                Some(AppleTarget {
                    canonical_url: format!("https://music.apple.com/{storefront}/album/{id}?i={sid}"),
                    storefront,
                    kind: AppleKind::Song,
                    id,
                    song_id: Some(sid),
                })
            } else {
                Some(AppleTarget {
                    canonical_url: format!("https://music.apple.com/{storefront}/album/{id}"),
                    storefront,
                    kind: AppleKind::Album,
                    id,
                    song_id: None,
                })
            }
        }
        ["album", a] => {
            let id = apple_numeric_id(a)?;
            if let Some(sid) = song_param {
                Some(AppleTarget {
                    canonical_url: format!("https://music.apple.com/{storefront}/album/{id}?i={sid}"),
                    storefront,
                    kind: AppleKind::Song,
                    id,
                    song_id: Some(sid),
                })
            } else {
                Some(AppleTarget {
                    canonical_url: format!("https://music.apple.com/{storefront}/album/{id}"),
                    storefront,
                    kind: AppleKind::Album,
                    id,
                    song_id: None,
                })
            }
        }
        ["song", a, b, ..] => {
            let id = apple_numeric_id(b).or_else(|| apple_numeric_id(a))?;
            Some(AppleTarget {
                canonical_url: format!("https://music.apple.com/{storefront}/song/{id}"),
                storefront,
                kind: AppleKind::Song,
                song_id: Some(id.clone()),
                id,
            })
        }
        ["song", a] => {
            let id = apple_numeric_id(a)?;
            Some(AppleTarget {
                canonical_url: format!("https://music.apple.com/{storefront}/song/{id}"),
                storefront,
                kind: AppleKind::Song,
                song_id: Some(id.clone()),
                id,
            })
        }
        _ => None,
    }
}

/// Parses ISO-8601 durations such as `PT3M42S`, `PT1H2M3S`, `PT45S`, `PT3M42.5S`.
fn parse_iso8601_duration(raw: &str) -> f64 {
    let s = raw.trim().to_ascii_uppercase();
    let Some(t_pos) = s.find('T') else {
        return 0.0;
    };
    if !s.starts_with('P') {
        return 0.0;
    }
    let mut total = 0.0;
    let mut num = String::new();
    for ch in s[t_pos + 1..].chars() {
        if ch.is_ascii_digit() || ch == '.' {
            num.push(ch);
        } else {
            if num.is_empty() {
                return 0.0;
            }
            let Ok(val) = num.parse::<f64>() else {
                return 0.0;
            };
            if !val.is_finite() || val < 0.0 {
                return 0.0;
            }
            num.clear();
            match ch {
                'H' => total += val * 3600.0,
                'M' => total += val * 60.0,
                'S' => total += val,
                _ => return 0.0,
            }
        }
    }
    if !num.is_empty() {
        return 0.0;
    }
    if total.is_finite() && total >= 0.0 {
        total
    } else {
        0.0
    }
}

fn extract_apple_serialized_data_json(html: &str) -> Option<Value> {
    let id_pos = html
        .find("id=\"serialized-server-data\"")
        .or_else(|| html.find("id='serialized-server-data'"))?;
    let json_start = html[id_pos..].find('>').map(|i| id_pos + i + 1)?;
    let json_end = html[json_start..].find("</script>").map(|i| json_start + i)?;
    serde_json::from_str::<Value>(html[json_start..json_end].trim()).ok()
}

fn extract_json_ld_blocks(html: &str) -> Vec<Value> {
    let mut out = Vec::new();
    let lower = html.to_ascii_lowercase();
    let mut pos = 0usize;
    while let Some(rel) = lower[pos..].find("<script") {
        let tag_start = pos + rel;
        let Some(tag_end_rel) = html[tag_start..].find('>') else {
            break;
        };
        let tag_end = tag_start + tag_end_rel;
        let tag_attr = &lower[tag_start..tag_end];
        let body_start = tag_end + 1;
        let Some(close_rel) = lower[body_start..].find("</script>") else {
            break;
        };
        let body_end = body_start + close_rel;
        if tag_attr.contains("application/ld+json") {
            let raw = html[body_start..body_end].trim();
            if let Ok(v) = serde_json::from_str::<Value>(raw) {
                out.push(v);
            }
        }
        pos = body_end + "</script>".len();
    }
    out
}

fn apple_duration_from_obj(obj: &serde_json::Map<String, Value>) -> f64 {
    if let Some(ms) = obj.get("durationInMillis").and_then(Value::as_f64) {
        return (ms / 1000.0).max(0.0);
    }
    if let Some(d) = obj.get("duration") {
        if let Some(n) = d.as_f64() {
            if n <= 0.0 {
                return 0.0;
            }
            return if n >= 1000.0 { n / 1000.0 } else { n };
        }
        if let Some(s) = d.as_str() {
            return parse_iso8601_duration(s);
        }
    }
    0.0
}

fn apple_join_link_titles(val: Option<&Value>) -> String {
    val.and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|x| {
                    x.get("title")
                        .or_else(|| x.get("name"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })
                .collect::<Vec<_>>()
                .join(", ")
        })
        .unwrap_or_default()
}

fn apple_title_from_obj(obj: &serde_json::Map<String, Value>, prefer_name: bool) -> Option<String> {
    let raw_t = if prefer_name {
        obj.get("name").or_else(|| obj.get("title"))
    } else {
        obj.get("title").or_else(|| obj.get("name"))
    }
    .and_then(Value::as_str)
    .map(str::trim)
    .filter(|s| !s.is_empty())?;
    let base = decode_html_entities(raw_t);
    let ver = obj
        .get("version")
        .or_else(|| obj.get("contentVersion"))
        .or_else(|| obj.get("versionString"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(decode_html_entities);
    Some(match ver {
        Some(v) => append_version_if_missing(&base, &v),
        None => base,
    })
}

fn apple_artist_from_obj(obj: &serde_json::Map<String, Value>, fallback: &str) -> String {
    if let Some(a) = obj
        .get("artistName")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return decode_html_entities(a);
    }
    if let Some(a) = obj.get("artists") {
        if let Some(s) = a.as_str().map(str::trim).filter(|s| !s.is_empty()) {
            return decode_html_entities(s);
        }
        if let Some(arr) = a.as_array() {
            let joined = arr
                .iter()
                .filter_map(|x| {
                    x.as_str()
                        .or_else(|| x.get("name").and_then(Value::as_str))
                        .or_else(|| x.get("title").and_then(Value::as_str))
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })
                .collect::<Vec<_>>()
                .join(", ");
            if !joined.is_empty() {
                return decode_html_entities(&joined);
            }
        }
    }
    let from_artist_links = apple_join_link_titles(obj.get("artistLinks"));
    if !from_artist_links.is_empty() {
        return decode_html_entities(&from_artist_links);
    }
    let from_sub = apple_join_link_titles(obj.get("subtitleLinks"));
    if !from_sub.is_empty() {
        return decode_html_entities(&from_sub);
    }
    fallback.to_string()
}

fn extract_apple_next_url(val: &Value) -> Option<String> {
    match val {
        Value::String(s) => {
            let t = s.trim();
            if t.starts_with("/v1/") || t.starts_with("https://amp-api.music.apple.com/") {
                Some(t.to_string())
            } else {
                None
            }
        }
        Value::Object(m) => ["url", "href", "next"]
            .iter()
            .find_map(|k| m.get(*k).and_then(extract_apple_next_url)),
        _ => None,
    }
}

fn apple_item_matches_song_id(obj: &serde_json::Map<String, Value>, sid: &str) -> bool {
    if obj
        .get("contentDescriptor")
        .and_then(|c| c.pointer("/identifiers/storeAdamID"))
        .and_then(Value::as_str)
        .is_some_and(|v| v == sid)
    {
        return true;
    }
    if obj
        .get("id")
        .and_then(Value::as_str)
        .is_some_and(|id| id == sid || id.ends_with(&format!(" - {sid}")) || id.ends_with(&format!("-{sid}")))
    {
        return true;
    }
    obj.get("isProminent").and_then(Value::as_bool).unwrap_or(false)
}

fn parse_apple_serialized_data(root: &Value, target: &AppleTarget) -> AppleParsed {
    let mut out = AppleParsed::default();
    let mut header_artist = String::new();
    let mut track_items: Vec<ImportItem> = Vec::new();
    let mut matched_song: Option<ImportItem> = None;
    let mut song_detail_item: Option<ImportItem> = None;
    let mut lyric_artist = String::new();

    fn walk_sections(
        node: &Value,
        depth: usize,
        target: &AppleTarget,
        out: &mut AppleParsed,
        header_artist: &mut String,
        track_items: &mut Vec<ImportItem>,
        matched_song: &mut Option<ImportItem>,
        song_detail_item: &mut Option<ImportItem>,
        lyric_artist: &mut String,
    ) {
        if depth > 24 {
            return;
        }
        match node {
            Value::Object(m) => {
                if let Some(sections) = m.get("sections").and_then(Value::as_array) {
                    for sec in sections {
                        let Some(so) = sec.as_object() else { continue };
                        let item_kind = so.get("itemKind").and_then(Value::as_str).unwrap_or("");
                        let sec_id = so.get("id").and_then(Value::as_str).unwrap_or("");
                        let sec_items = so.get("items").and_then(Value::as_array);

                        if item_kind == "containerDetailHeaderLockup" || sec_id.contains("detail-header") {
                            if let Some(first) = sec_items.and_then(|a| a.first()).and_then(Value::as_object) {
                                if out.name.is_empty() {
                                    if let Some(t) = first
                                        .get("title")
                                        .or_else(|| first.get("name"))
                                        .and_then(Value::as_str)
                                        .map(str::trim)
                                        .filter(|s| !s.is_empty())
                                    {
                                        out.name = decode_html_entities(t);
                                    }
                                }
                                if header_artist.is_empty() {
                                    let a = apple_join_link_titles(first.get("subtitleLinks"));
                                    if !a.is_empty() {
                                        *header_artist = decode_html_entities(&a);
                                    }
                                }
                                if out.expected_total.is_none() {
                                    out.expected_total =
                                        first.get("trackCount").and_then(Value::as_u64).map(|n| n as usize);
                                }
                            }
                            continue;
                        }

                        if item_kind == "songDetailHeader" || sec_id == "songDetail" {
                            if let Some(first) = sec_items.and_then(|a| a.first()).and_then(Value::as_object) {
                                if let Some(title) = apple_title_from_obj(first, false) {
                                    let artist = apple_artist_from_obj(first, header_artist);
                                    let duration_sec = apple_duration_from_obj(first);
                                    if out.name.is_empty() {
                                        out.name = title.clone();
                                    }
                                    *song_detail_item = Some(ImportItem {
                                        title,
                                        artist,
                                        duration_sec,
                                        track: None,
                                    });
                                }
                            }
                            continue;
                        }

                        if sec_id == "lyric-details" {
                            if let Some(first) = sec_items.and_then(|a| a.first()).and_then(Value::as_object) {
                                if lyric_artist.is_empty() {
                                    if let Some(a) = first
                                        .get("artistName")
                                        .and_then(Value::as_str)
                                        .map(str::trim)
                                        .filter(|s| !s.is_empty())
                                    {
                                        *lyric_artist = decode_html_entities(a);
                                    }
                                }
                            }
                            continue;
                        }

                        if item_kind == "trackLockup" || sec_id.starts_with("track-list") {
                            if out.next_url.is_none() {
                                out.next_url = so
                                    .get("nextPage")
                                    .or_else(|| so.get("next"))
                                    .and_then(extract_apple_next_url);
                            }
                            if let Some(arr) = sec_items {
                                for it in arr {
                                    let Some(io) = it.as_object() else { continue };
                                    let Some(title) = apple_title_from_obj(io, false) else {
                                        continue;
                                    };
                                    let fallback_artist =
                                        if target.kind == AppleKind::Playlist { "" } else { header_artist.as_str() };
                                    let item = ImportItem {
                                        title,
                                        artist: apple_artist_from_obj(io, fallback_artist),
                                        duration_sec: apple_duration_from_obj(io),
                                        track: None,
                                    };
                                    if target.kind == AppleKind::Song {
                                        if let Some(ref sid) = target.song_id {
                                            if matched_song.is_none() && apple_item_matches_song_id(io, sid) {
                                                *matched_song = Some(item.clone());
                                            }
                                        }
                                    }
                                    track_items.push(item);
                                }
                            }
                        }
                    }
                }
                for v in m.values() {
                    walk_sections(
                        v,
                        depth + 1,
                        target,
                        out,
                        header_artist,
                        track_items,
                        matched_song,
                        song_detail_item,
                        lyric_artist,
                    );
                }
            }
            Value::Array(arr) => {
                for v in arr {
                    walk_sections(
                        v,
                        depth + 1,
                        target,
                        out,
                        header_artist,
                        track_items,
                        matched_song,
                        song_detail_item,
                        lyric_artist,
                    );
                }
            }
            _ => {}
        }
    }

    walk_sections(
        root,
        0,
        target,
        &mut out,
        &mut header_artist,
        &mut track_items,
        &mut matched_song,
        &mut song_detail_item,
        &mut lyric_artist,
    );

    if let Some(mut s) = matched_song {
        if s.artist.is_empty() && !header_artist.is_empty() {
            s.artist = header_artist;
        }
        out.name = s.title.clone();
        out.items = vec![s];
        return out;
    }
    if let Some(mut s) = song_detail_item {
        if s.artist.is_empty() && !lyric_artist.is_empty() {
            s.artist = lyric_artist;
        }
        out.name = s.title.clone();
        out.items = vec![s];
        return out;
    }
    if !track_items.is_empty() {
        out.items = track_items;
        return out;
    }

    // Generic recursive fallback for embedded AMP-style / simplified JSON payloads.
    fn walk_generic(node: &Value, depth: usize, out: &mut AppleParsed) {
        if depth > 28 || out.items.len() >= APPLE_AMP_LIMIT {
            return;
        }
        match node {
            Value::Object(m) => {
                if let Some(ik) = m.get("itemKind").and_then(Value::as_str) {
                    if matches!(
                        ik,
                        "verticalVideoLockup" | "bubbleLockup" | "squareLockup" | "brickLockup"
                    ) {
                        return;
                    }
                }
                if out.next_url.is_none() {
                    out.next_url = m
                        .get("next")
                        .or_else(|| m.get("nextPage"))
                        .and_then(extract_apple_next_url);
                }
                if out.name.is_empty() {
                    let is_container = m
                        .get("type")
                        .and_then(Value::as_str)
                        .is_some_and(|t| matches!(t, "playlists" | "albums" | "playlist" | "album"));
                    if is_container {
                        if let Some(n) = m
                            .get("attributes")
                            .and_then(|a| a.get("name"))
                            .or_else(|| m.get("title"))
                            .or_else(|| m.get("name"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                        {
                            out.name = decode_html_entities(n);
                        }
                    } else if m.contains_key("tracks") || m.contains_key("trackList") {
                        if let Some(n) = m
                            .get("title")
                            .or_else(|| m.get("name"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                        {
                            out.name = decode_html_entities(n);
                        }
                    }
                }
                let attr_obj = m.get("attributes").and_then(Value::as_object);
                let src_obj = attr_obj.unwrap_or(m);
                let has_artist = src_obj
                    .get("artistName")
                    .and_then(Value::as_str)
                    .is_some_and(|s| !s.trim().is_empty());
                let is_track_type = m
                    .get("type")
                    .and_then(Value::as_str)
                    .is_some_and(|t| matches!(t, "songs" | "music-videos" | "library-songs"));
                let has_track_meta = src_obj.contains_key("durationInMillis")
                    || src_obj.contains_key("duration")
                    || src_obj.contains_key("trackNumber")
                    || is_track_type;
                if has_artist && has_track_meta {
                    if let Some(title) = apple_title_from_obj(src_obj, false) {
                        out.items.push(ImportItem {
                            title,
                            artist: apple_artist_from_obj(src_obj, ""),
                            duration_sec: apple_duration_from_obj(src_obj),
                            track: None,
                        });
                        return;
                    }
                }
                for v in m.values() {
                    walk_generic(v, depth + 1, out);
                }
            }
            Value::Array(arr) => {
                for v in arr {
                    walk_generic(v, depth + 1, out);
                }
            }
            _ => {}
        }
    }

    walk_generic(root, 0, &mut out);
    out
}

fn extract_ld_artist(val: Option<&Value>) -> String {
    let Some(v) = val else { return String::new() };
    match v {
        Value::String(s) => decode_html_entities(s.trim()),
        Value::Object(m) => m
            .get("name")
            .and_then(Value::as_str)
            .map(|s| decode_html_entities(s.trim()))
            .unwrap_or_default(),
        Value::Array(arr) => arr
            .iter()
            .filter_map(|x| {
                let s = extract_ld_artist(Some(x));
                (!s.is_empty()).then_some(s)
            })
            .collect::<Vec<_>>()
            .join(", "),
        _ => String::new(),
    }
}

fn parse_apple_json_ld(html: &str) -> Option<(String, Vec<ImportItem>)> {
    let mut nodes: Vec<Value> = Vec::new();
    for block in extract_json_ld_blocks(html) {
        if let Some(arr) = block.as_array() {
            nodes.extend(arr.iter().cloned());
        } else if let Some(graph) = block.get("@graph").and_then(Value::as_array) {
            nodes.extend(graph.iter().cloned());
        } else {
            nodes.push(block);
        }
    }
    for node in &nodes {
        let Some(obj) = node.as_object() else { continue };
        let kind = obj.get("@type").and_then(Value::as_str).unwrap_or("");
        if !matches!(kind, "MusicPlaylist" | "MusicAlbum" | "MusicRecording") {
            continue;
        }
        let name = obj
            .get("name")
            .and_then(Value::as_str)
            .map(|s| decode_html_entities(s.trim()))
            .unwrap_or_default();
        let parent_artist = extract_ld_artist(obj.get("byArtist"));
        if kind == "MusicRecording" {
            if !name.is_empty() {
                let dur = obj
                    .get("duration")
                    .and_then(Value::as_str)
                    .map(parse_iso8601_duration)
                    .unwrap_or(0.0);
                return Some((
                    name.clone(),
                    vec![ImportItem {
                        title: name,
                        artist: parent_artist,
                        duration_sec: dur,
                        track: None,
                    }],
                ));
            }
            continue;
        }
        let track_entries: Vec<&Value> = match obj.get("track") {
            Some(Value::Array(arr)) => arr.iter().collect(),
            Some(v @ Value::Object(_)) => vec![v],
            _ => Vec::new(),
        };
        let mut items = Vec::new();
        for t in track_entries {
            let Some(to) = t.as_object() else { continue };
            let Some(title) = to
                .get("name")
                .and_then(Value::as_str)
                .map(|s| decode_html_entities(s.trim()))
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let artist = {
                let a = extract_ld_artist(to.get("byArtist"));
                if a.is_empty() { parent_artist.clone() } else { a }
            };
            let duration_sec = to
                .get("duration")
                .and_then(Value::as_str)
                .map(parse_iso8601_duration)
                .unwrap_or(0.0);
            items.push(ImportItem {
                title,
                artist,
                duration_sec,
                track: None,
            });
        }
        if !items.is_empty() {
            return Some((name, items));
        }
    }
    None
}

fn extract_apple_bundle_paths(html: &str) -> Vec<String> {
    let mut primary = Vec::new();
    let mut fallback = Vec::new();
    let mut pos = 0usize;
    while let Some(rel) = html[pos..].find("/assets/") {
        let start = pos + rel;
        let path: String = html[start..]
            .chars()
            .take_while(|c| !matches!(*c, '"' | '\'' | '<' | '>' | ' ' | '\t' | '\n' | '\r' | ')'))
            .collect();
        pos = start + path.len().max(8);
        if path.ends_with(".js") && !path.contains("..") && path.len() <= 200 {
            if path.contains("index~") {
                if !primary.contains(&path) {
                    primary.push(path);
                }
            } else if !fallback.contains(&path) {
                fallback.push(path);
            }
        }
    }
    primary.extend(fallback.into_iter().take(4));
    primary
}

fn extract_apple_jwt(js: &str) -> Option<String> {
    let mut pos = 0usize;
    while let Some(rel) = js[pos..].find("eyJ") {
        let start = pos + rel;
        let cand: String = js[start..]
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric() || matches!(*c, '-' | '_' | '.'))
            .collect();
        pos = start + cand.len().max(3);
        if cand.len() < 100 || cand.len() > 2048 {
            continue;
        }
        let parts: Vec<&str> = cand.split('.').collect();
        if parts.len() == 3
            && parts.iter().all(|p| p.len() >= 16)
            && (parts[0].starts_with("eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1Ni")
                || parts[0].starts_with("eyJhbGciOiJFUzI1Ni"))
        {
            return Some(cand);
        }
    }
    None
}

fn cached_apple_jwt() -> Option<String> {
    let mut guard = APPLE_JWT_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    match guard.as_ref() {
        Some((tok, at)) if at.elapsed() < APPLE_JWT_TTL => Some(tok.clone()),
        Some(_) => {
            *guard = None;
            None
        }
        None => None,
    }
}

fn store_apple_jwt(tok: &str) {
    let mut guard = APPLE_JWT_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    *guard = Some((tok.to_string(), Instant::now()));
}

fn clear_apple_jwt() {
    let mut guard = APPLE_JWT_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    *guard = None;
}

async fn resolve_apple_jwt(html: &str, force_refresh: bool) -> Option<String> {
    if !force_refresh {
        if let Some(tok) = cached_apple_jwt() {
            return Some(tok);
        }
    }
    for path in extract_apple_bundle_paths(html) {
        let url = format!("https://music.apple.com{path}");
        if let Ok(resp) = APPLE_IMPORT_HTTP
            .get(&url)
            .header(reqwest::header::USER_AGENT, APPLE_UA)
            .header(reqwest::header::REFERER, "https://music.apple.com/")
            .send()
            .await
        {
            if let Ok(js) = read_text_bounded(resp, MAX_IMPORT_BODY_BYTES).await {
                if let Some(jwt) = extract_apple_jwt(&js) {
                    store_apple_jwt(&jwt);
                    return Some(jwt);
                }
            }
        }
    }
    None
}

fn parse_amp_track_entries(arr: &[Value]) -> Vec<ImportItem> {
    let mut out = Vec::new();
    for entry in arr {
        let Some(attr) = entry.get("attributes").and_then(Value::as_object) else {
            continue;
        };
        let Some(title) = apple_title_from_obj(attr, true) else {
            continue;
        };
        let artist = apple_artist_from_obj(attr, "");
        let duration_sec = apple_duration_from_obj(attr);
        out.push(ImportItem {
            title,
            artist,
            duration_sec,
            track: None,
        });
    }
    out
}

fn safe_amp_next_url(raw: &str) -> Option<String> {
    let t = raw.trim();
    if t.is_empty()
        || t.len() > 2048
        || t.bytes().any(|b| b <= 0x20 || b == 0x7f)
        || t.contains('\\')
        || t.contains('@')
    {
        return None;
    }
    let parsed = if t.starts_with("/v1/") {
        if t.contains("/../")
            || t.ends_with("/..")
            || t.to_ascii_lowercase().contains("%2e%2e")
        {
            return None;
        }
        let base = reqwest::Url::parse("https://amp-api.music.apple.com/").ok()?;
        base.join(t).ok()?
    } else {
        reqwest::Url::parse(t).ok()?
    };
    if parsed.scheme() != "https"
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.port().is_some()
        || parsed.fragment().is_some()
        || parsed.host_str().map(|h| h.to_ascii_lowercase()).as_deref()
            != Some("amp-api.music.apple.com")
        || !parsed.path().starts_with("/v1/")
    {
        return None;
    }
    Some(parsed.to_string())
}

async fn amp_api_get(url: &str, jwt: &str) -> anyhow::Result<(u16, Value)> {
    let safe_url = safe_amp_next_url(url)
        .ok_or_else(|| anyhow::anyhow!("Недопустимый URL Apple Music API"))?;
    let resp = APPLE_IMPORT_HTTP
        .get(&safe_url)
        .header(reqwest::header::AUTHORIZATION, format!("Bearer {jwt}"))
        .header(reqwest::header::ORIGIN, "https://music.apple.com")
        .header(reqwest::header::REFERER, "https://music.apple.com/")
        .header(reqwest::header::USER_AGENT, APPLE_UA)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::ACCEPT_LANGUAGE, "ru-RU,ru;q=0.9,en-US;q=0.8")
        .send()
        .await?;
    let status = resp.status().as_u16();
    let body = read_text_bounded(resp, MAX_IMPORT_BODY_BYTES).await?;
    let val = serde_json::from_str::<Value>(&body).unwrap_or(Value::Null);
    Ok((status, val))
}

async fn amp_api_get_with_refresh(
    url: &str,
    html: &str,
    jwt: &mut String,
) -> anyhow::Result<(u16, Value)> {
    let (st, val) = amp_api_get(url, jwt).await?;
    if st == 401 || st == 403 {
        clear_apple_jwt();
        if let Some(fresh) = resolve_apple_jwt(html, true).await {
            *jwt = fresh;
            return amp_api_get(url, jwt).await;
        }
    }
    Ok((st, val))
}

async fn apple_amp_fetch(
    target: &AppleTarget,
    html: &str,
    existing_name: &str,
    mut items: Vec<ImportItem>,
    next_hint: Option<String>,
) -> anyhow::Result<(String, Vec<ImportItem>)> {
    let mut jwt = resolve_apple_jwt(html, false)
        .await
        .ok_or_else(|| anyhow::anyhow!("Не удалось получить токен Apple Music"))?;
    let mut name = existing_name.to_string();
    let sf = &target.storefront;

    if target.kind == AppleKind::Song {
        let sid = target.song_id.as_deref().unwrap_or(&target.id);
        let url = format!("https://amp-api.music.apple.com/v1/catalog/{sf}/songs/{sid}");
        let (st, val) = amp_api_get_with_refresh(&url, html, &mut jwt).await?;
        anyhow::ensure!(st == 200, "Apple Music API вернул статус {st}");
        let parsed = val
            .get("data")
            .and_then(Value::as_array)
            .map(|a| parse_amp_track_entries(a))
            .unwrap_or_default();
        if let Some(first) = parsed.into_iter().next() {
            if name.is_empty() {
                name = first.title.clone();
            }
            return Ok((name, vec![first]));
        }
        return Ok((name, items));
    }

    let kind_seg = match target.kind {
        AppleKind::Playlist => "playlists",
        AppleKind::Album => "albums",
        AppleKind::Song => "songs",
    };

    let mut next_url: Option<String> = next_hint.and_then(|u| safe_amp_next_url(&u));
    if items.is_empty() || name.is_empty() {
        let meta_url = format!("https://amp-api.music.apple.com/v1/catalog/{sf}/{kind_seg}/{}", target.id);
        if let Ok((200, val)) = amp_api_get_with_refresh(&meta_url, html, &mut jwt).await {
            if let Some(first) = val.get("data").and_then(Value::as_array).and_then(|a| a.first()) {
                if name.is_empty() {
                    if let Some(n) = first
                        .pointer("/attributes/name")
                        .and_then(Value::as_str)
                        .map(|s| decode_html_entities(s.trim()))
                        .filter(|s| !s.is_empty())
                    {
                        name = n;
                    }
                }
                if items.is_empty() {
                    if let Some(tr_arr) = first.pointer("/relationships/tracks/data").and_then(Value::as_array) {
                        items = parse_amp_track_entries(tr_arr);
                    }
                    if next_url.is_none() {
                        next_url = first
                            .pointer("/relationships/tracks/next")
                            .and_then(Value::as_str)
                            .and_then(safe_amp_next_url);
                    }
                }
            }
        }
    }

    if next_url.is_none() && items.len() < APPLE_AMP_LIMIT {
        let offset = items.len();
        next_url = Some(format!(
            "https://amp-api.music.apple.com/v1/catalog/{sf}/{kind_seg}/{}/tracks?limit=100&offset={offset}",
            target.id
        ));
    }

    let mut seen: HashSet<String> = items
        .iter()
        .map(|it| track_dedup_key(&it.artist, &it.title))
        .filter(|k| !k.is_empty())
        .collect();

    for page in 0..5 {
        if items.len() >= APPLE_AMP_LIMIT {
            break;
        }
        let Some(url) = next_url.take() else { break };
        if page > 0 {
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
        let Ok((st, val)) = amp_api_get_with_refresh(&url, html, &mut jwt).await else {
            break;
        };
        if st != 200 {
            break;
        }
        let batch = val
            .get("data")
            .and_then(Value::as_array)
            .map(|a| parse_amp_track_entries(a))
            .unwrap_or_default();
        if batch.is_empty() {
            break;
        }
        let before = items.len();
        for it in batch {
            if items.len() >= APPLE_AMP_LIMIT {
                break;
            }
            let key = track_dedup_key(&it.artist, &it.title);
            if key.is_empty() || seen.insert(key) {
                items.push(it);
            }
        }
        next_url = val
            .get("next")
            .and_then(Value::as_str)
            .and_then(safe_amp_next_url);
        if items.len() == before {
            break;
        }
    }

    items.truncate(APPLE_AMP_LIMIT);
    Ok((name, items))
}

fn extract_html_meta_content(html: &str, attr_key: &str, attr_val: &str) -> Option<String> {
    let lower = html.to_ascii_lowercase();
    let needle_d = format!("{attr_key}=\"{attr_val}\"");
    let needle_s = format!("{attr_key}='{attr_val}'");
    let mut pos = 0usize;
    while let Some(rel) = lower[pos..].find("<meta") {
        let start = pos + rel;
        let Some(end_rel) = html[start..].find('>') else {
            break;
        };
        let end = start + end_rel;
        let tag_l = &lower[start..end];
        if tag_l.contains(&needle_d) || tag_l.contains(&needle_s) {
            let tag = &html[start..end];
            if let Some(c_pos) = tag_l.find("content=") {
                let after = &tag[c_pos + "content=".len()..];
                let quote = after.chars().next()?;
                if quote == '"' || quote == '\'' {
                    let rest = &after[1..];
                    if let Some(q_end) = rest.find(quote) {
                        let decoded = decode_html_entities(&rest[..q_end]).replace('\u{00A0}', " ");
                        let trimmed = decoded.trim().to_string();
                        if !trimmed.is_empty() {
                            return Some(trimmed);
                        }
                    }
                }
            }
        }
        pos = end + 1;
    }
    None
}

fn parse_apple_og_meta(html: &str) -> Option<(String, ImportItem)> {
    let apple_title = extract_html_meta_content(html, "name", "apple:title");
    let og_title = extract_html_meta_content(html, "property", "og:title");
    let og_desc = extract_html_meta_content(html, "property", "og:description").unwrap_or_default();

    let clean_og = og_title.as_deref().map(|raw| {
        let mut s = raw.trim();
        for suffix in [
            " on Apple Music",
            " в Apple Music",
            " - Apple Music",
            " — Apple Music",
            " | Apple Music",
        ] {
            if let Some(stripped) = s.strip_suffix(suffix) {
                s = stripped.trim();
            }
        }
        s.to_string()
    });

    let mut title = apple_title.unwrap_or_default();
    let mut artist = String::new();
    if let Some(ref og) = clean_og {
        if let Some((left, right)) = og.rsplit_once(" by ") {
            if title.is_empty() {
                title = left.trim().trim_matches(['«', '»', '"']).to_string();
            }
            artist = right.trim().to_string();
        } else if let Some((left, right)) = og.split_once(" — ").or_else(|| og.split_once(" - ")) {
            let clean_left = left
                .trim()
                .strip_prefix("Песня ")
                .or_else(|| left.trim().strip_prefix("Song "))
                .unwrap_or(left.trim())
                .trim_matches(['«', '»', '"'])
                .trim();
            if title.is_empty() {
                title = clean_left.to_string();
            }
            artist = right.trim().to_string();
        } else if title.is_empty() {
            title = og.clone();
        }
    }
    if title.is_empty() {
        return None;
    }

    let mut duration_sec = 0.0;
    for kw in ["Duration ", "Длительность "] {
        if let Some(idx) = og_desc.find(kw) {
            let token: String = og_desc[idx + kw.len()..]
                .chars()
                .take_while(|c| c.is_ascii_digit() || *c == ':')
                .collect();
            let parts: Vec<&str> = token.split(':').collect();
            if parts.len() == 2 {
                let m = parts[0].parse::<f64>().unwrap_or(0.0);
                let s = parts[1].parse::<f64>().unwrap_or(0.0);
                let d = m * 60.0 + s;
                if m.is_finite() && s.is_finite() && m >= 0.0 && s >= 0.0 && d.is_finite() {
                    duration_sec = d;
                }
            }
        }
    }

    Some((
        title.clone(),
        ImportItem {
            title,
            artist,
            duration_sec,
            track: None,
        },
    ))
}

/// Apple Music public playlist / album / song fetcher (zero login required).
/// 4 resilient layers: serialized-server-data -> JSON-LD -> anonymous amp-api JWT -> OpenGraph meta.
async fn apple_fetch(target: AppleTarget) -> anyhow::Result<ImportList> {
    let resp = APPLE_IMPORT_HTTP
        .get(&target.canonical_url)
        .header(reqwest::header::USER_AGENT, APPLE_UA)
        .header(
            reqwest::header::ACCEPT,
            "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        )
        .header(reqwest::header::ACCEPT_LANGUAGE, "ru-RU,ru;q=0.9,en-US;q=0.8")
        .header(reqwest::header::REFERER, "https://music.apple.com/")
        .send()
        .await?;
    let status = resp.status().as_u16();
    let html = read_text_bounded(resp, MAX_IMPORT_BODY_BYTES).await?;
    if status == 404 {
        anyhow::bail!("Плейлист или альбом Apple Music не найден");
    }

    // Layer 1: serialized-server-data JSON
    let mut parsed = extract_apple_serialized_data_json(&html)
        .map(|root| parse_apple_serialized_data(&root, &target))
        .unwrap_or_default();

    // Layer 2: schema.org JSON-LD fallback
    let mut from_json_ld = false;
    if parsed.items.is_empty() {
        if let Some((ld_name, ld_items)) = parse_apple_json_ld(&html) {
            if parsed.name.is_empty() {
                parsed.name = ld_name;
            }
            parsed.items = ld_items;
            from_json_ld = true;
        }
    } else if parsed.name.is_empty() {
        if let Some((ld_name, _)) = parse_apple_json_ld(&html) {
            parsed.name = ld_name;
        }
    }

    // Layer 3: anonymous web storefront JWT + amp-api (for pagination >100, missing artists, or empty layers 1-2)
    let needs_artists = from_json_ld && parsed.items.iter().all(|it| it.artist.is_empty());
    let needs_more_pages = target.kind != AppleKind::Song
        && (parsed.next_url.is_some()
            || parsed
                .expected_total
                .is_some_and(|t| t > parsed.items.len() && parsed.items.len() < APPLE_AMP_LIMIT)
            || (parsed.items.len() >= 100 && parsed.items.len() < APPLE_AMP_LIMIT));
    if parsed.items.is_empty() || needs_artists || needs_more_pages {
        let seed_items = if needs_artists {
            Vec::new()
        } else {
            parsed.items.clone()
        };
        if let Ok((amp_name, amp_items)) =
            apple_amp_fetch(&target, &html, &parsed.name, seed_items, parsed.next_url.clone()).await
        {
            if !amp_items.is_empty() && (amp_items.len() >= parsed.items.len() || needs_artists) {
                if !amp_name.is_empty() {
                    parsed.name = amp_name;
                }
                parsed.items = amp_items;
            }
        }
    }

    // Layer 4: OpenGraph <meta> fallback for single songs (or last resort)
    if parsed.items.is_empty() {
        if let Some((og_name, og_item)) = parse_apple_og_meta(&html) {
            if parsed.name.is_empty() {
                parsed.name = og_name;
            }
            parsed.items.push(og_item);
        }
    }

    anyhow::ensure!(
        !parsed.items.is_empty(),
        "Плейлист Apple Music закрыт или в нём нет доступных треков"
    );
    Ok(ImportList {
        service: "apple".into(),
        name: if parsed.name.is_empty() {
            "Apple Music".into()
        } else {
            parsed.name
        },
        items: parsed.items,
    })
}

/// Parses RFC-4180 CSV rows (supporting quoted fields with embedded commas,
/// newlines, and `""` escaped quotes).
fn parse_csv_records(input: &str) -> Vec<Vec<String>> {
    if input.len() > MAX_CSV_INPUT_BYTES {
        return Vec::new();
    }
    let mut records: Vec<Vec<String>> = Vec::new();
    let mut row: Vec<String> = Vec::new();
    let mut field = String::new();
    let mut in_quotes = false;
    let mut chars = input.strip_prefix('\u{feff}').unwrap_or(input).chars().peekable();

    while let Some(ch) = chars.next() {
        if records.len() >= MAX_CSV_RECORDS {
            break;
        }
        if in_quotes {
            if ch == '"' {
                if chars.peek() == Some(&'"') {
                    chars.next();
                    field.push('"');
                } else {
                    in_quotes = false;
                }
            } else {
                field.push(ch);
            }
        } else {
            match ch {
                '"' if field.is_empty() => {
                    in_quotes = true;
                }
                ',' => {
                    row.push(std::mem::take(&mut field));
                }
                '\r' => {
                    if chars.peek() == Some(&'\n') {
                        chars.next();
                    }
                    row.push(std::mem::take(&mut field));
                    if row.iter().any(|c| !c.trim().is_empty()) {
                        records.push(std::mem::take(&mut row));
                    } else {
                        row.clear();
                    }
                }
                '\n' => {
                    row.push(std::mem::take(&mut field));
                    if row.iter().any(|c| !c.trim().is_empty()) {
                        records.push(std::mem::take(&mut row));
                    } else {
                        row.clear();
                    }
                }
                other => field.push(other),
            }
        }
    }
    if !field.is_empty() || !row.is_empty() {
        row.push(field);
        if row.iter().any(|c| !c.trim().is_empty()) {
            records.push(row);
        }
    }
    records
}

fn extract_spotify_id_from_csv_cell(cell: &str) -> Option<String> {
    let trimmed = cell.trim();
    let candidate = trimmed
        .strip_prefix("spotify:track:")
        .or_else(|| trimmed.strip_prefix("https://open.spotify.com/track/"))
        .or_else(|| trimmed.strip_prefix("http://open.spotify.com/track/"))
        .unwrap_or(trimmed);
    let candidate = candidate.split(['?', '#', ':', '/']).next().unwrap_or("");
    is_valid_spotify_id(candidate).then(|| candidate.to_string())
}

/// Parses Exportify CSV exports (`Track URI,Track Name,Artist Name(s),...`).
fn parse_exportify_csv(input: &str) -> Option<ImportList> {
    let records = parse_csv_records(input);
    if records.len() < 2 {
        return None;
    }
    let headers: Vec<String> = records[0]
        .iter()
        .map(|h| clean_spotify_text(h).to_ascii_lowercase())
        .collect();
    let uri_col = headers
        .iter()
        .position(|h| matches!(h.as_str(), "track uri" | "spotify uri" | "uri"));
    let id_col = headers
        .iter()
        .position(|h| matches!(h.as_str(), "spotify id" | "track id"));
    let title_col = headers
        .iter()
        .position(|h| matches!(h.as_str(), "track name" | "title" | "name"))?;
    let artist_col = headers
        .iter()
        .position(|h| matches!(h.as_str(), "artist name(s)" | "artist name" | "artists" | "artist"))?;
    let is_exportify = uri_col.is_some()
        || id_col.is_some()
        || headers
            .iter()
            .any(|h| matches!(h.as_str(), "track name" | "artist name(s)" | "duration (ms)"));
    if !is_exportify {
        return None;
    }
    let dur_col = headers
        .iter()
        .position(|h| matches!(h.as_str(), "duration (ms)" | "duration_ms" | "duration"));
    let dur_is_ms = dur_col.is_some_and(|idx| headers[idx].contains("ms"));

    let mut items: Vec<ImportItem> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut seen_meta: HashSet<String> = HashSet::new();

    for row in records.iter().skip(1) {
        if items.len() >= LIMIT {
            break;
        }
        let title = row
            .get(title_col)
            .map(|s| clean_spotify_text(s))
            .unwrap_or_default();
        if title.is_empty() {
            continue;
        }
        let raw_artist = row.get(artist_col).map(String::as_str).unwrap_or("");
        let artist = raw_artist
            .split(';')
            .map(clean_spotify_text)
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(", ");
        let duration_sec = dur_col
            .and_then(|c| row.get(c))
            .and_then(|v| v.trim().parse::<f64>().ok())
            .filter(|d| d.is_finite() && *d > 0.0)
            .map(|d| if dur_is_ms || d > 10_000.0 { d / 1000.0 } else { d })
            .unwrap_or(0.0);
        let sp_id = uri_col
            .and_then(|c| row.get(c))
            .and_then(|v| extract_spotify_id_from_csv_cell(v))
            .or_else(|| {
                id_col
                    .and_then(|c| row.get(c))
                    .and_then(|v| extract_spotify_id_from_csv_cell(v))
            });

        if let Some(ref id) = sp_id {
            if !seen_ids.insert(id.clone()) {
                continue;
            }
        }
        let meta_key = track_dedup_key(&artist, &title);
        if !meta_key.is_empty() && !seen_meta.insert(meta_key) {
            continue;
        }
        let track = sp_id.map(|id| {
            make_spotify_track(id, title.clone(), artist.clone(), None, duration_sec)
        });
        items.push(ImportItem {
            title,
            artist,
            duration_sec,
            track,
        });
    }

    if items.is_empty() {
        return None;
    }
    Some(ImportList {
        service: "spotify".into(),
        name: "Spotify".into(),
        items,
    })
}

/// Parses a plain-text track list ("Artist — Title", "1. Artist - Title", Exportify CSV, or TSV/CSV rows)
/// so users with private VK profiles (or exports from any service) can paste or upload a list.
fn parse_text_tracklist(input: &str) -> Option<ImportList> {
    if let Some(csv_list) = parse_exportify_csv(input) {
        return Some(csv_list);
    }
    let mut items: Vec<ImportItem> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let lines: Vec<&str> = input.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    if lines.is_empty() {
        return None;
    }
    for raw in &lines {
        if items.len() >= LIMIT {
            break;
        }
        // Skip common CSV headers / M3U comments.
        if raw.starts_with('#') {
            continue;
        }
        let lower = raw.to_lowercase();
        if lower == "artist,title" || lower == "artist;title" || lower == "исполнитель,название" {
            continue;
        }
        // Strip leading numbering like "1. " or "04) ".
        let mut line = *raw;
        let digits = line.bytes().take_while(|b| b.is_ascii_digit()).count();
        if digits > 0 && digits <= 4 {
            let after = &line[digits..];
            if let Some(stripped) = after.strip_prefix(". ").or_else(|| after.strip_prefix(") ")) {
                line = stripped.trim();
            }
        }
        let pair = line
            .split_once(" — ")
            .or_else(|| line.split_once(" – "))
            .or_else(|| line.split_once(" - "))
            .or_else(|| line.split_once('\t'))
            .or_else(|| line.split_once('—'))
            .or_else(|| line.split_once('–'));
        if let Some((a, t)) = pair {
            let artist = a.trim().trim_matches('"').to_string();
            let title = t.trim().trim_matches('"').to_string();
            if !artist.is_empty() && !title.is_empty() && artist.len() <= 140 && title.len() <= 200 {
                let key = track_dedup_key(&artist, &title);
                if key.is_empty() || seen.insert(key) {
                    items.push(ImportItem {
                        title,
                        artist,
                        duration_sec: 0.0,
                        track: None,
                    });
                }
            }
        }
    }
    if items.is_empty() {
        return None;
    }
    Some(ImportList {
        service: "text".into(),
        name: "Импорт из списка".into(),
        items,
    })
}

fn map_super_sub_char(ch: char) -> Option<char> {
    match ch {
        'ᵃ' => Some('a'), 'ᵇ' => Some('b'), 'ᶜ' => Some('c'), 'ᵈ' => Some('d'),
        'ᵉ' => Some('e'), 'ᶠ' => Some('f'), 'ᵍ' => Some('g'), 'ʰ' => Some('h'),
        'ⁱ' => Some('i'), 'ʲ' => Some('j'), 'ᵏ' => Some('k'), 'ˡ' => Some('l'),
        'ᵐ' => Some('m'), 'ⁿ' => Some('n'), 'ᵒ' => Some('o'), 'ᵖ' => Some('p'),
        'ʳ' => Some('r'), 'ˢ' => Some('s'), 'ᵗ' => Some('t'), 'ᵘ' => Some('u'),
        'ᵛ' => Some('v'), 'ʷ' => Some('w'), 'ˣ' => Some('x'), 'ʸ' => Some('y'),
        'ᶻ' => Some('z'),
        'ₐ' => Some('a'), 'ₑ' => Some('e'), 'ₕ' => Some('h'), 'ᵢ' => Some('i'),
        'ⱼ' => Some('j'), 'ₖ' => Some('k'), 'ₗ' => Some('l'), 'ₘ' => Some('m'),
        'ₙ' => Some('n'), 'ₒ' => Some('o'), 'ₚ' => Some('p'), 'ᵣ' => Some('r'),
        'ₛ' => Some('s'), 'ₜ' => Some('t'), 'ᵤ' => Some('u'), 'ᵥ' => Some('v'),
        'ₓ' => Some('x'),
        '⁰' | '₀' => Some('0'), '¹' | '₁' => Some('1'), '²' | '₂' => Some('2'),
        '³' | '₃' => Some('3'), '⁴' | '₄' => Some('4'), '⁵' | '₅' => Some('5'),
        '⁶' | '₆' => Some('6'), '⁷' | '₇' => Some('7'), '⁸' | '₈' => Some('8'),
        '⁹' | '₉' => Some('9'),
        'ℎ' => Some('h'), 'ℊ' => Some('g'), 'ℓ' => Some('l'), 'ℴ' => Some('o'),
        'ℯ' => Some('e'), 'ᴊ' => Some('j'), 'ᴜ' => Some('u'), 'ꜱ' => Some('s'),
        'ᴛ' => Some('t'), 'ᴍ' => Some('m'), 'ᴏ' => Some('o'), 'ɴ' => Some('n'),
        'ɪ' => Some('i'), 'ᴋ' => Some('k'), 'ᴀ' => Some('a'), 'ᴅ' => Some('d'),
        'ʟ' => Some('l'), 'ᴄ' => Some('c'), 'ʀ' => Some('r'), 'ᴇ' => Some('e'),
        'ᴠ' => Some('v'), 'ᴡ' => Some('w'), 'ʏ' => Some('y'), 'ᴢ' => Some('z'),
        'ʙ' => Some('b'), 'ꜰ' => Some('f'), 'ɢ' => Some('g'), 'ʜ' => Some('h'),
        'ᴘ' => Some('p'), '𝒬' => Some('q'), '𝒫' => Some('p'),
        _ => None,
    }
}

fn is_combining_mark(ch: char) -> bool {
    let cp = ch as u32;
    (0x0300..=0x036F).contains(&cp)
        || (0x1AB0..=0x1AFF).contains(&cp)
        || (0x1DC0..=0x1DFF).contains(&cp)
        || (0x20D0..=0x20FF).contains(&cp)
        || (0xFE20..=0xFE2F).contains(&cp)
}

fn fold_diacritics_and_lower(s: &str) -> String {
    let raw_chars: Vec<char> = s.chars().collect();
    let mut out = String::with_capacity(s.len());
    for (idx, &raw_ch) in raw_chars.iter().enumerate() {
        if matches!(
            raw_ch,
            '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{200E}' | '\u{200F}' | '\u{FEFF}' | '\u{2060}'
        ) {
            continue;
        }
        if raw_ch == '\u{3000}'
            || raw_ch == '\u{00a0}'
            || raw_ch == '\u{3164}'
            || raw_ch == '\u{FFA0}'
            || raw_ch == '\u{072B}'
        {
            out.push(' ');
            continue;
        }
        if raw_ch == '\u{1438}' {
            out.push('<');
            continue;
        }
        let cp = raw_ch as u32;
        if (0x13000..=0x1342F).contains(&cp)
            || (0x10C00..=0x10C4F).contains(&cp)
            || (0x0B66..=0x0B6F).contains(&cp)
        {
            out.push(' ');
            continue;
        }
        if raw_ch == '\u{0CCB}' {
            let prev_kannada = idx
                .checked_sub(1)
                .and_then(|j| raw_chars.get(j))
                .is_some_and(|c| ('\u{0C80}'..='\u{0CCF}').contains(c));
            if !prev_kannada {
                out.push(' ');
                continue;
            }
        }
        if (0x1D400..=0x1D6A3).contains(&cp) {
            out.push((b'a' + ((cp - 0x1D400) % 26) as u8) as char);
            continue;
        }
        if (0x1D7CE..=0x1D7FF).contains(&cp) {
            out.push((b'0' + ((cp - 0x1D7CE) % 10) as u8) as char);
            continue;
        }
        if raw_ch == 'ᶻ' {
            let prev_normal = idx
                .checked_sub(1)
                .and_then(|j| raw_chars.get(j))
                .is_some_and(|c| c.is_alphanumeric() && map_super_sub_char(*c).is_none());
            let next_not_super = raw_chars
                .get(idx + 1)
                .is_none_or(|c| map_super_sub_char(*c).is_none());
            if prev_normal && next_not_super {
                out.push(' ');
                continue;
            }
        }
        if let Some(m) = map_super_sub_char(raw_ch) {
            out.push(m);
            continue;
        }
        let ch_mapped = if (0xFF01..=0xFF5E).contains(&cp) {
            ((cp - 0xFF01 + 0x21) as u8) as char
        } else {
            raw_ch
        };
        if ch_mapped == 'u' {
            let prev_cyr = idx
                .checked_sub(1)
                .and_then(|j| raw_chars.get(j))
                .is_some_and(|c| ('\u{0400}'..='\u{04FF}').contains(c));
            let next_cyr = raw_chars
                .get(idx + 1)
                .is_some_and(|c| ('\u{0400}'..='\u{04FF}').contains(c));
            if prev_cyr || next_cyr {
                out.push('и');
                continue;
            }
        }
        for ch in ch_mapped.to_lowercase() {
            if is_combining_mark(ch) {
                continue;
            }
            match ch {
                'ё' => out.push('е'),
                'á' | 'à' | 'â' | 'ä' | 'ã' | 'å' | 'ā' | 'ă' | 'ą' => out.push('a'),
                'é' | 'è' | 'ê' | 'ë' | 'ē' | 'ĕ' | 'ė' | 'ę' | 'ě' => out.push('e'),
                'í' | 'ì' | 'î' | 'ï' | 'ĩ' | 'ī' | 'ĭ' | 'į' | 'ı' => out.push('i'),
                'ó' | 'ò' | 'ô' | 'ö' | 'õ' | 'ø' | 'ō' | 'ŏ' | 'ő' => out.push('o'),
                'ú' | 'ù' | 'û' | 'ü' | 'ũ' | 'ū' | 'ŭ' | 'ů' | 'ű' | 'ų' => out.push('u'),
                'ý' | 'ÿ' | 'ŷ' => out.push('y'),
                'ñ' | 'ń' | 'ņ' | 'ň' => out.push('n'),
                'ç' | 'ć' | 'ĉ' | 'ċ' | 'č' => out.push('c'),
                'ś' | 'ŝ' | 'ş' | 'š' | 'ș' => out.push('s'),
                'ź' | 'ż' | 'ž' => out.push('z'),
                'ł' | 'ĺ' | 'ļ' | 'ľ' | 'ŀ' => out.push('l'),
                'ŕ' | 'ŗ' | 'ř' => out.push('r'),
                'ď' | 'đ' | 'ð' => out.push('d'),
                'ğ' | 'ĝ' | 'ġ' | 'ģ' => out.push('g'),
                'ĥ' | 'ħ' => out.push('h'),
                'ķ' => out.push('k'),
                'ţ' | 'ť' | 'ŧ' | 'ț' => out.push('t'),
                'ŵ' => out.push('w'),
                'ß' => out.push_str("ss"),
                'æ' => out.push_str("ae"),
                'œ' => out.push_str("oe"),
                'þ' => out.push_str("th"),
                c => out.push(c),
            }
        }
    }
    out
}

fn apply_smart_leet(folded: &str) -> String {
    let chars: Vec<char> = folded.chars().collect();
    let mut out = String::with_capacity(folded.len());
    for (i, &ch) in chars.iter().enumerate() {
        let prev = i.checked_sub(1).and_then(|j| chars.get(j)).copied();
        let next = chars.get(i + 1).copied();
        let prev_alpha = prev.is_some_and(char::is_alphabetic);
        let next_alpha = next.is_some_and(char::is_alphabetic);
        match ch {
            '$' => {
                if prev_alpha || next_alpha || prev == Some('$') {
                    out.push('s');
                }
            }
            '@' => {
                if prev_alpha && next_alpha {
                    out.push('a');
                }
            }
            '!' => {
                if prev_alpha && next_alpha {
                    out.push('i');
                }
            }
            '0' if prev_alpha || next_alpha => out.push('o'),
            '3' if prev_alpha || next_alpha => out.push('e'),
            '1' if prev_alpha || next_alpha => out.push('i'),
            c => out.push(c),
        }
    }
    out
}

fn norm(s: &str) -> String {
    fold_diacritics_and_lower(s)
        .chars()
        .filter(|c| c.is_alphanumeric())
        .collect()
}

fn is_non_variant_content_flag(s: &str) -> bool {
    let l = s.trim().to_lowercase().replace('ё', "е");
    matches!(
        l.as_str(),
        "explicit"
            | "clean"
            | "explicit version"
            | "clean version"
            | "censored"
            | "radio clean"
    )
}

fn append_version_if_missing(title: &str, version: &str) -> String {
    let t = title.trim();
    let v = version.trim();
    if v.is_empty() || is_non_variant_content_flag(v) {
        return t.to_string();
    }
    let tl = t.to_lowercase().replace('ё', "е");
    let vl = v.to_lowercase().replace('ё', "е");
    let tn = norm(t);
    let vn = norm(v);
    if tl.contains(&vl) || (!vn.is_empty() && tn.contains(&vn)) {
        t.to_string()
    } else {
        format!("{t} ({v})")
    }
}

fn split_words_preserve_dot(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in s.chars() {
        if ch.is_alphanumeric() || ch == '.' {
            cur.push(ch);
        } else if !cur.is_empty() {
            let trimmed = cur.trim_matches('.');
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
            cur.clear();
        }
    }
    if !cur.is_empty() {
        let trimmed = cur.trim_matches('.');
        if !trimmed.is_empty() {
            out.push(trimmed.to_string());
        }
    }
    out
}

fn is_speed_multiplier_tok(tok: &str) -> bool {
    let t = tok.replace('х', "x");
    if let Some(num) = t.strip_prefix('x').or_else(|| t.strip_suffix('x')) {
        if let Ok(v) = num.parse::<f64>() {
            return (1.15..=2.0).contains(&v);
        }
    }
    false
}

fn extract_bracketed_segments(low: &str) -> Vec<String> {
    let mut segs = Vec::new();
    for (open, close) in [('(', ')'), ('[', ']'), ('{', '}')] {
        let mut rest = low;
        while let Some(a) = rest.find(open) {
            let after = &rest[a + open.len_utf8()..];
            if let Some(b) = after.find(close) {
                segs.push(after[..b].to_string());
                rest = &after[b + close.len_utf8()..];
            } else {
                break;
            }
        }
    }
    segs
}

fn is_part_or_vol_bracket(seg: &str) -> bool {
    let toks = split_words_preserve_dot(seg);
    if toks.len() != 2 {
        return false;
    }
    let kind_ok = matches!(toks[0].as_str(), "part" | "pt" | "vol" | "volume");
    let num_ok = toks[1].chars().all(|c| c.is_ascii_digit())
        || matches!(
            toks[1].as_str(),
            "i" | "ii" | "iii" | "iv" | "v" | "vi" | "vii" | "viii" | "ix" | "x"
                | "one" | "two" | "three" | "four" | "five" | "six" | "seven" | "eight" | "nine" | "ten"
        );
    kind_ok && num_ok
}

fn strip_bracket_pair(s: &str, open: char, close: char) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(a) = rest.find(open) {
        out.push_str(&rest[..a]);
        let after = &rest[a + open.len_utf8()..];
        if let Some(b) = after.find(close) {
            let inner = &after[..b];
            out.push(' ');
            if is_part_or_vol_bracket(inner) {
                out.push_str(inner);
                out.push(' ');
            }
            rest = &after[b + close.len_utf8()..];
        } else {
            out.push_str(&rest[a..]);
            return out;
        }
    }
    out.push_str(rest);
    out
}

fn strip_brackets(low: &str) -> String {
    let s1 = strip_bracket_pair(low, '(', ')');
    let s2 = strip_bracket_pair(&s1, '[', ']');
    strip_bracket_pair(&s2, '{', '}')
}

/// Extracts canonical sorted unique variant family tags from a track title.
fn extract_variant_tags(title: &str) -> Vec<&'static str> {
    let low = fold_diacritics_and_lower(title);
    let tokens = split_words_preserve_dot(&low);
    let mut tags: Vec<&'static str> = Vec::new();
    let mut add = |tag: &'static str| {
        if !tags.contains(&tag) {
            tags.push(tag);
        }
    };

    let has_bigram = |toks: &[String], a: &str, b: &str| -> bool {
        toks.windows(2).any(|w| w[0] == a && w[1] == b)
    };

    for (idx, tok) in tokens.iter().enumerate() {
        let s = tok.as_str();
        if matches!(s, "speedup" | "spedup" | "спидап" | "nightcore" | "найткор")
            || s.starts_with("ускор")
            || s.ends_with("speedup")
            || s.ends_with("spedup")
            || s.ends_with("nightcore")
            || is_speed_multiplier_tok(s)
        {
            add("sped_up");
        }
        if matches!(s, "slowed" | "chopped" | "screwed" | "432hz" | "528hz")
            || s.starts_with("замедл")
            || s.ends_with("slowed")
        {
            add("slowed");
        }
        if matches!(s, "reverb" | "reverbed") || s.starts_with("реверб") {
            add("reverb");
        }
        if matches!(
            s,
            "remix" | "rmx" | "bootleg" | "бутлег" | "phonk" | "фонк" | "hardstyle" | "хардстайл" | "mashup" | "мэшап"
        ) || s.starts_with("ремикс")
            || s.ends_with("remix")
            || s.ends_with("bootleg")
            || s.ends_with("mashup")
            || s.ends_with("ремикс")
        {
            add("remix");
        }
        if s == "acoustic" || s.starts_with("акуст") {
            add("acoustic");
        }
        if s == "лайв" {
            add("live");
        }
        if matches!(s, "instrumental" | "минус" | "минусовка" | "playalong" | "drumless")
            || s.starts_with("инструмент")
        {
            add("instrumental");
        }
        if matches!(s, "karaoke" | "караоке") {
            add("karaoke");
        }
        if matches!(s, "8d" | "8д") {
            add("8d");
        }
        if matches!(s, "кавер") {
            add("cover");
        }
        if matches!(s, "эдит") {
            add("extended");
        }
        if matches!(s, "bassboost" | "bassboosted" | "бассбуст" | "басбуст") {
            add("bass");
        }
        if idx > 0 && idx + 1 == tokens.len() {
            let prev = tokens[idx - 1].as_str();
            match s {
                "flip" | "vip" | "jersey" => add("remix"),
                "live" => add("live"),
                "piano" | "пиано" => add("piano"),
                "cover"
                    if !matches!(
                        prev,
                        "my" | "your" | "his" | "her" | "our" | "their" | "a" | "the" | "under" | "take"
                    ) =>
                {
                    add("cover")
                }
                "extended" | "edit" => add("extended"),
                _ => {}
            }
        }
    }

    if has_bigram(&tokens, "speed", "up")
        || has_bigram(&tokens, "sped", "up")
        || has_bigram(&tokens, "спид", "ап")
        || has_bigram(&tokens, "fast", "version")
        || has_bigram(&tokens, "fast", "ver")
        || has_bigram(&tokens, "pitch", "up")
        || has_bigram(&tokens, "pitched", "up")
    {
        add("sped_up");
    }
    if has_bigram(&tokens, "slowed", "down")
        || has_bigram(&tokens, "slow", "version")
        || has_bigram(&tokens, "pitch", "down")
        || has_bigram(&tokens, "pitched", "down")
        || has_bigram(&tokens, "432", "hz")
        || has_bigram(&tokens, "528", "hz")
    {
        add("slowed");
    }
    if has_bigram(&tokens, "play", "along")
        || has_bigram(&tokens, "backing", "track")
        || has_bigram(&tokens, "minus", "one")
    {
        add("instrumental");
    }
    if has_bigram(&tokens, "jersey", "club")
        || has_bigram(&tokens, "jersey", "mix")
        || has_bigram(&tokens, "vip", "mix")
        || has_bigram(&tokens, "mash", "up")
    {
        add("remix");
    }
    if has_bigram(&tokens, "live", "version")
        || has_bigram(&tokens, "live", "session")
        || has_bigram(&tokens, "live", "at")
        || has_bigram(&tokens, "live", "in")
        || has_bigram(&tokens, "live", "from")
    {
        add("live");
    }
    if has_bigram(&tokens, "piano", "version")
        || has_bigram(&tokens, "piano", "cover")
        || has_bigram(&tokens, "piano", "solo")
    {
        add("piano");
    }
    if has_bigram(&tokens, "cover", "by")
        || has_bigram(&tokens, "piano", "cover")
        || has_bigram(&tokens, "acoustic", "cover")
        || has_bigram(&tokens, "guitar", "cover")
        || has_bigram(&tokens, "vocal", "cover")
    {
        add("cover");
    }
    if has_bigram(&tokens, "radio", "edit")
        || has_bigram(&tokens, "club", "mix")
        || has_bigram(&tokens, "extended", "mix")
        || has_bigram(&tokens, "extended", "version")
        || has_bigram(&tokens, "extended", "edit")
        || has_bigram(&tokens, "tiktok", "edit")
        || has_bigram(&tokens, "original", "mix")
    {
        add("extended");
    }
    if has_bigram(&tokens, "bass", "boosted")
        || has_bigram(&tokens, "bass", "boost")
        || has_bigram(&tokens, "басс", "буст")
        || has_bigram(&tokens, "бас", "буст")
    {
        add("bass");
    }
    if has_bigram(&tokens, "8d", "audio") {
        add("8d");
    }

    for seg in extract_bracketed_segments(&low) {
        let seg_toks = split_words_preserve_dot(&seg);
        for tok in &seg_toks {
            match tok.as_str() {
                "flip" | "vip" | "jersey" => add("remix"),
                "live" => add("live"),
                "piano" | "пиано" | "фортепиано" => add("piano"),
                "cover" => add("cover"),
                "extended" | "edit" => add("extended"),
                _ => {}
            }
        }
    }

    let no_br = strip_brackets(&low);
    // Mashup pattern: "Artist A - Song A x Artist B - Song B"
    for sep in [" - ", " — ", " – "] {
        if let Some((_, after_first)) = no_br.split_once(sep) {
            if after_first.contains(" x ") || after_first.contains(" × ") {
                if after_first.contains(" - ") || after_first.contains(" — ") || after_first.contains(" – ") {
                    add("remix");
                }
            }
            break;
        }
    }
    for sep in [" - ", " — ", " – ", " | ", " / "] {
        if let Some((_, tail)) = no_br.rsplit_once(sep) {
            let tail_toks = split_words_preserve_dot(tail);
            if let Some(last) = tail_toks.last() {
                if tail_toks.len() <= 3 {
                    match last.as_str() {
                        "flip" | "vip" | "jersey" => add("remix"),
                        "live" => add("live"),
                        "piano" | "пиано" => add("piano"),
                        "cover" => add("cover"),
                        "extended" | "edit" => add("extended"),
                        _ => {}
                    }
                }
            }
        }
    }

    tags.sort_unstable();
    tags
}

fn is_qualifier_tail(tail: &str) -> bool {
    if !extract_variant_tags(tail).is_empty() {
        return true;
    }
    let toks = split_words_preserve_dot(tail);
    if toks.is_empty() || toks.len() > 5 {
        return false;
    }
    toks.iter().any(|w| {
        matches!(
            w.as_str(),
            "remaster"
                | "remastered"
                | "official"
                | "audio"
                | "video"
                | "lyrics"
                | "lyric"
                | "hq"
                | "hd"
                | "4k"
                | "explicit"
                | "clean"
                | "single"
                | "bonus"
                | "deluxe"
                | "version"
                | "ver"
                | "версия"
                | "live"
                | "edit"
                | "mix"
                | "cover"
                | "piano"
                | "extended"
                | "vip"
                | "flip"
                | "radio"
                | "club"
                | "visualizer"
                | "visualiser"
                | "клип"
                | "премьера"
                | "edition"
                | "album"
                | "track"
                | "original"
                | "anniversary"
                | "reissue"
        ) || w.starts_with("remaster")
            || w.starts_with("ремастер")
    })
}

fn is_unambiguous_variant_or_noise_tok(s: &str) -> bool {
    matches!(
        s,
        "speedup"
            | "spedup"
            | "спидап"
            | "nightcore"
            | "найткор"
            | "slowed"
            | "chopped"
            | "screwed"
            | "reverb"
            | "reverbed"
            | "remix"
            | "rmx"
            | "bootleg"
            | "бутлег"
            | "phonk"
            | "фонк"
            | "hardstyle"
            | "хардстайл"
            | "mashup"
            | "мэшап"
            | "acoustic"
            | "лайв"
            | "instrumental"
            | "минус"
            | "минусовка"
            | "karaoke"
            | "караоке"
            | "8d"
            | "8д"
            | "кавер"
            | "эдит"
            | "bassboost"
            | "bassboosted"
            | "бассбуст"
            | "басбуст"
            | "remastered"
            | "remaster"
            | "ремастер"
            | "explicit"
            | "hq"
            | "hd"
            | "4k"
            | "lyrics"
            | "lyric"
            | "official"
            | "visualizer"
            | "visualiser"
            | "премьера"
            | "клип"
    ) || s.starts_with("ускор")
        || s.starts_with("замедл")
        || s.starts_with("реверб")
        || s.starts_with("ремикс")
        || s.starts_with("акуст")
        || s.starts_with("инструмент")
        || s.starts_with("ремастер")
        || is_speed_multiplier_tok(s)
}

fn is_trailing_qualifier_tok(s: &str) -> bool {
    matches!(
        s,
        "live"
            | "cover"
            | "piano"
            | "пиано"
            | "edit"
            | "extended"
            | "flip"
            | "vip"
            | "jersey"
            | "version"
            | "ver"
            | "версия"
            | "audio"
            | "video"
            | "mix"
            | "clean"
            | "music"
    )
}

fn strip_leading_track_num(s: &str) -> &str {
    let trimmed = s.trim_start();
    let bytes = trimmed.as_bytes();
    let mut digits = 0usize;
    while digits < bytes.len() && digits < 3 && bytes[digits].is_ascii_digit() {
        digits += 1;
    }
    if (1..=2).contains(&digits) && bytes.get(digits) == Some(&b'.') {
        let rest = &trimmed[digits + 1..];
        if rest.starts_with(char::is_whitespace) {
            let after = rest.trim_start();
            if !after.is_empty() {
                return after;
            }
        }
    }
    trimmed
}

fn base_title_clean(title: &str) -> String {
    let low = fold_diacritics_and_lower(title);
    let mut t = strip_leading_track_num(&strip_brackets(&low)).to_string();
    for cut in [
        " feat.",
        " feat ",
        " ft.",
        " ft ",
        " featuring ",
        " при уч.",
        " при уч ",
        " w/ ",
        " w/",
        " prod.",
        " prod by ",
        " prod ",
    ] {
        if let Some(i) = t.find(cut) {
            if !t[..i].trim().is_empty() {
                t.truncate(i);
            }
        }
    }
    let mut s = t.as_str();
    for _ in 0..16 {
        let mut stripped = false;
        for sep in [" - ", " — ", " – ", " | ", " / "] {
            if let Some((left, right)) = s.rsplit_once(sep) {
                let left_tr = left.trim();
                if !left_tr.is_empty() && is_qualifier_tail(right.trim()) {
                    s = left_tr;
                    stripped = true;
                    break;
                }
            }
        }
        if !stripped {
            break;
        }
    }

    let raw_toks = split_words_preserve_dot(s);
    if raw_toks.is_empty() {
        return String::new();
    }

    let mut kept: Vec<String> = Vec::with_capacity(raw_toks.len());
    let mut i = 0;
    while i < raw_toks.len() {
        let cur = raw_toks[i].as_str();
        if i + 2 < raw_toks.len() {
            let b = raw_toks[i + 1].as_str();
            let c = raw_toks[i + 2].as_str();
            if (cur == "official" && b == "music" && c == "video")
                || (cur == "tik" && b == "tok" && c == "edit")
                || (matches!(cur, "slowed" | "sped" | "speed")
                    && matches!(b, "and" | "n" | "plus")
                    && matches!(c, "reverb" | "reverbed" | "slowed"))
            {
                i += 3;
                continue;
            }
        }
        if i + 1 < raw_toks.len() {
            let nxt = raw_toks[i + 1].as_str();
            let is_pair = matches!(
                (cur, nxt),
                ("speed", "up")
                    | ("sped", "up")
                    | ("спид", "ап")
                    | ("fast", "version")
                    | ("fast", "ver")
                    | ("slowed", "down")
                    | ("slow", "version")
                    | ("jersey", "club")
                    | ("jersey", "mix")
                    | ("vip", "mix")
                    | ("mash", "up")
                    | ("live", "version")
                    | ("live", "session")
                    | ("piano", "version")
                    | ("piano", "cover")
                    | ("acoustic", "cover")
                    | ("radio", "edit")
                    | ("club", "mix")
                    | ("extended", "mix")
                    | ("extended", "version")
                    | ("extended", "edit")
                    | ("tiktok", "edit")
                    | ("bass", "boosted")
                    | ("bass", "boost")
                    | ("басс", "буст")
                    | ("бас", "буст")
                    | ("8d", "audio")
                    | ("official", "audio")
                    | ("official", "video")
                    | ("lyric", "video")
                    | ("lyrics", "video")
                    | ("music", "video")
            );
            if is_pair {
                i += 2;
                continue;
            }
        }
        if is_unambiguous_variant_or_noise_tok(cur) {
            i += 1;
            continue;
        }
        kept.push(raw_toks[i].clone());
        i += 1;
    }

    while kept.len() > 1 && kept.last().is_some_and(|w| is_trailing_qualifier_tok(w)) {
        kept.pop();
    }

    if kept.is_empty() {
        raw_toks.join(" ")
    } else {
        kept.join(" ")
    }
}

fn norm_words(s: &str) -> String {
    let low = s.to_lowercase().replace('ё', "е");
    let mut out = String::with_capacity(low.len());
    let mut prev_space = true;
    for ch in low.chars() {
        if ch.is_alphanumeric() {
            out.push(ch);
            prev_space = false;
        } else if !prev_space {
            out.push(' ');
            prev_space = true;
        }
    }
    out.trim().to_string()
}

fn track_dedup_key(artist: &str, title: &str) -> String {
    let a_alnum = norm_words(artist);
    let b_alnum = norm_words(&base_title_clean(title));
    let a = if !a_alnum.is_empty() {
        a_alnum
    } else {
        artist.trim().to_lowercase().split_whitespace().collect::<Vec<_>>().join(" ")
    };
    let b = if !b_alnum.is_empty() {
        b_alnum
    } else {
        title.trim().to_lowercase().split_whitespace().collect::<Vec<_>>().join(" ")
    };
    if a.is_empty() && b.is_empty() {
        return String::new();
    }
    let vars = extract_variant_tags(title);
    format!("{a}::{b}::{}", vars.join(","))
}

fn ru_to_lat(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            'а' => out.push('a'),
            'б' => out.push('b'),
            'в' => out.push('v'),
            'г' => out.push('g'),
            'д' => out.push('d'),
            'е' | 'ё' => out.push('e'),
            'ж' => out.push_str("zh"),
            'з' => out.push('z'),
            'и' | 'й' => out.push('i'),
            'к' => out.push('k'),
            'л' => out.push('l'),
            'м' => out.push('m'),
            'н' => out.push('n'),
            'о' => out.push('o'),
            'п' => out.push('p'),
            'р' => out.push('r'),
            'с' => out.push('s'),
            'т' => out.push('t'),
            'у' => out.push('u'),
            'ф' => out.push('f'),
            'х' => out.push('h'),
            'ц' => out.push_str("ts"),
            'ч' => out.push_str("ch"),
            'ш' => out.push_str("sh"),
            'щ' => out.push_str("shch"),
            'ъ' | 'ь' => {}
            'ы' => out.push('y'),
            'э' => out.push('e'),
            'ю' => out.push_str("yu"),
            'я' => out.push_str("ya"),
            c => out.push(c),
        }
    }
    out
}

fn text_matches(hay: &str, needle: &str) -> bool {
    if hay.is_empty() || needle.is_empty() {
        return false;
    }
    if hay.contains(needle) {
        return true;
    }
    let hay_l = ru_to_lat(hay);
    let needle_l = ru_to_lat(needle);
    !needle_l.is_empty() && hay_l.contains(needle_l.as_str())
}

fn pre_norm_title(s: &str) -> String {
    let folded = apply_smart_leet(&fold_diacritics_and_lower(s));
    let has_cyrillic = folded.chars().any(|c| ('\u{0400}'..='\u{04FF}').contains(&c));
    let mut out = String::with_capacity(folded.len() + 8);
    for ch in folded.chars() {
        match ch {
            '\'' | '’' | '`' | 'ʹ' => {}
            '&' => out.push_str(if has_cyrillic { " и " } else { " and " }),
            c => out.push(c),
        }
    }
    out
}

fn roman_or_word_to_digit(tok: &str) -> Option<&'static str> {
    match tok {
        "i" | "one" => Some("1"),
        "ii" | "two" => Some("2"),
        "iii" | "three" => Some("3"),
        "iv" | "four" => Some("4"),
        "v" | "five" => Some("5"),
        "vi" | "six" => Some("6"),
        "vii" | "seven" => Some("7"),
        "viii" | "eight" => Some("8"),
        "ix" | "nine" => Some("9"),
        "x" | "ten" => Some("10"),
        _ => None,
    }
}

fn canon_title_tokens(s: &str) -> Vec<String> {
    let cleaned = base_title_clean(&pre_norm_title(s));
    let mut toks = Vec::new();
    let mut cur = String::new();
    for ch in cleaned.chars() {
        if ch.is_alphanumeric() {
            cur.push(ch);
        } else if !cur.is_empty() {
            toks.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        toks.push(cur);
    }
    for i in 0..toks.len() {
        match toks[i].as_str() {
            "pt" => toks[i] = "part".to_string(),
            "vol" => toks[i] = "volume".to_string(),
            _ => {}
        }
        if i > 0 && matches!(toks[i - 1].as_str(), "part" | "volume") {
            if let Some(d) = roman_or_word_to_digit(&toks[i]) {
                toks[i] = d.to_string();
            }
        }
    }
    toks
}

fn extract_part_vol_num(toks: &[String]) -> Option<(&str, &str)> {
    for w in toks.windows(2) {
        if matches!(w[0].as_str(), "part" | "volume")
            && !w[1].is_empty()
            && w[1].chars().all(|c| c.is_ascii_digit())
        {
            return Some((w[0].as_str(), w[1].as_str()));
        }
    }
    None
}

/// Strips what services add around a title: "(Official Video)", "[Lyrics]",
/// "feat. …", "- Remastered 2011", and variant qualifiers (which are scored
/// semantically via [`extract_variant_tags`]).
#[allow(dead_code)]
fn core_title(s: &str) -> String {
    canon_title_tokens(s).concat()
}

fn phonetic_norm(s: &str) -> String {
    let pre = apply_smart_leet(&fold_diacritics_and_lower(s));
    let lat: String = ru_to_lat(&pre)
        .chars()
        .filter(|c| c.is_alphanumeric())
        .collect();
    let folded = lat
        .replace("shch", "sch")
        .replace("tch", "ch")
        .replace("kh", "h")
        .replace("ks", "x")
        .replace("ck", "k")
        .replace("ph", "f")
        .replace("ee", "i")
        .replace("oo", "u")
        .replace("zh", "j");
    let chars: Vec<char> = folded.chars().collect();
    let mut out = String::with_capacity(chars.len());
    let mut prev: Option<char> = None;
    for (i, &ch) in chars.iter().enumerate() {
        let next = chars.get(i + 1).copied();
        let mapped = match ch {
            'y' => 'i',
            'w' => 'v',
            'c' if next != Some('h') => {
                if matches!(next, Some('e' | 'i' | 'y')) {
                    's'
                } else {
                    'k'
                }
            }
            c => c,
        };
        if prev != Some(mapped) {
            out.push(mapped);
            prev = Some(mapped);
        }
    }
    out
}

fn canonicalize_artist_numbers(s: &str) -> String {
    let folded = fold_diacritics_and_lower(s);
    let mut words: Vec<String> = Vec::new();
    let mut cur = String::new();
    for ch in folded.chars() {
        if ch.is_alphanumeric() || matches!(ch, '$' | '@' | '!') {
            cur.push(ch);
        } else if !cur.is_empty() {
            words.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        words.push(cur);
    }
    let mut out: Vec<String> = Vec::with_capacity(words.len());
    let mut i = 0;
    while i < words.len() {
        if i + 1 < words.len() && words[i] == "twenty" && words[i + 1] == "one" {
            out.push("21".to_string());
            i += 2;
            continue;
        }
        let repl = match words[i].as_str() {
            "twenty" => Some("20"),
            "thirty" => Some("30"),
            "forty" => Some("40"),
            "fifty" => Some("50"),
            "sixty" => Some("60"),
            "seventy" => Some("70"),
            "eighty" => Some("80"),
            "ninety" => Some("90"),
            _ => None,
        };
        if let Some(d) = repl {
            out.push(d.to_string());
        } else {
            out.push(words[i].clone());
        }
        i += 1;
    }
    out.join(" ")
}

fn artist_aliases(norm_key: &str) -> &'static [&'static str] {
    match norm_key {
        "элджей" | "eldzhey" => &["allj"],
        "allj" => &["элджей", "eldzhey"],
        "фараон" => &["pharaoh"],
        "pharaoh" => &["фараон"],
        "хаски" => &["husky"],
        "husky" => &["хаски"],
        "сплин" => &["splean"],
        "splean" => &["сплин"],
        "нойзмс" => &["noizemc"],
        "noizemc" => &["нойзмс"],
        "эндшпиль" => &["endspiel"],
        "endspiel" => &["эндшпиль"],
        "дельфин" => &["dolphin"],
        "dolphin" => &["дельфин"],
        "фейс" => &["face"],
        "face" => &["фейс"],
        "мэйбибэйби" => &["maybebaby"],
        "maybebaby" => &["мэйбибэйби"],
        "дедблонд" => &["deadblonde"],
        "deadblonde" => &["дедблонд"],
        "пирокинезис" => &["pyrokinesis"],
        "pyrokinesis" => &["пирокинезис"],
        "моргенштерн" | "morgenshtern" => &["morgenstern"],
        "morgenstern" => &["моргенштерн", "morgenshtern"],
        _ => &[],
    }
}

fn strip_channel_suffixes(artist: &str) -> String {
    let raw_trimmed = artist.trim();
    let pre_cut: String = {
        let mut kept: Vec<&str> = Vec::new();
        for tok in raw_trimmed.split_whitespace() {
            let is_ornament_start = tok.starts_with('#')
                || tok.starts_with('@')
                || tok.chars().any(|c| {
                    matches!(
                        c,
                        '⍣' | 'ೋ' | '𓇼' | '𓍢' | '༄' | '♡' | '♥' | '☆' | '★' | '♪' | '♫' | '✿'
                            | '❀' | '✦' | '✧' | '◆' | '◇'
                    )
                });
            if is_ornament_start && !kept.is_empty() {
                break;
            }
            kept.push(tok);
        }
        if kept.is_empty() {
            raw_trimmed.to_string()
        } else {
            kept.join(" ")
        }
    };
    let mut s = fold_diacritics_and_lower(&pre_cut);
    for (open, close) in [('(', ')'), ('[', ']'), ('『', '』'), ('【', '】')] {
        if let Some(pos) = s.find(open) {
            let before = s[..pos].trim();
            if !before.is_empty() && s[pos..].contains(close) {
                if let Some(end_rel) = s[pos..].find(close) {
                    let after = s[pos + end_rel + close.len_utf8()..].trim();
                    s = if after.is_empty() {
                        before.to_string()
                    } else {
                        format!("{before} {after}")
                    };
                }
            }
        }
    }
    if let Some(first_word) = s.split_whitespace().next() {
        if !first_word.starts_with('#') && !first_word.starts_with('@') {
            let kept: Vec<&str> = s
                .split_whitespace()
                .take_while(|w| !w.starts_with('#') && !w.starts_with('@'))
                .collect();
            if !kept.is_empty() {
                s = kept.join(" ");
            }
        }
    }
    loop {
        let before = s.clone();
        s = s
            .trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '-' | '—' | '–' | '|' | '•'))
            .to_string();
        for suf in [
            " - topic",
            " topic",
            " official music",
            " official channel",
            " official video",
            " official audio",
            " official",
            " original soundtrack",
            " soundtrack",
            " ost",
            " throwaways",
            " reuploads",
            " reupload",
            " archive",
            " vault",
            " music",
            " records",
            " recordings",
            " tv",
        ] {
            if s.len() > suf.len() + 1 && s.ends_with(suf) {
                s.truncate(s.len() - suf.len());
                break;
            }
        }
        if s.len() > 5 && s.ends_with("vevo") {
            s.truncate(s.len() - 4);
        }
        s = s
            .trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '-' | '—' | '–'))
            .to_string();
        if s == before {
            break;
        }
    }
    s
}

fn has_archive_alias_suffix(artist: &str) -> Option<String> {
    let low = fold_diacritics_and_lower(artist.trim());
    for suf in [" archive", " vault", " throwaways", " reuploads", " reupload"] {
        if low.len() > suf.len() + 2 && low.ends_with(suf) {
            let stem = low[..low.len() - suf.len()].trim();
            if !stem.is_empty() {
                return Some(stem.to_string());
            }
        }
    }
    None
}

fn strip_silent_trailing_e(p: &str) -> Option<&str> {
    if p.len() >= 6 && p.ends_with('e') {
        let prev = p.as_bytes()[p.len() - 2];
        if !matches!(prev, b'a' | b'e' | b'i' | b'o' | b'u') {
            return Some(&p[..p.len() - 1]);
        }
    }
    None
}

fn meaningful_tokens(toks: &[String]) -> Vec<String> {
    if toks.len() <= 1 {
        return toks.to_vec();
    }
    let filtered: Vec<String> = toks
        .iter()
        .filter(|t| t.chars().count() >= 2 || t.as_str() == "u" || t.chars().all(|c| c.is_ascii_digit()))
        .cloned()
        .collect();
    if filtered.is_empty() {
        toks.to_vec()
    } else {
        filtered
    }
}

fn edit_distance_le_1(a: &str, b: &str) -> bool {
    let ac: Vec<char> = a.chars().collect();
    let bc: Vec<char> = b.chars().collect();
    let (n, m) = (ac.len(), bc.len());
    if n.abs_diff(m) > 1 {
        return false;
    }
    let mut i = 0;
    let mut j = 0;
    let mut edits = 0;
    while i < n && j < m {
        if ac[i] == bc[j] {
            i += 1;
            j += 1;
        } else {
            edits += 1;
            if edits > 1 {
                return false;
            }
            if n > m {
                i += 1;
            } else if m > n {
                j += 1;
            } else {
                i += 1;
                j += 1;
            }
        }
    }
    if i < n || j < m {
        edits += 1;
    }
    edits <= 1
}

fn title_token_matches(w: &str, g: &str) -> bool {
    if w == g {
        return true;
    }
    if matches!(
        (w, g),
        ("u", "you")
            | ("you", "u")
            | ("ur", "your")
            | ("your", "ur")
            | ("ur", "youre")
            | ("youre", "ur")
            | ("your", "youre")
            | ("youre", "your")
    ) {
        return true;
    }
    let wl = ru_to_lat(w);
    let gl = ru_to_lat(g);
    if !wl.is_empty() && wl == gl {
        return true;
    }
    let wp = phonetic_norm(w);
    let gp = phonetic_norm(g);
    if wp.len() >= 3 && wp == gp {
        return true;
    }
    if wl.len() >= 6 && gl.len() >= 6 {
        let len_diff = (wl.len() as isize - gl.len() as isize).abs();
        if len_diff <= 2 && (gl.starts_with(&wl) || wl.starts_with(&gl)) {
            return true;
        }
    }
    if wl.chars().count() >= 7 && gl.chars().count() >= 7 && edit_distance_le_1(&wl, &gl) {
        return true;
    }
    false
}

fn strip_producer_credits(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let chars: Vec<char> = s.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let ch = chars[i];
        if matches!(ch, '(' | '[' | '{') {
            let close = match ch {
                '(' => ')',
                '[' => ']',
                _ => '}',
            };
            if let Some(rel_end) = chars[i + 1..].iter().position(|&c| c == close) {
                let inner: String = chars[i + 1..i + 1 + rel_end].iter().collect();
                let low = inner.trim().to_ascii_lowercase();
                if low.starts_with("prod") || low.starts_with("p/") || low.starts_with("prd") {
                    out.push(' ');
                    i += rel_end + 2;
                    continue;
                }
            }
        }
        out.push(ch);
        i += 1;
    }
    let low = out.to_ascii_lowercase();
    for marker in [" prod.", " prod ", " prod by ", " prd.", " prd "] {
        if let Some(pos) = low.find(marker) {
            if pos > 0 {
                return out[..pos].to_string();
            }
        }
    }
    out
}

fn strip_invisible_and_trim(s: &str) -> String {
    s.chars()
        .filter(|c| {
            !matches!(
                *c,
                '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{200E}' | '\u{200F}' | '\u{FEFF}' | '\u{2060}'
            )
        })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

struct ArtistHaystack {
    raw_hay_visible: String,
    hay_norm: String,
    hay_phonetic: String,
    artist_only_norm: String,
    artist_only_phonetic: String,
    clean_t_artist_norm: String,
    clean_t_artist_phonetic: String,
    artist_segments_norm: Vec<String>,
    artist_segments_phonetic: Vec<String>,
    short_tokens: Vec<String>,
    all_word_tokens: Vec<String>,
    segment_first_words: Vec<String>,
}

fn extract_short_tokens(s: &str) -> Vec<String> {
    let folded = apply_smart_leet(&fold_diacritics_and_lower(s));
    let mut toks = Vec::new();
    let mut cur = String::new();
    for ch in folded.chars() {
        if ch.is_alphanumeric() {
            cur.push(ch);
        } else if !cur.is_empty() {
            let t = std::mem::take(&mut cur);
            let tl = ru_to_lat(&t);
            toks.push(t);
            if !tl.is_empty() {
                toks.push(tl);
            }
        }
    }
    if !cur.is_empty() {
        let tl = ru_to_lat(&cur);
        toks.push(cur);
        if !tl.is_empty() {
            toks.push(tl);
        }
    }
    toks
}

fn build_artist_haystack_opts(t_artist: &str, t_title: &str, keep_prod_in_title: bool) -> ArtistHaystack {
    let clean_t_artist = strip_channel_suffixes(t_artist);
    let clean_t_artist_num = canonicalize_artist_numbers(&clean_t_artist);
    let t_artist_num = canonicalize_artist_numbers(t_artist);
    let effective_title = if keep_prod_in_title {
        t_title.to_string()
    } else {
        strip_producer_credits(t_title)
    };
    let t_title_num = canonicalize_artist_numbers(&effective_title);

    let mut title_artist_side = String::new();
    let mut title_side_segments: Vec<String> = Vec::new();
    for sep in [" - ", " — ", " – ", " | "] {
        if let Some((left, right)) = effective_title.split_once(sep) {
            if left.matches('(').count() == left.matches(')').count()
                && left.matches('[').count() == left.matches(']').count()
            {
                let l_tr = left.trim();
                let r_tr = right.trim();
                if !l_tr.is_empty() {
                    title_artist_side.push(' ');
                    title_artist_side.push_str(l_tr);
                    title_side_segments.push(l_tr.to_string());
                }
                if !r_tr.is_empty() && r_tr.split_whitespace().count() <= 4 {
                    title_artist_side.push(' ');
                    title_artist_side.push_str(r_tr);
                    title_side_segments.push(r_tr.to_string());
                }
            }
            break;
        }
    }
    if title_artist_side.is_empty() {
        for tight_sep in ['-', '–', '—'] {
            if let Some((left, right)) = effective_title.split_once(tight_sep) {
                let l = left.trim();
                let r = right.trim();
                if !l.is_empty() && !r.is_empty() && l.split_whitespace().count() <= 3 {
                    title_artist_side.push(' ');
                    title_artist_side.push_str(l);
                    title_side_segments.push(l.to_string());
                }
                if !r.is_empty() && r.split_whitespace().count() <= 3 {
                    title_artist_side.push(' ');
                    title_artist_side.push_str(r);
                    title_side_segments.push(r.to_string());
                }
                break;
            }
        }
    }
    if keep_prod_in_title {
        let low_p = effective_title.to_lowercase();
        for pkw in ["prod. by ", "prod by ", "prod. ", "prod ", "p/ "] {
            if let Some(pos) = low_p.find(pkw) {
                let tail = effective_title[pos + pkw.len()..].trim();
                let clean_tail = tail.trim_end_matches([')', ']', '}']).trim();
                if !clean_tail.is_empty() {
                    title_artist_side.push(' ');
                    title_artist_side.push_str(clean_tail);
                    title_side_segments.push(clean_tail.to_string());
                }
            }
        }
    }
    let low_eff = effective_title.to_lowercase();
    for kw in [" by ", " w/ ", " w/", " feat. ", " feat ", " ft. ", " ft ", " with ", " + "] {
        if let Some(pos) = low_eff.find(kw) {
            let tail = effective_title[pos + kw.len()..].trim();
            if !tail.is_empty() {
                title_artist_side.push(' ');
                title_artist_side.push_str(tail);
                title_side_segments.push(tail.to_string());
                for sub in tail.split('+') {
                    let st = sub.trim();
                    if !st.is_empty() {
                        title_side_segments.push(st.to_string());
                    }
                }
            }
        }
    }
    for word in effective_title.split_whitespace() {
        if let Some(after_plus) = word.strip_prefix('+') {
            if after_plus.chars().any(|c| c.is_alphabetic()) {
                title_artist_side.push(' ');
                title_artist_side.push_str(after_plus);
                title_side_segments.push(after_plus.to_string());
            }
        }
    }
    let title_side_num = canonicalize_artist_numbers(&title_artist_side);

    let hay_raw = format!(
        "{clean_t_artist} {clean_t_artist_num} {t_artist} {t_artist_num} {effective_title} {t_title_num}"
    );
    let artist_only_raw = format!(
        "{clean_t_artist} {clean_t_artist_num} {t_artist} {t_artist_num} {title_artist_side} {title_side_num}"
    );

    let mut artist_segments_norm: Vec<String> = Vec::new();
    let mut artist_segments_phonetic: Vec<String> = Vec::new();
    let mut segment_first_words: Vec<String> = Vec::new();

    let mut push_seg = |seg: &str| {
        let stripped = strip_channel_suffixes(seg);
        for variant in [seg, stripped.as_str()] {
            let v_num = canonicalize_artist_numbers(variant);
            for v in [variant, v_num.as_str()] {
                let vn = norm(v);
                if !vn.is_empty() && !artist_segments_norm.contains(&vn) {
                    let vl = ru_to_lat(&vn);
                    artist_segments_norm.push(vn.clone());
                    if !vl.is_empty() && !artist_segments_norm.contains(&vl) {
                        artist_segments_norm.push(vl);
                    }
                }
                let vp = phonetic_norm(v);
                if !vp.is_empty() && !artist_segments_phonetic.contains(&vp) {
                    artist_segments_phonetic.push(vp);
                }
                if let Some(fw) = extract_short_tokens(v).into_iter().next() {
                    if !fw.is_empty() && !segment_first_words.contains(&fw) {
                        segment_first_words.push(fw);
                    }
                }
            }
        }
    };

    push_seg(t_artist);
    for part in split_artists(&clean_t_artist) {
        push_seg(&part);
    }
    for part in split_artists(t_artist) {
        push_seg(&part);
    }
    for seg in &title_side_segments {
        push_seg(seg);
        for part in split_artists(seg) {
            push_seg(&part);
        }
    }

    let mut short_tokens = extract_short_tokens(&clean_t_artist);
    for part in split_artists(&clean_t_artist) {
        let pn = norm(&part);
        if !pn.is_empty() {
            short_tokens.push(ru_to_lat(&pn));
            short_tokens.push(pn);
        }
    }
    if !title_artist_side.is_empty() {
        short_tokens.extend(extract_short_tokens(&title_artist_side));
    }

    let mut all_word_tokens = short_tokens.clone();
    all_word_tokens.extend(extract_short_tokens(&effective_title));

    let raw_hay_visible = strip_invisible_and_trim(&format!("{t_artist} {effective_title}"));

    ArtistHaystack {
        raw_hay_visible,
        hay_norm: norm(&hay_raw),
        hay_phonetic: phonetic_norm(&hay_raw),
        artist_only_norm: norm(&artist_only_raw),
        artist_only_phonetic: phonetic_norm(&artist_only_raw),
        clean_t_artist_norm: norm(&clean_t_artist),
        clean_t_artist_phonetic: phonetic_norm(&clean_t_artist),
        artist_segments_norm,
        artist_segments_phonetic,
        short_tokens,
        all_word_tokens,
        segment_first_words,
    }
}

fn build_artist_haystack(t_artist: &str, t_title: &str) -> ArtistHaystack {
    build_artist_haystack_opts(t_artist, t_title, false)
}

fn single_artist_matches_hay(raw_artist: &str, h: &ArtistHaystack) -> bool {
    let a_norm = norm(raw_artist);
    let a_num_norm = norm(&canonicalize_artist_numbers(raw_artist));
    let a_leet_norm = norm(&apply_smart_leet(&fold_diacritics_and_lower(raw_artist)));
    let a_p = phonetic_norm(raw_artist);
    let a_num_p = phonetic_norm(&canonicalize_artist_numbers(raw_artist));

    if a_norm.is_empty() && a_p.is_empty() {
        let vis = strip_invisible_and_trim(raw_artist);
        if !vis.is_empty() && h.raw_hay_visible.contains(&vis) {
            return true;
        }
        return false;
    }

    let a_lat = ru_to_lat(&a_norm);
    let a_leet_lat = ru_to_lat(&a_leet_norm);
    let a_chars = a_norm.chars().count();

    let matches_segment = |n: &str, p: &str| -> bool {
        if !n.is_empty() {
            let nl = ru_to_lat(n);
            if h.clean_t_artist_norm == n
                || (!nl.is_empty() && ru_to_lat(&h.clean_t_artist_norm) == nl)
                || h.artist_segments_norm.iter().any(|seg| seg == n || (!nl.is_empty() && seg == &nl))
            {
                return true;
            }
        }
        if !p.is_empty() {
            if h.clean_t_artist_phonetic == p
                || h.artist_segments_phonetic.iter().any(|seg| seg == p)
            {
                return true;
            }
            if let Some(p_no_e) = strip_silent_trailing_e(p) {
                if h.clean_t_artist_phonetic == p_no_e
                    || h.artist_segments_phonetic.iter().any(|seg| seg == p_no_e)
                {
                    return true;
                }
            }
            if let Some(t_no_e) = strip_silent_trailing_e(&h.clean_t_artist_phonetic) {
                if t_no_e == p {
                    return true;
                }
            }
        }
        false
    };

    if matches_segment(&a_norm, &a_p)
        || (a_num_norm != a_norm && matches_segment(&a_num_norm, &a_num_p))
        || (a_leet_norm != a_norm && matches_segment(&a_leet_norm, &a_p))
    {
        return true;
    }

    let num_artist_buf = canonicalize_artist_numbers(raw_artist);
    let raw_words: Vec<&str> = num_artist_buf
        .split(|c: char| !c.is_alphanumeric() && !matches!(c, '$' | '@' | '!'))
        .map(str::trim)
        .filter(|w| !w.is_empty())
        .collect();
    let is_single_word = raw_words.len() <= 1;

    if a_chars <= 4 {
        let token_exact = |tok: &str| {
            tok == a_norm
                || (!a_lat.is_empty() && tok == a_lat)
                || (!a_leet_norm.is_empty() && tok == a_leet_norm)
                || (!a_leet_lat.is_empty() && tok == a_leet_lat)
                || (a_p.len() >= 3 && phonetic_norm(tok) == a_p)
        };
        let cand_words_count = extract_short_tokens(&strip_channel_suffixes(&h.raw_hay_visible)).len();
        if h.short_tokens.iter().any(|t| token_exact(t)) {
            let direct_seg_match = h.artist_segments_norm.iter().any(|seg| {
                seg == &a_norm
                    || (!a_lat.is_empty() && seg == &a_lat)
                    || (!a_leet_norm.is_empty() && seg == &a_leet_norm)
            });
            if direct_seg_match || cand_words_count <= 2 {
                return true;
            }
            if h.short_tokens.iter().any(|t| token_exact(t))
                && !h.artist_segments_norm.iter().any(|seg| {
                    seg.chars().count() > a_norm.chars().count() + 2
                        && (seg.starts_with(&a_norm) || seg.ends_with(&a_norm))
                })
            {
                return true;
            }
        }
        return false;
    }

    if is_single_word {
        let tok_hit = h.all_word_tokens.iter().any(|tok| {
            tok == &a_norm
                || (!a_lat.is_empty() && tok == &a_lat)
                || (!a_leet_norm.is_empty() && tok == &a_leet_norm)
                || (!a_leet_lat.is_empty() && tok == &a_leet_lat)
                || (a_p.len() >= 4 && phonetic_norm(tok) == a_p)
                || (strip_silent_trailing_e(&a_p).is_some_and(|no_e| phonetic_norm(tok) == no_e))
        });
        if tok_hit {
            let is_wrong_multiword = !h.artist_segments_norm.is_empty()
                && h.artist_segments_norm.iter().all(|seg| {
                    seg != &a_norm
                        && (a_lat.is_empty() || seg != &a_lat)
                        && (a_leet_norm.is_empty() || seg != &a_leet_norm)
                        && (a_p.len() < 4 || phonetic_norm(seg) != a_p)
                })
                && h.segment_first_words.iter().all(|fw| {
                    fw != &a_norm
                        && (a_lat.is_empty() || fw != &a_lat)
                        && (a_leet_norm.is_empty() || fw != &a_leet_norm)
                        && (a_p.len() < 4 || phonetic_norm(fw) != a_p)
                });
            if !is_wrong_multiword {
                return true;
            }
        }
        return false;
    }

    if !a_norm.is_empty() && text_matches(&h.hay_norm, &a_norm) {
        return true;
    }
    if !a_num_norm.is_empty() && a_num_norm != a_norm && text_matches(&h.hay_norm, &a_num_norm) {
        return true;
    }
    if !a_leet_norm.is_empty() && a_leet_norm != a_norm && text_matches(&h.hay_norm, &a_leet_norm) {
        return true;
    }
    for cand_p in [&a_p, &a_num_p] {
        if cand_p.len() >= 5 {
            if h.hay_phonetic.contains(cand_p.as_str()) {
                return true;
            }
            if let Some(a_p_no_e) = strip_silent_trailing_e(cand_p) {
                if a_p_no_e.len() >= 5 && h.hay_phonetic.contains(a_p_no_e) {
                    return true;
                }
            }
        }
    }
    let low_trim = fold_diacritics_and_lower(raw_artist.trim());
    if let Some(rest) = low_trim.strip_prefix("the ") {
        let rest_norm = norm(rest);
        if rest_norm.len() >= 4 && single_artist_matches_hay(rest, h) {
            return true;
        }
    }
    let num_artist = canonicalize_artist_numbers(raw_artist);
    let num_words: Vec<&str> = num_artist
        .split(|c: char| !c.is_alphanumeric() && !matches!(c, '$' | '@' | '!'))
        .map(str::trim)
        .filter(|w| !w.is_empty())
        .collect();
    if num_words.len() >= 2 {
        let check_words: Vec<&str> = num_words
            .iter()
            .copied()
            .filter(|w| w.chars().count() >= 2 && !w.eq_ignore_ascii_case("the"))
            .collect();
        if check_words.len() >= 2 {
            let matched = check_words
                .iter()
                .filter(|w| {
                    let wn = norm(w);
                    if !wn.is_empty() && text_matches(&h.artist_only_norm, &wn) {
                        return true;
                    }
                    let wp = phonetic_norm(w);
                    if wp.len() >= 3 && h.artist_only_phonetic.contains(&wp) {
                        return true;
                    }
                    if let Some(wp_no_e) = strip_silent_trailing_e(&wp) {
                        if wp_no_e.len() >= 4 && h.artist_only_phonetic.contains(wp_no_e) {
                            return true;
                        }
                    }
                    false
                })
                .count();
            if matched * 10 >= check_words.len() * 7 {
                return true;
            }
        }
    }
    false
}

fn artist_matches_hay(raw_artist: &str, h: &ArtistHaystack) -> bool {
    if single_artist_matches_hay(raw_artist, h) {
        return true;
    }
    let stripped = strip_channel_suffixes(raw_artist);
    if !stripped.is_empty() && stripped != fold_diacritics_and_lower(raw_artist.trim()) {
        if single_artist_matches_hay(&stripped, h) {
            return true;
        }
    }
    if let Some(stem) = has_archive_alias_suffix(raw_artist) {
        let sn = norm(&stem);
        let sl = ru_to_lat(&sn);
        if sn.chars().count() >= 5
            && h.segment_first_words
                .iter()
                .any(|fw| fw == &sn || (!sl.is_empty() && fw == &sl))
        {
            return true;
        }
    }
    let a_norm = norm(raw_artist);
    for alias in artist_aliases(&a_norm) {
        if single_artist_matches_hay(alias, h) {
            return true;
        }
    }
    let a_lat = ru_to_lat(&a_norm);
    if a_lat != a_norm {
        for alias in artist_aliases(&a_lat) {
            if single_artist_matches_hay(alias, h) {
                return true;
            }
        }
    }
    if raw_artist.contains('(') {
        let outer = strip_brackets(&raw_artist.to_lowercase());
        if !outer.trim().is_empty() && artist_matches_hay(&outer, h) {
            return true;
        }
        for seg in extract_bracketed_segments(&raw_artist.to_lowercase()) {
            if !seg.trim().is_empty() && artist_matches_hay(&seg, h) {
                return true;
            }
        }
    }
    false
}

fn destylize_query_artist(artist: &str) -> String {
    let pre = apply_smart_leet(&fold_diacritics_and_lower(artist));
    ru_to_lat(&pre)
}

/// "A, B & C and D feat. E" → [A, B, C, D, E].
fn split_artists(artist: &str) -> Vec<String> {
    let mut a = format!(" {} ", artist.to_lowercase());
    for sep in [
        " and ",
        " и ",
        " x ",
        " × ",
        " feat. ",
        " feat ",
        " ft. ",
        " ft ",
        " featuring ",
        " при уч. ",
        " при уч ",
        " with ",
    ] {
        a = a.replace(sep, ",");
    }
    a.split([',', '&', ';', '/']).map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect()
}

fn is_strict_variant_tag(tag: &str) -> bool {
    matches!(
        tag,
        "sped_up"
            | "slowed"
            | "remix"
            | "instrumental"
            | "acoustic"
            | "karaoke"
            | "8d"
            | "piano"
            | "cover"
            | "bass"
    )
}

fn norm_symbolic_title(s: &str) -> String {
    let trimmed = strip_invisible_and_trim(s);
    let no_br = strip_brackets(&trimmed);
    let candidate = if !no_br.trim().is_empty() {
        no_br.trim()
    } else {
        trimmed.as_str()
    };
    strip_leading_track_num(candidate)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn is_benign_extra_title_token(tok: &str) -> bool {
    matches!(
        tok,
        "w" | "with"
            | "feat"
            | "ft"
            | "featuring"
            | "by"
            | "prod"
            | "prd"
            | "p"
            | "x"
            | "all"
            | "plats"
            | "on"
            | "spotify"
            | "exclusive"
            | "demo"
            | "official"
            | "audio"
            | "video"
            | "ost"
            | "soundtrack"
            | "bonus"
            | "deluxe"
            | "remaster"
            | "remastered"
            | "original"
            | "single"
            | "album"
            | "version"
            | "ver"
            | "hq"
            | "hd"
            | "mp3"
            | "m4a"
            | "wav"
            | "free"
            | "dl"
            | "archive"
            | "vault"
            | "unreleased"
            | "full"
            | "clean"
            | "explicit"
            | "u"
            | "x_x"
            | "xx"
    ) || tok.chars().all(|c| c.is_ascii_digit())
}

fn token_is_artist_or_benign(tok: &str, artist_tokens: &[String], artist_norm: &str, artist_p: &str) -> bool {
    if is_benign_extra_title_token(tok) {
        return true;
    }
    let tl = ru_to_lat(tok);
    if artist_tokens.iter().any(|at| at == tok || (!tl.is_empty() && at == &tl)) {
        return true;
    }
    if tok.chars().count() >= 4 && !artist_norm.is_empty() && text_matches(artist_norm, tok) {
        return true;
    }
    if tok.chars().count() >= 4 && !artist_p.is_empty() {
        let gp = phonetic_norm(tok);
        if gp.len() >= 4 && artist_p.contains(&gp) {
            return true;
        }
    }
    false
}

fn has_ordered_token_span(want: &[String], got: &[String]) -> bool {
    if want.is_empty() || got.len() < want.len() {
        return false;
    }
    for start in 0..=(got.len() - want.len()) {
        if want
            .iter()
            .enumerate()
            .all(|(k, w)| title_token_matches(w, &got[start + k]))
        {
            return true;
        }
    }
    let mut gi = 0usize;
    let mut gaps = 0usize;
    for (wi, w) in want.iter().enumerate() {
        let mut found_at = None;
        for (pos, g) in got.iter().enumerate().skip(gi) {
            if title_token_matches(w, g) {
                found_at = Some(pos);
                break;
            }
        }
        let Some(pos) = found_at else {
            return false;
        };
        if wi > 0 && pos > gi {
            gaps += pos - gi;
            if gaps > 2 {
                return false;
            }
        }
        gi = pos + 1;
    }
    true
}

fn is_decorative_script_char(ch: char) -> bool {
    let cp = ch as u32;
    (0x13A0..=0x13FF).contains(&cp)
        || (0xAB70..=0xABBF).contains(&cp)
        || (0x0E00..=0x0E7F).contains(&cp)
        || (0x0E80..=0x0EFF).contains(&cp)
}

fn eval_title_match_core(
    want_title: &str,
    cand_title: &str,
    want_artists: &[String],
) -> Option<(i32, bool)> {
    let want_raw_toks = canon_title_tokens(want_title);
    let mut got_raw_toks = canon_title_tokens(cand_title);

    if !want_title.chars().any(is_decorative_script_char) {
        let filtered: Vec<String> = got_raw_toks
            .iter()
            .filter(|tok| !tok.chars().all(is_decorative_script_char))
            .cloned()
            .collect();
        if !filtered.is_empty() {
            got_raw_toks = filtered;
        }
    }

    if want_raw_toks.is_empty() {
        let w_sym = norm_symbolic_title(want_title);
        let g_sym = norm_symbolic_title(cand_title);
        if w_sym.is_empty() || g_sym.is_empty() {
            return None;
        }
        if w_sym == g_sym {
            return Some((3, true));
        }
        if w_sym.chars().count() >= 3 && g_sym.contains(&w_sym) {
            return Some((2, true));
        }
        return None;
    }

    if let (Some((wk, wn)), Some((gk, gn))) = (
        extract_part_vol_num(&want_raw_toks),
        extract_part_vol_num(&got_raw_toks),
    ) {
        if wk == gk && wn != gn {
            return None;
        }
    }
    let want_toks = meaningful_tokens(&want_raw_toks);
    let got_toks = meaningful_tokens(&got_raw_toks);
    let want = want_raw_toks.concat();
    let got = got_raw_toks.concat();
    if want.is_empty() || got.is_empty() {
        return None;
    }
    let want_l = ru_to_lat(&want);
    let got_l = ru_to_lat(&got);
    let want_p = phonetic_norm(&want);
    let got_p = phonetic_norm(&got);
    let exact_strict = got == want || (!want_l.is_empty() && got_l == want_l);
    let exact_phonetic = !exact_strict && want_p.len() >= 3 && got_p == want_p;
    let exact_by_tokens = !exact_strict
        && !exact_phonetic
        && want_raw_toks.len() == got_raw_toks.len()
        && want_raw_toks
            .iter()
            .zip(got_raw_toks.iter())
            .all(|(w, g)| title_token_matches(w, g));
    let exact = exact_strict || exact_phonetic || exact_by_tokens;

    if exact {
        let base = if exact_strict { 3 } else { 2 };
        return Some((base, true));
    }

    let artist_hay = want_artists.join(" ");
    let artist_norm = norm(&artist_hay);
    let artist_p = phonetic_norm(&artist_hay);
    let mut artist_tokens = extract_short_tokens(&artist_hay);
    for a in want_artists {
        artist_tokens.extend(extract_short_tokens(&strip_channel_suffixes(a)));
    }

    let got_non_artist: Vec<String> = got_raw_toks
        .iter()
        .filter(|g| {
            want_raw_toks.iter().any(|w| title_token_matches(w, g))
                || !token_is_artist_or_benign(g, &artist_tokens, &artist_norm, &artist_p)
        })
        .cloned()
        .collect();
    if got_non_artist.len() == want_raw_toks.len()
        && want_raw_toks
            .iter()
            .zip(got_non_artist.iter())
            .all(|(w, g)| title_token_matches(w, g))
    {
        return Some((2, true));
    }

    if want_toks.len() == 1 {
        let wt0 = &want_toks[0];
        let has_whole = got_toks.iter().any(|g| title_token_matches(wt0, g));
        if has_whole {
            let all_extra_ok = got_toks.iter().all(|g| {
                title_token_matches(wt0, g)
                    || token_is_artist_or_benign(g, &artist_tokens, &artist_norm, &artist_p)
            });
            if all_extra_ok {
                return Some((2, true));
            }
        }
        return None;
    }

    if has_ordered_token_span(&want_toks, &got_toks) {
        let extra_unexplained = got_toks
            .iter()
            .filter(|g| {
                !want_toks.iter().any(|w| title_token_matches(w, g))
                    && !token_is_artist_or_benign(g, &artist_tokens, &artist_norm, &artist_p)
            })
            .count();
        let max_extra = if want_toks.len() >= 3 { 5 } else { 3 };
        if extra_unexplained <= max_extra {
            let base = if extra_unexplained == 0 { 2 } else { 1 };
            return Some((base, extra_unexplained == 0));
        }
    }

    if want_toks.len() >= 3 && got_toks.len() >= 2 && got_toks.len() <= want_toks.len() + 4 {
        let matched_want = want_toks
            .iter()
            .filter(|w| got_toks.iter().any(|g| title_token_matches(w, g)))
            .count();
        let extra_unexplained = got_toks
            .iter()
            .filter(|g| {
                !want_toks.iter().any(|w| title_token_matches(w, g))
                    && !token_is_artist_or_benign(g, &artist_tokens, &artist_norm, &artist_p)
            })
            .count();
        if matched_want * 4 >= want_toks.len() * 3 && extra_unexplained <= 3 {
            return Some((1, false));
        }
    }

    for sep in [" / ", " /", "/ "] {
        if let Some((left, right)) = want_title.split_once(sep) {
            for half in [left.trim(), right.trim()] {
                let ht = canon_title_tokens(half);
                if ht.len() >= 2 && ht == got_raw_toks {
                    return Some((2, true));
                }
            }
        }
    }

    None
}

fn eval_title_match(
    want_title: &str,
    cand_title: &str,
    want_artists: &[String],
) -> Option<(i32, bool)> {
    let mut best = eval_title_match_core(want_title, cand_title, want_artists);
    let want_low = fold_diacritics_and_lower(want_title);
    let cand_low = fold_diacritics_and_lower(cand_title);
    let want_has_sep = want_low.contains(" x ")
        || want_low.contains(" × ")
        || want_low.contains(" + ")
        || want_low.contains(" with ")
        || want_low.contains('+');
    if !want_has_sep {
        for sep in [" x ", " × ", " + ", " with "] {
            if let Some(pos) = cand_low.find(sep) {
                let prefix = cand_low[..pos].trim();
                if !prefix.is_empty() {
                    if let Some(m) = eval_title_match_core(want_title, prefix, want_artists) {
                        if best.is_none_or(|b| (m.1, m.0) > (b.1, b.0)) {
                            best = Some(m);
                        }
                    }
                }
            }
        }
        if let Some(pos) = cand_low.find(" +") {
            let prefix = cand_low[..pos].trim();
            if !prefix.is_empty() {
                if let Some(m) = eval_title_match_core(want_title, prefix, want_artists) {
                    if best.is_none_or(|b| (m.1, m.0) > (b.1, b.0)) {
                        best = Some(m);
                    }
                }
            }
        }
    }
    best
}

fn parens_balanced(s: &str) -> bool {
    s.matches('(').count() == s.matches(')').count()
        && s.matches('[').count() == s.matches(']').count()
        && s.matches('{').count() == s.matches('}').count()
}

fn strip_artist_prefix_from_title<'a>(cand_title: &'a str, want_artists: &[String]) -> Option<&'a str> {
    if want_artists.is_empty() {
        return None;
    }
    for sep in [" - ", " — ", " – ", " | "] {
        if let Some((left, right)) = cand_title.split_once(sep) {
            let l_tr = left.trim();
            let r_tr = right.trim();
            if !l_tr.is_empty()
                && !r_tr.is_empty()
                && parens_balanced(l_tr)
                && parens_balanced(r_tr)
                && !is_pure_qualifier_side(r_tr)
            {
                let lh = build_artist_haystack(l_tr, "");
                if want_artists.iter().any(|a| artist_matches_hay(a, &lh)) {
                    return Some(r_tr);
                }
            }
        }
        if let Some((left, right)) = cand_title.rsplit_once(sep) {
            let l_tr = left.trim();
            let r_tr = right.trim();
            if !l_tr.is_empty()
                && !r_tr.is_empty()
                && parens_balanced(l_tr)
                && parens_balanced(r_tr)
                && !is_pure_qualifier_side(l_tr)
            {
                let rh = build_artist_haystack(r_tr, "");
                if want_artists.iter().any(|a| artist_matches_hay(a, &rh)) {
                    return Some(l_tr);
                }
            }
        }
    }
    for tight_sep in ['-', '–', '—'] {
        if let Some((left, right)) = cand_title.split_once(tight_sep) {
            let l_tr = left.trim();
            let r_tr = right.trim();
            if !l_tr.is_empty() && !r_tr.is_empty() && parens_balanced(l_tr) && parens_balanced(r_tr) {
                let lh = build_artist_haystack(l_tr, "");
                if want_artists.iter().any(|a| artist_matches_hay(a, &lh)) && !is_pure_qualifier_side(r_tr) {
                    return Some(r_tr);
                }
                let rh = build_artist_haystack(r_tr, "");
                if want_artists.iter().any(|a| artist_matches_hay(a, &rh)) && !is_pure_qualifier_side(l_tr) {
                    return Some(l_tr);
                }
            }
            break;
        }
    }
    let low = cand_title.to_lowercase();
    if let Some(pos) = low.rfind(" by ") {
        let l_tr = cand_title[..pos].trim();
        let r_tr = cand_title[pos + 4..].trim();
        if !l_tr.is_empty() && !r_tr.is_empty() && parens_balanced(l_tr) && parens_balanced(r_tr) {
            let rh = build_artist_haystack(r_tr, "");
            if want_artists.iter().any(|a| artist_matches_hay(a, &rh)) {
                return Some(l_tr);
            }
        }
    }
    None
}

fn is_official_mv_title(lt: &str) -> bool {
    lt.contains("official video")
        || lt.contains("official music video")
        || lt.contains("music video")
        || lt.contains("клип")
}

fn is_hyper_unique_title_match(want_title: &str, cand_title: &str) -> bool {
    let w_chars: Vec<char> = want_title.chars().filter(|c| !c.is_whitespace()).collect();
    let g_chars: Vec<char> = cand_title.chars().filter(|c| !c.is_whitespace()).collect();
    if w_chars.len() < 18 || g_chars.len() < 18 {
        return false;
    }
    let mut scripts = 0u32;
    let mut has_exotic = false;
    let mut has_lat = false;
    let mut has_cyr = false;
    let mut has_cjk = false;
    let mut has_other_script = false;
    for &c in &w_chars {
        let cp = c as u32;
        if c.is_ascii_alphabetic() || (0xFF21..=0xFF5A).contains(&cp) {
            has_lat = true;
        } else if (0x0400..=0x04FF).contains(&cp) {
            has_cyr = true;
        } else if (0x3040..=0x30FF).contains(&cp) || (0x4E00..=0x9FFF).contains(&cp) {
            has_cjk = true;
        } else if is_combining_mark(c)
            || (0x0900..=0x109F).contains(&cp)
            || (0x0C00..=0x0D7F).contains(&cp)
        {
            has_exotic = true;
            has_other_script = true;
        }
    }
    for b in [has_lat, has_cyr, has_cjk, has_other_script] {
        if b {
            scripts += 1;
        }
    }
    if !has_exotic && scripts < 3 {
        return false;
    }
    if w_chars == g_chars {
        return true;
    }
    let mut g_pool = g_chars.clone();
    let mut common = 0usize;
    for &wc in &w_chars {
        if let Some(pos) = g_pool.iter().position(|&gc| gc == wc) {
            g_pool.swap_remove(pos);
            common += 1;
        }
    }
    common * 20 >= (w_chars.len() + g_chars.len()) * 9
}

fn artist_stem_alias_matches(want_artists: &[String], h: &ArtistHaystack) -> bool {
    let mut want_toks: Vec<String> = Vec::new();
    for a in want_artists {
        for tok in extract_short_tokens(&strip_channel_suffixes(a)) {
            if tok.chars().count() >= 5 && !want_toks.contains(&tok) {
                want_toks.push(tok);
            }
        }
    }
    if want_toks.is_empty() {
        return false;
    }
    for wt in &want_toks {
        let w_chars: Vec<char> = wt.chars().collect();
        for ct in &h.short_tokens {
            let c_chars: Vec<char> = ct.chars().collect();
            if c_chars.len() < 4 {
                continue;
            }
            if (wt.starts_with(ct.as_str()) && c_chars.len() >= 4)
                || (ct.starts_with(wt.as_str()) && w_chars.len() >= 4)
            {
                return true;
            }
            if w_chars.len() >= 6 && c_chars.len() >= 6 && w_chars[..4] == c_chars[..4] {
                return true;
            }
        }
    }
    false
}

/// How well a found track fits the wanted one; None = not the same song.
fn score(t: &Track, title: &str, artist: &str, duration_sec: f64) -> Option<i32> {
    let (lt, lw) = (
        t.title.to_lowercase().replace('ё', "е"),
        title.to_lowercase().replace('ё', "е"),
    );
    for junk in [
        "originally performed",
        "tribute",
        "looped",
        "best part",
        "1 hour",
        "1hour",
        "10 hours",
        "10hours",
    ] {
        if lt.contains(junk) && !lw.contains(junk) {
            return None;
        }
    }

    let want_vars = extract_variant_tags(title);
    let got_vars = extract_variant_tags(&t.title);
    let mut variant_bonus: i32 = 0;
    let mut deferred_same_artist_cover = false;

    if want_vars.is_empty() {
        if got_vars.as_slice() == ["cover"] {
            deferred_same_artist_cover = true;
            variant_bonus -= 3;
        } else if got_vars.iter().any(|v| is_strict_variant_tag(v) || *v == "reverb") {
            return None;
        }
        if got_vars.contains(&"live") {
            variant_bonus -= 2;
        }
        if got_vars.contains(&"extended") {
            variant_bonus -= 1;
        }
        if !lw.contains("version") && !lw.contains("версия") {
            let has_alt_ver = extract_bracketed_segments(&lt).iter().any(|seg| {
                let s = seg.trim();
                (s.contains("version") || s.contains("версия"))
                    && !matches!(
                        s,
                        "album version"
                            | "single version"
                            | "explicit version"
                            | "clean version"
                            | "original version"
                            | "remastered version"
                    )
            });
            if has_alt_ver {
                variant_bonus -= 1;
            }
        }
    } else {
        for g in &got_vars {
            if !want_vars.contains(g) {
                if is_strict_variant_tag(g) {
                    return None;
                }
                if *g == "reverb" && !want_vars.contains(&"slowed") && !want_vars.contains(&"sped_up") {
                    return None;
                }
            }
        }
        let required_strict: Vec<&'static str> = want_vars
            .iter()
            .copied()
            .filter(|v| is_strict_variant_tag(v))
            .collect();
        if !required_strict.is_empty() {
            if !required_strict.iter().all(|req| got_vars.contains(req)) {
                return None;
            }
            variant_bonus += 45;
            if got_vars == want_vars {
                variant_bonus += 5;
            }
        } else if want_vars == ["reverb"] {
            if !got_vars.contains(&"reverb") {
                return None;
            }
            variant_bonus += 45;
            if got_vars == want_vars {
                variant_bonus += 5;
            }
        } else if want_vars.iter().all(|w| got_vars.contains(w)) {
            variant_bonus += 45;
            if got_vars == want_vars {
                variant_bonus += 5;
            }
        }
    }

    let mut artist_candidates: Vec<String> = Vec::new();
    let trimmed_artist = artist.trim();
    if !trimmed_artist.is_empty() {
        artist_candidates.push(trimmed_artist.to_string());
    }
    for part in split_artists(artist) {
        if !artist_candidates.iter().any(|x| x.eq_ignore_ascii_case(&part)) {
            artist_candidates.push(part);
        }
    }
    let has_alnum_artist = artist_candidates
        .iter()
        .any(|a| !norm(a).is_empty() || !phonetic_norm(a).is_empty());
    let has_symbol_only_artist = !has_alnum_artist
        && artist_candidates
            .iter()
            .any(|a| !strip_invisible_and_trim(a).is_empty());
    let has_artists = has_alnum_artist || has_symbol_only_artist;

    let keep_prod = want_vars.contains(&"instrumental");
    let haystack = build_artist_haystack_opts(&t.artist, &t.title, keep_prod);
    let direct_haystack = build_artist_haystack_opts(&t.artist, "", keep_prod);
    let mut direct_artist_matched = artist_candidates
        .iter()
        .any(|a| artist_matches_hay(a, &direct_haystack));
    let mut artist_matched = direct_artist_matched
        || artist_candidates
            .iter()
            .any(|a| artist_matches_hay(a, &haystack));

    let album_hint = get_import_album_hint(title, artist);
    if !artist_matched && (has_symbol_only_artist || album_hint.as_deref().is_some_and(|a| {
        let al = a.to_ascii_lowercase();
        al.contains("soundtrack") || al.contains("ost")
    })) {
        if let Some(ref alb) = album_hint {
            if artist_matches_hay(alb, &direct_haystack) {
                direct_artist_matched = true;
                artist_matched = true;
            } else if artist_matches_hay(alb, &haystack) {
                artist_matched = true;
            }
        }
    }

    let title_eval_artists: Vec<String> = if !has_artists && !t.artist.trim().is_empty() {
        vec![t.artist.clone()]
    } else {
        artist_candidates.clone()
    };

    let raw_match = eval_title_match(title, &t.title, &title_eval_artists);
    let stripped_match = strip_artist_prefix_from_title(&t.title, &artist_candidates)
        .and_then(|sub| eval_title_match(title, sub, &artist_candidates));
    let stem_stripped_match = if !raw_match.is_some_and(|(_, ex)| ex)
        && !stripped_match.is_some_and(|(_, ex)| ex)
        && has_artists
        && !artist_matched
        && want_vars == got_vars
        && duration_sec > 0.0
        && t.duration_sec > 0.0
        && (t.duration_sec - duration_sec).abs() <= 0.6
    {
        ['-', '–', '—'].iter().find_map(|&sep| {
            let (left, right) = t.title.split_once(sep)?;
            let l_tr = left.trim();
            let r_tr = right.trim();
            if l_tr.is_empty() || r_tr.is_empty() || is_pure_qualifier_side(r_tr) {
                return None;
            }
            let lh = build_artist_haystack(l_tr, "");
            if artist_stem_alias_matches(&artist_candidates, &lh) {
                eval_title_match(title, r_tr, &artist_candidates)
            } else {
                None
            }
        })
    } else {
        None
    };
    let prod_inst_match = if raw_match.is_none()
        && stripped_match.is_none()
        && keep_prod
        && artist_matched
        && duration_sec > 0.0
        && t.duration_sec > 0.0
        && (t.duration_sec - duration_sec).abs() <= 3.0
    {
        [" - ", " — ", " – "]
            .iter()
            .find_map(|sep| t.title.split_once(sep).map(|(_, r)| r.trim()))
            .and_then(|right| eval_title_match(title, right, &artist_candidates))
    } else {
        None
    };
    let local_combo_match = if raw_match.is_none()
        && stripped_match.is_none()
        && !has_artists
        && duration_sec > 0.0
        && t.duration_sec > 0.0
        && (t.duration_sec - duration_sec).abs() <= 1.5
    {
        let w_toks = canon_title_tokens(title);
        let g_no_cut: Vec<String> = fold_diacritics_and_lower(&t.title)
            .split(|c: char| !c.is_alphanumeric())
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .collect();
        if w_toks.len() >= 2 && w_toks.concat() == g_no_cut.concat() {
            Some((2, true))
        } else if w_toks.len() >= 3 && !t.artist.trim().is_empty() {
            let mut combo_toks = canon_title_tokens(&t.title);
            combo_toks.extend(canon_title_tokens(&t.artist));
            let all_covered = w_toks.iter().all(|w| {
                combo_toks.iter().any(|g| {
                    title_token_matches(w, g)
                        || (w.chars().count() >= 4 && g.chars().count() >= 4 && edit_distance_le_1(w, g))
                })
            });
            let no_extra = combo_toks.iter().all(|g| {
                w_toks.iter().any(|w| {
                    title_token_matches(w, g)
                        || (w.chars().count() >= 4 && g.chars().count() >= 4 && edit_distance_le_1(w, g))
                })
            });
            if all_covered && no_extra {
                Some((2, true))
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    };

    let mut title_res = [raw_match, stripped_match, stem_stripped_match, prod_inst_match, local_combo_match]
        .into_iter()
        .flatten()
        .max_by_key(|&(base, ex)| (ex, base));

    let hyper_unique_rescued = has_artists
        && !artist_matched
        && want_vars == got_vars
        && duration_sec > 0.0
        && t.duration_sec > 0.0
        && (t.duration_sec - duration_sec).abs() <= 1.0
        && is_hyper_unique_title_match(title, &t.title);
    if title_res.is_none() && hyper_unique_rescued {
        title_res = Some((3, true));
    }

    let Some((title_base, exact)) = title_res else {
        return None;
    };

    if deferred_same_artist_cover {
        let dur_exact = duration_sec > 0.0
            && t.duration_sec > 0.0
            && (t.duration_sec - duration_sec).abs() <= 1.5;
        if !(direct_artist_matched && exact && dur_exact) {
            return None;
        }
    }

    let symbol_artist_rescued = has_symbol_only_artist
        && !artist_matched
        && exact
        && norm(title).chars().count() >= 8
        && duration_sec > 0.0
        && t.duration_sec > 0.0
        && (t.duration_sec - duration_sec).abs() <= 2.0;

    let want_tok_count = canon_title_tokens(title).len();
    let stem_alias_rescued = has_artists
        && !artist_matched
        && want_vars == got_vars
        && duration_sec > 0.0
        && t.duration_sec > 0.0
        && (t.duration_sec - duration_sec).abs() <= 0.6
        && ((want_tok_count >= 2 && exact) || (want_tok_count >= 6 && title_base >= 1))
        && artist_stem_alias_matches(&artist_candidates, &haystack);

    if has_artists
        && !artist_matched
        && !symbol_artist_rescued
        && !hyper_unique_rescued
        && !stem_alias_rescued
    {
        return None;
    }

    if !has_artists && !exact {
        let dur_tight = duration_sec > 0.0
            && t.duration_sec > 0.0
            && (t.duration_sec - duration_sec).abs() <= 1.5;
        let want_mt = meaningful_tokens(&canon_title_tokens(title));
        let got_raw: Vec<String> = fold_diacritics_and_lower(&t.title)
            .split(|c: char| !c.is_alphanumeric())
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .collect();
        let ordered = has_ordered_token_span(&want_mt, &got_raw);
        if want_tok_count <= 2 || !dur_tight || !ordered {
            return None;
        }
    }

    let mut s = title_base + variant_bonus;
    if direct_artist_matched {
        s += 5;
    } else if artist_matched || hyper_unique_rescued || stem_alias_rescued {
        s += 3;
    }
    if duration_sec > 0.0 && t.duration_sec > 0.0 {
        if duration_sec >= 60.0 && t.duration_sec <= 32.0 {
            return None;
        }
        let d = (t.duration_sec - duration_sec).abs();
        let is_symbolic_title = want_tok_count == 0;
        let max_diff = if !has_artists {
            if want_tok_count <= 1 && norm(title).chars().count() <= 6 {
                if !exact {
                    return None;
                }
                2.0
            } else {
                5.0
            }
        } else if is_symbolic_title {
            5.0
        } else if exact && artist_matched {
            if is_official_mv_title(&lt) && t.duration_sec > duration_sec {
                (duration_sec * 0.85).min(120.0).max(20.0)
            } else if duration_sec >= 120.0 {
                (duration_sec * 0.45).min(90.0)
            } else if direct_artist_matched {
                if t.duration_sec > duration_sec && duration_sec >= 90.0 && want_tok_count >= 2 && want_vars == got_vars {
                    (duration_sec * 0.45).min(60.0)
                } else {
                    (duration_sec * 0.25).max(12.0)
                }
            } else {
                (duration_sec * 0.12).clamp(6.0, 12.0)
            }
        } else {
            (duration_sec * 0.20).clamp(10.0, 25.0)
        };
        if d > max_diff {
            return None;
        }
        s += if d <= 2.0 {
            6
        } else if d <= 5.0 {
            4
        } else if d <= 12.0 {
            2
        } else if d <= 30.0 {
            0
        } else {
            -2
        };
    } else if !has_artists {
        if !exact {
            return None;
        }
    }
    (s > 0).then_some(s)
}

fn title_without_parens(title: &str) -> String {
    let cleaned: String = title
        .chars()
        .map(|c| match c {
            '(' | ')' | '[' | ']' | '{' | '}' => ' ',
            _ => c,
        })
        .collect();
    cleaned.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn variant_search_keyword(tag: &str) -> &'static str {
    match tag {
        "sped_up" => "speed up",
        "slowed" => "slowed",
        "reverb" => "reverb",
        "remix" => "remix",
        "acoustic" => "acoustic",
        "live" => "live",
        "instrumental" => "instrumental",
        "karaoke" => "karaoke",
        "8d" => "8d audio",
        "piano" => "piano",
        "cover" => "cover",
        "extended" => "extended",
        "bass" => "bass boosted",
        _ => "",
    }
}

fn build_search_queries(title: &str, artist: &str) -> Vec<String> {
    let artists = split_artists(artist);
    let primary = artists.first().cloned().unwrap_or_default();
    let multi = if artists.len() > 1 {
        artists.iter().take(2).cloned().collect::<Vec<_>>().join(" ")
    } else {
        String::new()
    };
    let base = base_title_clean(title);
    let base_or_title = if base.is_empty() {
        title_without_parens(title)
    } else {
        base
    };
    let raw_clean = title_without_parens(title);
    let want_vars = extract_variant_tags(title);

    let mut out: Vec<String> = Vec::new();
    let mut push = |q: String| {
        let trimmed = q.split_whitespace().collect::<Vec<_>>().join(" ");
        if !trimmed.is_empty() && !out.iter().any(|x| x.eq_ignore_ascii_case(&trimmed)) {
            out.push(trimmed);
        }
    };

    if want_vars.contains(&"sped_up") {
        if !multi.is_empty() {
            push(format!("{multi} {base_or_title} speed up"));
            push(format!("{multi} {base_or_title} sped up"));
        }
        push(format!("{primary} {base_or_title} speed up"));
        push(format!("{primary} {base_or_title} sped up"));
        push(format!("{primary} {raw_clean}"));
    } else if want_vars.contains(&"slowed") {
        let wants_rev = want_vars.contains(&"reverb");
        if wants_rev {
            if !multi.is_empty() {
                push(format!("{multi} {base_or_title} slowed reverb"));
                push(format!("{multi} {base_or_title} slowed"));
            }
            push(format!("{primary} {base_or_title} slowed reverb"));
            push(format!("{primary} {base_or_title} slowed"));
        } else {
            if !multi.is_empty() {
                push(format!("{multi} {base_or_title} slowed"));
                push(format!("{multi} {base_or_title} slowed reverb"));
            }
            push(format!("{primary} {base_or_title} slowed"));
            push(format!("{primary} {base_or_title} slowed reverb"));
        }
    } else if !want_vars.is_empty() {
        if !multi.is_empty() {
            push(format!("{multi} {raw_clean}"));
        }
        push(format!("{primary} {raw_clean}"));
        let kw = variant_search_keyword(want_vars[0]);
        if !kw.is_empty() {
            push(format!("{primary} {base_or_title} {kw}"));
        }
    } else {
        let trimmed_art = artist.trim();
        let is_band_connector = !trimmed_art.contains(',')
            && (trimmed_art.contains(" & ")
                || trimmed_art.to_lowercase().contains(" и ")
                || trimmed_art.to_lowercase().contains(" and "));
        if is_band_connector {
            push(format!("{trimmed_art} {title}"));
        }
        push(format!("{primary} {title}"));
        if !multi.is_empty() {
            push(format!("{multi} {base_or_title}"));
        }
        push(format!("{primary} {base_or_title}"));
    }

    out.truncate(4);
    out
}

/// One search on one service with polite per-provider pacing and an explicit
/// network timeout so a blocked provider fails fast instead of freezing the import.
async fn search_source(query: &str, source: &str) -> anyhow::Result<Vec<Track>> {
    pace_provider(source).await;
    if source == "bandcamp" {
        let q = query.to_string();
        let res = tokio::time::timeout(
            Duration::from_secs(9),
            on_local(move || async move {
                use polyhrome_shared::Provider;
                let mut found = Vec::new();
                let _ = polyhrome_provider_bandcamp::BandcampProvider::new()
                    .search(&q, &mut |b| found.extend(b))
                    .await;
                found
            }),
        )
        .await;
        return match res {
            Ok(Some(found)) => {
                note_provider_ok("bandcamp");
                Ok(found.into_iter().map(to_track).collect())
            }
            _ => {
                note_provider_err("bandcamp");
                Err(anyhow::anyhow!("Bandcamp search unavailable"))
            }
        };
    }
    if source == "external" {
        let res = tokio::time::timeout(
            Duration::from_secs(8),
            polyhrome_provider_external::search_tracks(query),
        )
        .await;
        return match res {
            Ok(Ok(items)) => {
                note_provider_ok("external");
                Ok(items.into_iter().map(to_track).collect())
            }
            Ok(Err(e)) => {
                note_provider_err("external");
                Err(e.into())
            }
            Err(_) => {
                note_provider_err("external");
                Err(anyhow::anyhow!("external search timeout"))
            }
        };
    }
    let is_yt = matches!(source, "youtube" | "youtube_us" | "youtube_videos");
    let budget = if is_yt {
        Duration::from_secs(6)
    } else {
        Duration::from_secs(9)
    };
    let res = tokio::time::timeout(budget, async {
        match source {
            "youtube" => polyhrome_provider_youtube::search_music(query).await,
            "youtube_us" => polyhrome_provider_youtube::search_music_us(query).await,
            "youtube_videos" => polyhrome_provider_youtube::search_videos(query).await,
            _ => polyhrome_provider_soundcloud::search_tracks(query).await,
        }
    })
    .await;
    match res {
        Ok(Ok(items)) => {
            note_provider_ok(source);
            if source == "youtube" {
                note_yt_success();
            }
            Ok(items.into_iter().map(to_track).collect())
        }
        Ok(Err(e)) => {
            note_provider_err(source);
            if source == "youtube" {
                note_yt_failure();
            }
            Err(e.into())
        }
        Err(_) => {
            note_provider_err(source);
            if source == "youtube" {
                note_yt_failure();
            }
            Err(anyhow::anyhow!("{source} search timeout"))
        }
    }
}

/// The copies that are clearly this song, best first, with their scores.
fn ranked_scored(found: Vec<Track>, title: &str, artist: &str, duration_sec: f64) -> Vec<(i32, Track)> {
    let mut scored: Vec<(i32, Track)> = found
        .into_iter()
        .filter_map(|t| score(&t, title, artist, duration_sec).map(|s| (s, t)))
        .filter(|(s, _)| *s >= 3)
        .collect();
    scored.sort_by_key(|(s, _)| -*s);
    scored
}

/// Whether this copy actually plays here: its stream resolves (a SoundCloud Go+ preview,
/// a blocked or removed video don't). The answer is cached, so the first play is quicker.
pub(crate) async fn plays(t: &Track) -> bool {
    let budget = if t.source == "youtube" {
        Duration::from_secs(7)
    } else {
        Duration::from_secs(10)
    };
    tokio::time::timeout(budget, super::core::resolves(&t.source, &t.id))
        .await
        .unwrap_or(false)
}

/// Picks the best playable candidate without hammering provider playback endpoints:
/// - YouTube Music search results carry valid official IDs and are accepted directly
///   (zero InnerTube `player` bot-check hits during transfer; local proxy handles DPI fallback).
/// - SoundCloud search already filters out Go+ previews and DRM; full uploads (`> 35s`)
///   are accepted fast, while short/unknown durations verify at most the top 2 candidates politely.
/// - Bandcamp verifies at most the top 2 candidates politely.
async fn first_playable_scored(cands: Vec<(i32, Track)>) -> Option<(i32, Track)> {
    let first_src = cands.first()?.1.source.as_str();
    if first_src == "youtube" {
        return cands.into_iter().find(|(_, t)| !t.id.is_empty());
    }
    if first_src == "soundcloud" {
        for (s, t) in cands.into_iter().take(2) {
            if t.duration_sec > 35.0 && !t.id.is_empty() {
                return Some((s, t));
            }
            pace_provider("soundcloud").await;
            if plays(&t).await {
                return Some((s, t));
            }
        }
        return None;
    }
    for (s, t) in cands.into_iter().take(2) {
        pace_provider("bandcamp").await;
        if plays(&t).await {
            return Some((s, t));
        }
    }
    None
}

fn filter_out_skip(found: Vec<Track>, skip: Option<(&str, &str)>) -> Vec<Track> {
    match skip {
        Some((skip_s, skip_i)) => found
            .into_iter()
            .filter(|t| !(t.source == skip_s && t.id == skip_i))
            .collect(),
        None => found,
    }
}

/// Ok(Some) found · Ok(None) at least one provider answered and nothing fits/plays ·
/// Err = all tried providers failed with network errors.
///
/// Uses atomic round-robin across YouTube Music & SoundCloud (or prioritizes `preferred_source`
/// when importing from a native platform like YouTube / SoundCloud) with per-provider pacing
/// so bursts are halved and anti-bot rate limits are avoided; Bandcamp acts as 3rd fallback.
async fn match_once_with_priority(
    title: &str,
    artist: &str,
    duration_sec: f64,
    preferred_source: Option<&str>,
) -> anyhow::Result<Option<Track>> {
    match_once_inner(title, artist, duration_sec, preferred_source, None).await
}

async fn match_once_inner(
    title: &str,
    artist: &str,
    duration_sec: f64,
    preferred_source: Option<&str>,
    skip: Option<(&str, &str)>,
) -> anyhow::Result<Option<Track>> {
    let queries = build_search_queries(title, artist);
    if queries.is_empty() {
        return Ok(None);
    }

    let rr = RR_IDX.fetch_add(1, AtomicOrdering::Relaxed);
    let primary_order = provider_order_for(preferred_source, rr);
    let want_vars = extract_variant_tags(title);
    let has_variant = !want_vars.is_empty();
    let early_threshold = if has_variant {
        54
    } else if artist.trim().is_empty() {
        7
    } else {
        12
    };

    let mut any_answered_ok = false;
    let mut last_err: Option<anyhow::Error> = None;
    let mut best_overall: Option<(i32, Track)> = None;
    let mut tried_queries: Vec<String> = Vec::with_capacity(queries.len() + 6);

    for query in &queries {
        tried_queries.push(query.to_lowercase());
        for &source in &primary_order {
            if source == "youtube" && yt_is_skipped() {
                continue;
            }
            match search_source(query, source).await {
                Ok(found) => {
                    any_answered_ok = true;
                    let cands = ranked_scored(filter_out_skip(found, skip), title, artist, duration_sec);
                    if let Some((s, t)) = first_playable_scored(cands).await {
                        if s >= early_threshold {
                            return Ok(Some(t));
                        }
                        if best_overall.as_ref().is_none_or(|(prev_s, _)| s > *prev_s) {
                            best_overall = Some((s, t));
                        }
                    }
                }
                Err(e) => {
                    last_err = Some(e);
                }
            }
        }
        if !has_variant && best_overall.as_ref().is_some_and(|(s, _)| *s >= 10) {
            return Ok(best_overall.map(|(_, t)| t));
        }
    }

    if let Some((_, t)) = best_overall {
        return Ok(Some(t));
    }

    // Fallback 1: archive/vault/OST-stripped, 2nd-artist, de-stylized, or ASCII slowed queries.
    let artists_vec = split_artists(artist);
    let first_artist = artists_vec.first().cloned().unwrap_or_default();
    let clean_base = base_title_clean(title);
    let clean_base_chars = clean_base.chars().count();
    let var_suffix = want_vars
        .first()
        .map(|v| variant_search_keyword(v))
        .unwrap_or("");

    let mut extra_queries: Vec<String> = Vec::new();
    let mut push_extra = |q: String| {
        let trimmed = q.split_whitespace().collect::<Vec<_>>().join(" ");
        let low = trimmed.to_lowercase();
        if !trimmed.is_empty()
            && !tried_queries.iter().any(|x| x == &low)
            && !extra_queries.iter().any(|x| x.eq_ignore_ascii_case(&trimmed))
        {
            extra_queries.push(trimmed);
        }
    };

    for seg in extract_bracketed_segments(&artist.to_lowercase()) {
        let seg_l = seg.trim();
        if seg_l.contains("soundtrack") || seg_l.contains("ost") {
            let core_alb = strip_channel_suffixes(seg_l);
            if !core_alb.is_empty() {
                push_extra(format!("{core_alb} OST {title}"));
            }
        }
    }
    if let Some(alb) = get_import_album_hint(title, artist) {
        let alb_l = alb.to_lowercase();
        if alb_l.contains("soundtrack") || alb_l.contains("ost") {
            let core_alb = strip_channel_suffixes(&alb);
            if !core_alb.is_empty() {
                push_extra(format!("{core_alb} OST {title}"));
            }
        }
    }
    if let Some(stem) = has_archive_alias_suffix(&first_artist) {
        push_extra(if var_suffix.is_empty() {
            format!("{stem} {clean_base}")
        } else {
            format!("{stem} {clean_base} {var_suffix}")
        });
    }
    if artists_vec.len() >= 2 && clean_base_chars >= 2 {
        let second = strip_channel_suffixes(&artists_vec[1]);
        if !second.is_empty() {
            push_extra(if var_suffix.is_empty() {
                format!("{second} {clean_base}")
            } else {
                format!("{second} {clean_base} {var_suffix}")
            });
        }
    }
    if clean_base_chars >= 1 && !first_artist.is_empty() {
        let alt_artist = destylize_query_artist(&first_artist);
        push_extra(if var_suffix.is_empty() {
            format!("{alt_artist} {clean_base}")
        } else {
            format!("{alt_artist} {clean_base} {var_suffix}")
        });
    }
    if has_variant {
        let ascii_title: String = title_without_parens(title)
            .chars()
            .map(|c| if c.is_ascii() { c } else { ' ' })
            .collect();
        let ascii_clean = ascii_title.split_whitespace().collect::<Vec<_>>().join(" ");
        if ascii_clean.len() >= 6 {
            push_extra(format!("{first_artist} {ascii_clean}"));
        }
    }

    for alt_q in extra_queries.into_iter().take(3) {
        tried_queries.push(alt_q.to_lowercase());
        for &source in &primary_order {
            if source == "youtube" && yt_is_skipped() {
                continue;
            }
            match search_source(&alt_q, source).await {
                Ok(found) => {
                    any_answered_ok = true;
                    let cands = ranked_scored(filter_out_skip(found, skip), title, artist, duration_sec);
                    if let Some((s, t)) = first_playable_scored(cands).await {
                        if s >= early_threshold {
                            return Ok(Some(t));
                        }
                        if best_overall.as_ref().is_none_or(|(prev_s, _)| s > *prev_s) {
                            best_overall = Some((s, t));
                        }
                    }
                }
                Err(e) => {
                    if last_err.is_none() {
                        last_err = Some(e);
                    }
                }
            }
        }
        if let Some((_, t)) = best_overall {
            return Ok(Some(t));
        }
    }

    // Fallback 2: YouTube Music US catalog + YouTube Music Videos (when YT isn't circuit-skipped),
    // including archive/vault/throwaways/reuploads base artist & album queries.
    if !yt_is_skipped() {
        let mut yt_fallback_queries: Vec<String> = Vec::new();
        let mut push_yt_fb = |q: String| {
            let trimmed = q.split_whitespace().collect::<Vec<_>>().join(" ");
            if !trimmed.is_empty() && !yt_fallback_queries.iter().any(|x| x.eq_ignore_ascii_case(&trimmed)) {
                yt_fallback_queries.push(trimmed);
            }
        };
        if let Some(seg) = extract_bracketed_segments(&artist.to_lowercase())
            .into_iter()
            .find(|s| s.contains("soundtrack") || s.contains("ost"))
        {
            push_yt_fb(format!("{} OST {}", strip_channel_suffixes(&seg), title));
        } else {
            push_yt_fb(queries[0].clone());
        }
        if let Some(stem) = has_archive_alias_suffix(&first_artist) {
            push_yt_fb(if var_suffix.is_empty() {
                format!("{stem} {clean_base}")
            } else {
                format!("{stem} {clean_base} {var_suffix}")
            });
            if let Some(alb) = get_import_album_hint(title, artist) {
                let alb_l = fold_diacritics_and_lower(&alb);
                if !alb_l.is_empty()
                    && alb_l != clean_base
                    && !matches!(alb_l.as_str(), "throwaways" | "archive" | "vault" | "reuploads")
                {
                    push_yt_fb(format!("{stem} {alb} {clean_base}"));
                }
            }
        }
        for yt_q in yt_fallback_queries.into_iter().take(3) {
            for &yt_src in &["youtube_us", "youtube_videos"] {
                match search_source(&yt_q, yt_src).await {
                    Ok(found) => {
                        any_answered_ok = true;
                        let cands = ranked_scored(filter_out_skip(found, skip), title, artist, duration_sec);
                        if let Some((s, t)) = first_playable_scored(cands).await {
                            if s >= early_threshold {
                                return Ok(Some(t));
                            }
                            if best_overall.as_ref().is_none_or(|(prev_s, _)| s > *prev_s) {
                                best_overall = Some((s, t));
                            }
                        }
                    }
                    Err(e) => {
                        if last_err.is_none() {
                            last_err = Some(e);
                        }
                    }
                }
            }
            if let Some((_, t)) = best_overall {
                return Ok(Some(t));
            }
        }
    }

    // Fallback 3: title-only query (strictly verified against artist inside `score()`).
    if clean_base_chars >= 6 {
        let title_q = if var_suffix.is_empty() {
            clean_base.clone()
        } else {
            format!("{clean_base} {var_suffix}")
        };
        if !tried_queries.iter().any(|x| x == &title_q.to_lowercase()) {
            tried_queries.push(title_q.to_lowercase());
            for &source in &primary_order {
                if source == "youtube" && yt_is_skipped() {
                    continue;
                }
                match search_source(&title_q, source).await {
                    Ok(found) => {
                        any_answered_ok = true;
                        let cands = ranked_scored(filter_out_skip(found, skip), title, artist, duration_sec);
                        if let Some((s, t)) = first_playable_scored(cands).await {
                            if s >= early_threshold {
                                return Ok(Some(t));
                            }
                            if best_overall.as_ref().is_none_or(|(prev_s, _)| s > *prev_s) {
                                best_overall = Some((s, t));
                            }
                        }
                    }
                    Err(e) => {
                        if last_err.is_none() {
                            last_err = Some(e);
                        }
                    }
                }
            }
            if let Some((_, t)) = best_overall {
                return Ok(Some(t));
            }
        }
    }

    // Fallback 4: Bandcamp, then External (Archive/Audius/Hearthis/Bilibili/Piped).
    let bc_q = if !first_artist.is_empty() && clean_base_chars >= 3 {
        format!("{first_artist} {clean_base}")
    } else {
        queries[0].clone()
    };
    for &extra_src in &["bandcamp", "external"] {
        match search_source(&bc_q, extra_src).await {
            Ok(found) => {
                any_answered_ok = true;
                let cands = ranked_scored(filter_out_skip(found, skip), title, artist, duration_sec);
                if let Some((_, t)) = first_playable_scored(cands).await {
                    return Ok(Some(t));
                }
            }
            Err(err) => {
                if last_err.is_none() {
                    last_err = Some(err);
                }
            }
        }
    }

    if any_answered_ok {
        Ok(None)
    } else {
        Err(last_err.unwrap_or_else(|| anyhow::anyhow!("Поиск недоступен")))
    }
}

async fn match_once(title: &str, artist: &str, duration_sec: f64) -> anyhow::Result<Option<Track>> {
    match_once_with_priority(title, artist, duration_sec, None).await
}

/// Preserves a Spotify track's canonical identity (`source: "spotify"`, 22-char `id`,
/// title, artist, album/single cover, duration) while warming `SUBST` with the verified
/// playable audio stream (`youtube` / `soundcloud` / `bandcamp`) and inheriting HD artwork
/// when the Spotify item (e.g. playlist entry or Exportify CSV row) lacked one.
fn merge_spotify_with_playable(sp: &Track, playable: &Track) -> Track {
    remember_substitution("spotify", &sp.id, &playable.source, &playable.id);
    let title = if sp.title.trim().is_empty() {
        playable.title.clone()
    } else {
        sp.title.clone()
    };
    let artist = if sp.artist.trim().is_empty() {
        playable.artist.clone()
    } else {
        sp.artist.clone()
    };
    let artwork = sp
        .artwork
        .clone()
        .filter(|u| !u.trim().is_empty())
        .or_else(|| playable.artwork.clone().filter(|u| !u.trim().is_empty()));
    let duration_sec = if sp.duration_sec.is_finite() && sp.duration_sec > 0.0 {
        sp.duration_sec
    } else if playable.duration_sec.is_finite() && playable.duration_sec > 0.0 {
        playable.duration_sec
    } else {
        0.0
    };
    make_spotify_track(sp.id.clone(), title, artist, artwork, duration_sec)
}

/// Polite, rate-limited Spotify catalog identity lookup used ONLY for plain-text lists
/// imported under the Spotify tab (where `it.track` is `None`). Immediately trips a per-run
/// circuit breaker on any 429/403/network/timeout error so transfer speed is never harmed.
async fn try_attach_spotify_identity(
    title: &str,
    artist: &str,
    duration_sec: f64,
    playable: Track,
) -> Track {
    if SP_SKIP_IN_IMPORT.load(AtomicOrdering::Relaxed) || CANCEL.load(Ordering::SeqCst) {
        return playable;
    }
    let Some(query) = build_search_queries(title, artist).into_iter().next() else {
        return playable;
    };
    let wait = {
        let now = Instant::now();
        let mut next_at = NEXT_SP_AT.lock().unwrap_or_else(|p| p.into_inner());
        let target = if *next_at > now { *next_at } else { now };
        *next_at = target + Duration::from_millis(SP_IMPORT_PACE_MS);
        target.saturating_duration_since(now)
    };
    if !wait.is_zero() {
        tokio::time::sleep(wait).await;
    }
    if SP_SKIP_IN_IMPORT.load(AtomicOrdering::Relaxed) || CANCEL.load(Ordering::SeqCst) {
        return playable;
    }
    let found = match polyhrome_provider_spotify::search_tracks_fast(&query, Duration::from_secs(3)).await {
        Ok(cands) => cands,
        Err(_) => {
            SP_SKIP_IN_IMPORT.store(true, AtomicOrdering::SeqCst);
            return playable;
        }
    };
    let has_variant = !extract_variant_tags(title).is_empty();
    let min_score = if has_variant { 50 } else { 9 };
    let eff_dur = if duration_sec > 0.0 {
        duration_sec
    } else {
        playable.duration_sec
    };
    let best_sp = found
        .into_iter()
        .filter(|c| c.provider_id == "spotify" && is_valid_spotify_id(&c.external_id))
        .map(to_track)
        .filter_map(|t| score(&t, title, artist, eff_dur).map(|s| (s, t)))
        .filter(|(s, _)| *s >= min_score)
        .max_by_key(|(s, _)| *s)
        .map(|(_, t)| t);
    match best_sp {
        Some(sp) => merge_spotify_with_playable(&sp, &playable),
        None => playable,
    }
}

/// Other copies of a song on YouTube Music, SoundCloud and Bandcamp, best first,
/// without `skip` (source, id): what plays instead when that one won't (Go+ preview,
/// blocked video, catalog-only track, or manual source switch).
///
/// Uses bounded per-provider timeouts inside `tokio::join!` so one blocked provider
/// never stalls substitution, prioritizes SoundCloud first when switching away from
/// YouTube, and strictly excludes `skip` and catalog-only sources (Ticket #59).
pub(crate) async fn alternatives(
    title: &str,
    artist: &str,
    duration_sec: f64,
    skip: (&str, &str),
) -> Vec<Track> {
    let Some(query) = build_search_queries(title, artist).into_iter().next() else {
        return Vec::new();
    };
    let prefer_sc_first = skip.0 == "youtube";
    let (sc_res, yt_res, bc_res) = tokio::join!(
        tokio::time::timeout(
            Duration::from_millis(4500),
            search_source(&query, "soundcloud"),
        ),
        async {
            if yt_is_skipped() {
                return Err(anyhow::anyhow!("youtube circuit skipped"));
            }
            match tokio::time::timeout(
                Duration::from_millis(3800),
                search_source(&query, "youtube"),
            )
            .await
            {
                Ok(inner) => inner,
                Err(_) => Err(anyhow::anyhow!("youtube alternatives timeout")),
            }
        },
        tokio::time::timeout(
            Duration::from_millis(2500),
            search_source(&query, "bandcamp"),
        ),
    );
    let sc = sc_res.ok().and_then(Result::ok).unwrap_or_default();
    let yt = yt_res.ok().unwrap_or_default();
    let bc = bc_res.ok().and_then(Result::ok).unwrap_or_default();

    let mut scored: Vec<(i32, Track)> = sc
        .into_iter()
        .chain(yt)
        .chain(bc)
        .filter(|t| {
            !(t.source == skip.0 && t.id == skip.1)
                && t.source != "spotify"
                && t.source != "catalog"
        })
        .filter_map(|t| score(&t, title, artist, duration_sec).map(|s| (s, t)))
        .filter(|(s, _)| *s >= 3)
        .collect();
    if prefer_sc_first {
        // When switching away from YouTube, SoundCloud candidates lead ahead of other
        // YouTube videos while still ordering by match score within each tier.
        scored.sort_by(|(sa, ta), (sb, tb)| {
            let tier = |src: &str| match src {
                "soundcloud" => 0u8,
                "bandcamp" => 1u8,
                "youtube" => 2u8,
                _ => 3u8,
            };
            tier(&ta.source).cmp(&tier(&tb.source)).then_with(|| sb.cmp(sa))
        });
    } else {
        scored.sort_by_key(|(s, _)| -*s);
    }
    let out: Vec<Track> = scored.into_iter().map(|(_, t)| t).take(6).collect();
    if !out.is_empty() {
        return out;
    }
    let pref = prefer_sc_first.then_some("soundcloud");
    if let Ok(Ok(Some(t))) = tokio::time::timeout(
        Duration::from_secs(6),
        match_once_inner(title, artist, duration_sec, pref, Some(skip)),
    )
    .await
    {
        if !(t.source == skip.0 && t.id == skip.1)
            && t.source != "spotify"
            && t.source != "catalog"
        {
            return vec![t];
        }
    }
    Vec::new()
}

/// Finds "artist — title" here (YouTube Music, then SoundCloud). None when nothing is
/// clearly the same song — a wrong match is worse than a gap the user can see.
pub async fn import_match(title: String, artist: String, duration_sec: f64) -> Option<Track> {
    RT.spawn(async move { match_once(&title, &artist, duration_sec).await.ok().flatten() }).await.ok().flatten()
}

// ───────────────────────── background import job
// Runs in the core's runtime, independent of the screen: leaving the app or the page
// doesn't stop it, only `import_cancel` does. Network trouble is waited out instead of
// counted as "not found".

use std::sync::atomic::Ordering;
use std::sync::Mutex;

#[derive(Debug, Clone, Default)]
pub struct ImportJob {
    pub running: bool,
    pub cancelled: bool,
    pub name: String,
    pub playlist_id: String,
    pub total: u32,
    pub done: u32,
    pub found: u32,
    /// "artist — title" the services answered for but had nothing that fits.
    pub not_found: Vec<String>,
    /// Couldn't be checked (no connection for minutes): worth another try later.
    pub failed: Vec<String>,
    /// Waiting for the network right now.
    pub waiting: bool,
}

static JOB: Mutex<Option<ImportJob>> = Mutex::new(None);
static CANCEL: AtomicBool = AtomicBool::new(false);

fn job<R>(f: impl FnOnce(&mut ImportJob) -> R) -> Option<R> {
    JOB.lock().unwrap_or_else(|p| p.into_inner()).as_mut().map(f)
}

/// The current (or last finished) import, for the progress screen.
pub fn import_status() -> Option<ImportJob> {
    JOB.lock().unwrap_or_else(|p| p.into_inner()).clone()
}

pub fn import_cancel() {
    CANCEL.store(true, Ordering::SeqCst);
}

/// Forgets a finished import (the screen starts fresh).
pub fn import_clear() {
    let mut j = JOB.lock().unwrap_or_else(|p| p.into_inner());
    if j.as_ref().is_some_and(|j| !j.running) {
        *j = None;
    }
}

enum Outcome {
    Found(Track),
    NotFound,
    Failed,
    Cancelled,
}

async fn match_with_retry(
    title: &str,
    artist: &str,
    duration_sec: f64,
    preferred_source: Option<&str>,
) -> Outcome {
    const WAITS_SEC: [u64; 6] = [2, 4, 6, 10, 15, 15];
    for (attempt, &wait) in WAITS_SEC.iter().enumerate() {
        if CANCEL.load(Ordering::SeqCst) {
            return Outcome::Cancelled;
        }
        match match_once_with_priority(title, artist, duration_sec, preferred_source).await {
            Ok(Some(t)) => return Outcome::Found(t),
            Ok(None) => return Outcome::NotFound,
            Err(_) => {
                if attempt + 1 >= WAITS_SEC.len() {
                    break;
                }
                job(|j| j.waiting = true);
                for _ in 0..wait * 2 {
                    if CANCEL.load(Ordering::SeqCst) {
                        return Outcome::Cancelled;
                    }
                    tokio::time::sleep(Duration::from_millis(500)).await;
                }
            }
        }
    }
    Outcome::Failed
}

/// Starts moving `list` into a new playlist `name` (and likes, if `like`).
pub fn import_start(list: ImportList, name: String, like: bool) -> anyhow::Result<()> {
    let name = if name.trim().is_empty() { list.name.clone() } else { name.trim().to_string() };
    let total = list.items.len() as u32;
    let prev = {
        let mut j = JOB.lock().unwrap_or_else(|p| p.into_inner());
        anyhow::ensure!(!j.as_ref().is_some_and(|j| j.running), "Перенос уже идёт");
        CANCEL.store(false, Ordering::SeqCst);
        j.replace(ImportJob {
            running: true,
            name: name.clone(),
            playlist_id: String::new(),
            total,
            ..Default::default()
        })
    };
    reset_yt_circuit();
    reset_sp_import_circuit();
    let playlist = match super::library::create_playlist(name) {
        Ok(p) => p,
        Err(e) => {
            *JOB.lock().unwrap_or_else(|p| p.into_inner()) = prev;
            return Err(e);
        }
    };
    job(|j| j.playlist_id = playlist.id.clone());
    RT.spawn(run(list.service, list.items, playlist.id, like));
    Ok(())
}

async fn run(service: String, items: Vec<ImportItem>, playlist_id: String, like: bool) {
    use futures_util::StreamExt;
    const FLUSH_BATCH_SIZE: usize = 20;
    const FLUSH_INTERVAL: Duration = Duration::from_millis(1500);

    reset_sp_import_circuit();
    let preferred_audio_source: Option<&'static str> = match service.as_str() {
        "youtube" => Some("youtube"),
        "soundcloud" => Some("soundcloud"),
        _ => None,
    };
    let is_spotify_service = service == "spotify";

    let n = items.len();
    // Reserve one monotonic timestamp anchor for the whole import so tracks flushed
    // in later batches keep strictly older timestamps than earlier batches (index 0
    // stays newest / top of Favorites, index n-1 stays oldest / bottom of this import).
    let fav_anchor = if like && n > 0 {
        super::library::reserve_import_favorites_anchor(n).ok()
    } else {
        None
    };
    enum SlotOutcome {
        Found(Track),
        NotFound(String),
        Failed(String),
        Cancelled,
    }

    // Decided result per position: preserved in strict source order 0..n for tracks,
    // not_found, and failed lists alike.
    let mut results: Vec<Option<SlotOutcome>> = (0..n).map(|_| None).collect();
    let mut flushed = 0usize;
    let mut pending_tracks: Vec<(usize, Track)> = Vec::new();
    let mut seen_ids: HashSet<(String, String)> = HashSet::new();
    let mut seen_meta: HashSet<String> = HashSet::new();
    let mut last_flush = Instant::now();
    // Every item goes through the check:
    // - Spotify items carry a canonical 22-char Spotify identity; we ALWAYS match a playable audio
    //   source (YT/SC/BC) to verify playability, grab HD artwork, and warm SUBST, while keeping
    //   the pure `spotify` Track identity.
    // - Direct YouTube / SoundCloud tracks keep their fast path; fallback prioritizes their source.
    // - Plain-text / Yandex / VK / Apple items match with `preferred_audio_source` (balanced RR
    //   for non-native platforms, or YT/SC first for native tabs, plus polite Spotify identity
    //   attachment for plain-text imports on the Spotify tab).
    let pending: Vec<usize> = (0..items.len()).collect();
    let label = |it: &ImportItem| if it.artist.is_empty() { it.title.clone() } else { format!("{} — {}", it.artist, it.title) };
    let mut stream = futures_util::stream::iter(pending.into_iter().map(|i| {
        let it = items[i].clone();
        async move {
            if let Some(t) = &it.track {
                if t.source == "spotify" && is_valid_spotify_id(&t.id) {
                    return match match_with_retry(&it.title, &it.artist, it.duration_sec, None).await {
                        Outcome::Found(playable) => {
                            (i, Outcome::Found(merge_spotify_with_playable(t, &playable)))
                        }
                        other => (i, other),
                    };
                }
                if (t.source == "youtube" && !t.id.is_empty())
                    || (t.source == "soundcloud" && t.duration_sec > 35.0 && !t.id.is_empty())
                {
                    return (i, Outcome::Found(t.clone()));
                }
                if plays(t).await {
                    return (i, Outcome::Found(t.clone()));
                }
            }
            match match_with_retry(&it.title, &it.artist, it.duration_sec, preferred_audio_source).await {
                Outcome::Found(playable) if is_spotify_service && it.track.is_none() => {
                    let merged = try_attach_spotify_identity(
                        &it.title,
                        &it.artist,
                        it.duration_sec,
                        playable,
                    )
                    .await;
                    (i, Outcome::Found(merged))
                }
                other => (i, other),
            }
        }
    }))
    .buffer_unordered(4);

    // Batches decided prefix into the playlist in source order (every N tracks / interval, plus at end)
    // to avoid O(N²) full playlist rewrites on large imports.
    let flush = |results: &Vec<Option<SlotOutcome>>,
                 flushed: &mut usize,
                 pending_tracks: &mut Vec<(usize, Track)>,
                 seen_ids: &mut HashSet<(String, String)>,
                 seen_meta: &mut HashSet<String>,
                 last_flush: &mut Instant,
                 force: bool| {
        let mut nf_batch: Vec<String> = Vec::new();
        let mut fail_batch: Vec<String> = Vec::new();
        while *flushed < results.len() {
            let idx = *flushed;
            match &results[idx] {
                Some(SlotOutcome::Found(t)) => {
                    let id_key = (t.source.clone(), t.id.clone());
                    let meta_key = track_dedup_key(&t.artist, &t.title);
                    let id_new = id_key.1.is_empty() || seen_ids.insert(id_key);
                    let meta_new = meta_key.is_empty() || seen_meta.insert(meta_key);
                    if id_new && meta_new {
                        pending_tracks.push((idx, t.clone()));
                    }
                }
                Some(SlotOutcome::NotFound(l)) => nf_batch.push(l.clone()),
                Some(SlotOutcome::Failed(l)) => fail_batch.push(l.clone()),
                Some(SlotOutcome::Cancelled) => {}
                None if force => {}
                None => break,
            }
            *flushed += 1;
        }
        if !nf_batch.is_empty() || !fail_batch.is_empty() {
            job(|j| {
                j.not_found.extend(nf_batch);
                j.failed.extend(fail_batch);
            });
        }
        if !pending_tracks.is_empty()
            && (force
                || pending_tracks.len() >= FLUSH_BATCH_SIZE
                || last_flush.elapsed() >= FLUSH_INTERVAL)
        {
            let batch = std::mem::take(pending_tracks);
            let playlist_batch: Vec<Track> = batch.iter().map(|(_, t)| t.clone()).collect();
            let _ = super::library::append_tracks_to_playlist(&playlist_id, playlist_batch);
            if like {
                if let Some(anchor) = fav_anchor {
                    let _ = super::library::like_imported_tracks_batch(anchor, batch);
                } else {
                    let fallback: Vec<Track> = batch.into_iter().map(|(_, t)| t).collect();
                    let _ = super::library::like_tracks(fallback);
                }
            }
            *last_flush = Instant::now();
        }
    };

    while let Some((i, outcome)) = stream.next().await {
        match outcome {
            Outcome::Found(t) => {
                results[i] = Some(SlotOutcome::Found(t));
                job(|j| {
                    j.found += 1;
                    j.done += 1;
                    j.waiting = false;
                });
            }
            Outcome::NotFound => {
                results[i] = Some(SlotOutcome::NotFound(label(&items[i])));
                job(|j| {
                    j.done += 1;
                    j.waiting = false;
                });
            }
            Outcome::Failed => {
                results[i] = Some(SlotOutcome::Failed(label(&items[i])));
                job(|j| {
                    j.done += 1;
                });
            }
            Outcome::Cancelled => results[i] = Some(SlotOutcome::Cancelled),
        }
        flush(
            &results,
            &mut flushed,
            &mut pending_tracks,
            &mut seen_ids,
            &mut seen_meta,
            &mut last_flush,
            false,
        );
    }
    // Cancelled or finished: whatever was found goes in.
    flush(
        &results,
        &mut flushed,
        &mut pending_tracks,
        &mut seen_ids,
        &mut seen_meta,
        &mut last_flush,
        true,
    );
    flush_subst_cache().await;
    let cancelled = CANCEL.load(Ordering::SeqCst);
    job(|j| {
        j.running = false;
        j.waiting = false;
        j.cancelled = cancelled;
    });
}

#[cfg(test)]
mod unit_tests {
    use super::*;

    #[test]
    fn parses_yandex_playlist_and_album_variants() {
        let s1 = segments("https://music.yandex.ru/playlists/636d2947-3ec1-a5d6-9a11-a28fdaaa8fb7?utm_source=desktop&utm_medium=copy_link");
        assert_eq!(
            parse_yandex_target(&s1).map(|(u, _)| u),
            Some("https://api.music.yandex.net/playlist/636d2947-3ec1-a5d6-9a11-a28fdaaa8fb7".into())
        );
        let s2 = segments("https://music.yandex.ru/playlist/636d2947-3ec1-a5d6-9a11-a28fdaaa8fb7");
        assert_eq!(
            parse_yandex_target(&s2).map(|(u, _)| u),
            Some("https://api.music.yandex.net/playlist/636d2947-3ec1-a5d6-9a11-a28fdaaa8fb7".into())
        );
        let s3 = segments("https://music.yandex.ru/users/music-blog/playlists/2131");
        assert_eq!(
            parse_yandex_target(&s3),
            Some((
                "https://api.music.yandex.net/users/music-blog/playlists/2131".into(),
                Some(("music-blog".into(), "2131".into())),
            ))
        );
    }

    #[test]
    fn score_handles_yo_and_cyrillic_latin_translit() {
        let sc_track = Track {
            source: "soundcloud".into(),
            id: "1".into(),
            title: "Нюша - Отображенье".into(),
            artist: "fan_upload".into(),
            artwork: None,
            duration_sec: 218.0,
            url: String::new(),
        };
        assert!(score(&sc_track, "Отображенье", "NYUSHA", 218.0).is_some());

        let sc_yo = Track {
            source: "soundcloud".into(),
            id: "2".into(),
            title: "Monetochka - Vse proshlo".into(),
            artist: "Monetochka".into(),
            artwork: None,
            duration_sec: 190.0,
            url: String::new(),
        };
        assert!(score(&sc_yo, "Всё прошло", "Монеточка", 190.0).is_some());
    }

    #[test]
    fn parses_vk_music_link_variants_and_entities() {
        assert_eq!(
            parse_vk_target("https://vk.com/music/playlist/-147845620_5"),
            Some(VkTarget {
                owner_id: "-147845620".into(),
                playlist_id: "5".into(),
                access_hash: None,
                is_all_audios: false,
            })
        );
        assert_eq!(
            parse_vk_target("https://vk.ru/music/playlist/12345_67_abc123def"),
            Some(VkTarget {
                owner_id: "12345".into(),
                playlist_id: "67".into(),
                access_hash: Some("abc123def".into()),
                is_all_audios: false,
            })
        );
        assert_eq!(
            parse_vk_target("https://vk.com/music/album/-2000272335_30272335_f8c13b19a6a9be4eb5"),
            Some(VkTarget {
                owner_id: "-2000272335".into(),
                playlist_id: "30272335".into(),
                access_hash: Some("f8c13b19a6a9be4eb5".into()),
                is_all_audios: false,
            })
        );
        assert_eq!(
            parse_vk_target("https://vk.com/audios123456?z=audio_playlist999_12%2Fhash42"),
            Some(VkTarget {
                owner_id: "999".into(),
                playlist_id: "12".into(),
                access_hash: Some("hash42".into()),
                is_all_audios: false,
            })
        );
        assert_eq!(
            parse_vk_target("https://m.vk.com/audios-147845620"),
            Some(VkTarget {
                owner_id: "-147845620".into(),
                playlist_id: "-1".into(),
                access_hash: None,
                is_all_audios: true,
            })
        );
        assert_eq!(
            first_url("vk.com/music/playlist/-147845620_5").as_deref(),
            Some("https://vk.com/music/playlist/-147845620_5")
        );
        assert_eq!(decode_html_entities("ALK &amp; MUSIC &#39;26&quot;"), "ALK & MUSIC '26\"");
        // Windows-1251 "Привет, ёж!"
        let cp1251 = [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, b',', b' ', 0xB8, 0xE6, b'!'];
        assert_eq!(decode_cp1251(&cp1251), "Привет, ёж!");

        let list = parse_text_tracklist("1. Джизус — Моё одиночество\n2. Queen - Bohemian Rhapsody\n").unwrap();
        assert_eq!(list.service, "text");
        assert_eq!(list.items.len(), 2);
        assert_eq!(list.items[0].artist, "Джизус");
        assert_eq!(list.items[0].title, "Моё одиночество");
    }

    #[test]
    fn parses_apple_music_urls_and_double_paste() {
        assert_eq!(
            first_url("music.apple.com/us/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb").as_deref(),
            Some("https://music.apple.com/us/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb")
        );
        assert_eq!(
            first_url("https://music.apple.com/us/album/after-hours/1499378108https://music.apple.com/us/album/after-hours/1499378108").as_deref(),
            Some("https://music.apple.com/us/album/after-hours/1499378108")
        );

        let pl = parse_apple_target("https://music.apple.com/us/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb").unwrap();
        assert_eq!(pl.storefront, "us");
        assert_eq!(pl.kind, AppleKind::Playlist);
        assert_eq!(pl.id, "pl.f4d106fed2bd41149aaacabb233eb5eb");

        let alb = parse_apple_target("https://itunes.apple.com/ru/album/after-hours/id1499378108").unwrap();
        assert_eq!(alb.storefront, "ru");
        assert_eq!(alb.kind, AppleKind::Album);
        assert_eq!(alb.id, "1499378108");

        let alb_song = parse_apple_target("https://music.apple.com/us/album/after-hours/1499378108?i=1499378607").unwrap();
        assert_eq!(alb_song.kind, AppleKind::Song);
        assert_eq!(alb_song.id, "1499378108");
        assert_eq!(alb_song.song_id.as_deref(), Some("1499378607"));

        let song = parse_apple_target("https://music.apple.com/us/song/blinding-lights/1499378607").unwrap();
        assert_eq!(song.kind, AppleKind::Song);
        assert_eq!(song.id, "1499378607");
        assert_eq!(song.song_id.as_deref(), Some("1499378607"));
    }

    #[test]
    fn parses_apple_music_layers_and_collapses_duplicate_lines() {
        assert_eq!(parse_iso8601_duration("PT3M42S"), 222.0);
        assert_eq!(parse_iso8601_duration("PT1H2M3S"), 3723.0);
        assert_eq!(parse_iso8601_duration("PT45S"), 45.0);
        assert_eq!(parse_iso8601_duration("PT3M42.5S"), 222.5);
        assert_eq!(parse_iso8601_duration("bad"), 0.0);

        let html = r#"<html><head><script type="application/json" id="serialized-server-data">{"data":[{"data":{"sections":[{"id":"playlist-detail-header-section","itemKind":"containerDetailHeaderLockup","items":[{"title":"Night Drive","trackCount":140}]},{"id":"track-list","itemKind":"trackLockup","nextPage":"/v1/catalog/us/playlists/pl.abc/tracks?offset=100","items":[{"title":"Blinding Lights","artistName":"The Weeknd","duration":200040},{"title":"Starboy","artistName":"The Weeknd, Daft Punk","durationInMillis":230450}]},{"id":"related","itemKind":"verticalVideoLockup","items":[{"title":"Should Ignore","artistName":"Noise"}]}]}}]}</script></head></html>"#;
        let root = extract_apple_serialized_data_json(html).expect("serialized-server-data");
        let target = parse_apple_target("https://music.apple.com/us/playlist/night-drive/pl.abc").unwrap();
        let parsed = parse_apple_serialized_data(&root, &target);
        assert_eq!(parsed.name, "Night Drive");
        assert_eq!(parsed.expected_total, Some(140));
        assert_eq!(parsed.next_url.as_deref(), Some("/v1/catalog/us/playlists/pl.abc/tracks?offset=100"));
        assert_eq!(parsed.items.len(), 2);
        assert_eq!(parsed.items[0].title, "Blinding Lights");
        assert_eq!(parsed.items[0].artist, "The Weeknd");
        assert!((parsed.items[0].duration_sec - 200.04).abs() < 0.01);
        assert_eq!(parsed.items[1].title, "Starboy");
        assert!((parsed.items[1].duration_sec - 230.45).abs() < 0.01);

        let ld_html = r#"<html><script type="application/ld+json">{"@context":"http://schema.org","@type":"MusicPlaylist","name":"Road Trip &amp; Chill","track":[{"@type":"MusicRecording","name":"Midnight City","byArtist":{"@type":"MusicGroup","name":"M83"},"duration":"PT4M3S"},{"@type":"MusicRecording","name":"Resonance","byArtist":[{"name":"HOME"}],"duration":"PT3M32S"}]}</script></html>"#;
        let (ld_name, ld_items) = parse_apple_json_ld(ld_html).expect("json-ld");
        assert_eq!(ld_name, "Road Trip & Chill");
        assert_eq!(ld_items.len(), 2);
        assert_eq!(ld_items[0].artist, "M83");
        assert_eq!(ld_items[0].duration_sec, 243.0);
        assert_eq!(ld_items[1].artist, "HOME");
        assert_eq!(ld_items[1].duration_sec, 212.0);

        let og_html = r#"<html><head><meta name="apple:title" content="Blinding Lights"><meta property="og:title" content="Blinding Lights by The Weeknd on Apple&#160;Music"><meta property="og:description" content="Song · 2019 · Duration 3:20"></head></html>"#;
        let (og_name, og_item) = parse_apple_og_meta(og_html).expect("og meta");
        assert_eq!(og_name, "Blinding Lights");
        assert_eq!(og_item.artist, "The Weeknd");
        assert_eq!(og_item.duration_sec, 200.0);

        let dedup = parse_text_tracklist(
            "1. Queen — Bohemian Rhapsody\n2. Daft Punk - Get Lucky\n3. Queen - Bohemian Rhapsody\nDaft Punk — Get Lucky\n",
        )
        .unwrap();
        assert_eq!(dedup.items.len(), 2);
        assert_eq!(dedup.items[0].title, "Bohemian Rhapsody");
        assert_eq!(dedup.items[1].title, "Get Lucky");
    }

    #[test]
    fn preserves_yandex_version_vk_subtitles_and_variant_dedup_and_scoring() {
        let ya_pl = serde_json::json!({
            "result": {
                "title": "наши дыхания",
                "tracks": [
                    { "track": { "title": "наши дыхания", "artists": [{"name": "emosl4t696"}, {"name": "xvnki"}], "durationMs": 150000 } },
                    { "track": { "title": "наши дыхания", "version": "speed up", "artists": [{"name": "emosl4t696"}, {"name": "xvnki"}], "durationMs": 122000 } },
                    { "track": { "title": "130бпм (speed up)", "version": "speed up", "artists": [{"name": "emosl4t696"}], "durationMs": 115000 } }
                ]
            }
        });
        let list = parse_yandex_json(&ya_pl).expect("yandex");
        assert_eq!(list.items[0].title, "наши дыхания");
        assert_eq!(list.items[1].title, "наши дыхания (speed up)");
        assert_eq!(list.items[2].title, "130бпм (speed up)");

        assert!(vk_subtitle_is_version("ускоренная версия"));
        assert!(vk_subtitle_is_version("спидап"));
        assert!(vk_subtitle_is_version("spedup"));
        assert!(vk_subtitle_is_version("замедленная + реверб"));
        assert!(!vk_subtitle_is_version("explicit"));
        assert!(!vk_subtitle_is_version("clean"));

        let k_orig = track_dedup_key("emosl4t696, xvnki", "наши дыхания");
        let k_speed = track_dedup_key("emosl4t696, xvnki", "наши дыхания (speed up)");
        let k_sped = track_dedup_key("emosl4t696, xvnki", "наши дыхания (sped up)");
        let k_slow = track_dedup_key("emosl4t696, xvnki", "наши дыхания (slowed)");
        assert_eq!(k_orig, "emosl4t696 xvnki::наши дыхания::");
        assert_eq!(k_speed, "emosl4t696 xvnki::наши дыхания::sped_up");
        assert_eq!(k_speed, k_sped);
        assert_ne!(k_orig, k_speed);
        assert_ne!(k_speed, k_slow);

        let txt = parse_text_tracklist(
            "emosl4t696, xvnki — наши дыхания\n\
             emosl4t696, xvnki — наши дыхания (speed up)\n\
             emosl4t696, xvnki — наши дыхания (sped up)\n",
        )
        .unwrap();
        assert_eq!(txt.items.len(), 2);

        let mk = |title: &str, artist: &str, dur: f64| Track {
            source: "soundcloud".into(),
            id: title.into(),
            title: title.into(),
            artist: artist.into(),
            artwork: None,
            duration_sec: dur,
            url: String::new(),
        };
        let orig = mk("наши дыхания", "emosl4t696, xvnki", 150.0);
        let sped = mk("emosl4t696 - наши дыхания (sped up)", "fan", 122.0);
        let night = mk("наши дыхания (Nightcore)", "emosl4t696", 120.0);
        let slowed = mk("наши дыхания (slowed)", "emosl4t696", 180.0);

        let s_sped = score(&sped, "наши дыхания (speed up)", "emosl4t696, xvnki", 122.0).expect("accepts sped up");
        assert!(s_sped >= 48);
        assert!(score(&night, "наши дыхания (speed up)", "emosl4t696, xvnki", 122.0).is_some());
        assert!(score(&orig, "наши дыхания (speed up)", "emosl4t696, xvnki", 122.0).is_none());
        assert!(score(&slowed, "наши дыхания (speed up)", "emosl4t696, xvnki", 122.0).is_none());
        assert!(score(&orig, "наши дыхания", "emosl4t696, xvnki", 150.0).is_some());
        assert!(score(&sped, "наши дыхания", "emosl4t696, xvnki", 150.0).is_none());

        let qs = build_search_queries("наши дыхания (speed up)", "emosl4t696, xvnki");
        assert!(qs.contains(&"emosl4t696 xvnki наши дыхания speed up".to_string()));
        assert!(qs.contains(&"emosl4t696 xvnki наши дыхания sped up".to_string()));
        assert!(qs.contains(&"emosl4t696 наши дыхания speed up".to_string()));
    }

    #[test]
    fn score_upgraded_phonetic_normalization_duration_and_pacing() {
        let mk = |source: &str, title: &str, artist: &str, dur: f64| Track {
            source: source.into(),
            id: format!("id_{title}"),
            title: title.into(),
            artist: artist.into(),
            artwork: None,
            duration_sec: dur,
            url: String::new(),
        };

        // Phonetic / stylized artists (both directions)
        let skrip_lat = mk("youtube", "Космос", "Skryptonite", 210.0);
        assert!(score(&skrip_lat, "Космос", "Скриптонит", 210.0).is_some());
        let skrip_ru = mk("soundcloud", "Космос", "Скриптонит", 210.0);
        assert!(score(&skrip_ru, "Космос", "Skryptonite", 210.0).is_some());

        let sb_plain = mk("youtube", "Kill Yourself", "Suicideboys", 155.0);
        assert!(score(&sb_plain, "Kill Yourself", "$uicideboy$", 155.0).is_some());
        let sb_style = mk("soundcloud", "Kill Yourself", "$uicideboy$", 155.0);
        assert!(score(&sb_style, "Kill Yourself", "Suicideboys", 155.0).is_some());

        let morg_ru = mk("soundcloud", "Cadillac", "Моргенштерн", 177.0);
        assert!(score(&morg_ru, "Cadillac", "MORGENSHTERN", 177.0).is_some());
        let morg_lat = mk("youtube", "Cadillac", "MORGENSHTERN", 177.0);
        assert!(score(&morg_lat, "Cadillac", "Моргенштерн", 177.0).is_some());

        // Channel suffixes & spacing/case
        let topic = mk("youtube", "The Less I Know The Better", "Tame Impala - Topic", 216.0);
        assert!(score(&topic, "The Less I Know The Better", "Tame Impala", 216.0).is_some());
        let vevo = mk("youtube", "Bad Guy", "BillieEilishVEVO", 194.0);
        assert!(score(&vevo, "Bad Guy", "Billie Eilish", 194.0).is_some());
        let og = mk("soundcloud", "Бандит", "OGBuda", 160.0);
        assert!(score(&og, "Бандит", "OG Buda", 160.0).is_some());
        let top = mk("youtube", "Stressed Out", "twenty one pilots", 202.0);
        assert!(score(&top, "Stressed Out", "Twenty One Pilots", 202.0).is_some());

        // Title normalization: Pt. 2 <-> Part 2, & <-> and, apostrophes, Vol. <-> Volume
        let pt2 = mk("youtube", "Kill Yourself Part 2", "Suicideboys", 155.0);
        assert!(score(&pt2, "Kill Yourself Pt. 2", "$uicideboy$", 155.0).is_some());
        let amp = mk("youtube", "Rock and Roll", "Led Zeppelin", 220.0);
        assert!(score(&amp, "Rock & Roll", "Led Zeppelin", 220.0).is_some());
        let apos = mk("soundcloud", "Dont Stop Me Now", "Queen", 210.0);
        assert!(score(&apos, "Don't Stop Me Now", "Queen", 210.0).is_some());
        let vol = mk("youtube", "Chronicles Volume 2", "Artist X", 200.0);
        assert!(score(&vol, "Chronicles Vol. 2", "Artist X", 200.0).is_some());

        // Token overlap >= 75% (word order / minor extra words) while exact still outranks overlap
        let exact_mv = mk("youtube", "Midnight City Lights", "M83", 240.0);
        let reordered = mk("soundcloud", "Lights Midnight City Deluxe", "M83", 240.0);
        let s_exact = score(&exact_mv, "Midnight City Lights", "M83", 240.0).expect("exact");
        let s_ov = score(&reordered, "Midnight City Lights", "M83", 240.0).expect("overlap");
        assert!(s_exact > s_ov, "exact ({s_exact}) must beat token overlap ({s_ov})");
        // Wrong artist still strictly rejected
        let wrong_art = mk("youtube", "Midnight City Lights", "Another Band", 240.0);
        assert!(score(&wrong_art, "Midnight City Lights", "M83", 240.0).is_none());

        // Relaxed duration tolerance (+75s official MV accepted, >120s rejected, Go+ 30s rejected)
        let mv_75 = mk("youtube", "Blinding Lights", "The Weeknd", 275.0);
        let audio_0 = mk("youtube", "Blinding Lights", "The Weeknd", 200.0);
        let s_75 = score(&mv_75, "Blinding Lights", "The Weeknd", 200.0).expect("+75s MV accepted");
        let s_0 = score(&audio_0, "Blinding Lights", "The Weeknd", 200.0).expect("exact dur");
        assert!(s_0 > s_75);
        let too_long = mk("youtube", "Blinding Lights", "The Weeknd", 350.0);
        assert!(score(&too_long, "Blinding Lights", "The Weeknd", 200.0).is_none());
        let go_plus = mk("soundcloud", "Blinding Lights", "The Weeknd", 30.0);
        assert!(score(&go_plus, "Blinding Lights", "The Weeknd", 200.0).is_none());

        // Round-robin provider alternation & source-priority ordering
        assert_eq!(next_provider_order(0), ["youtube", "soundcloud"]);
        assert_eq!(next_provider_order(1), ["soundcloud", "youtube"]);
        assert_eq!(next_provider_order(2), ["youtube", "soundcloud"]);
        assert_eq!(provider_order_for(Some("youtube"), 1), ["youtube", "soundcloud"]);
        assert_eq!(provider_order_for(Some("soundcloud"), 0), ["soundcloud", "youtube"]);
        assert_eq!(provider_order_for(Some("spotify"), 0), ["youtube", "soundcloud"]);
        assert_eq!(provider_order_for(Some("spotify"), 1), ["soundcloud", "youtube"]);
        assert_eq!(provider_order_for(None, 0), ["youtube", "soundcloud"]);
        assert_eq!(provider_order_for(None, 1), ["soundcloud", "youtube"]);
    }

    #[test]
    fn parses_spotify_entity_identities_nbsp_artwork_and_exportify_csv() {
        // Playlist entity: extracts 22-char Spotify track IDs, normalizes NBSP,
        // and MUST NOT stamp the playlist cover onto individual playlist tracks.
        let pl_ent = serde_json::json!({
            "type": "playlist",
            "name": "Chill\u{00a0}Mix",
            "coverArt": {
                "sources": [
                    { "url": "https://i.scdn.co/image/playlist_cover_should_not_stamp", "width": 640 }
                ]
            },
            "trackList": [
                {
                    "uri": "spotify:track:4cOdK2wGLETKBW3PvgPWqT",
                    "title": "Never\u{00a0}Gonna   Give You Up",
                    "subtitle": "Rick\u{00a0}Astley",
                    "duration": 213573
                },
                {
                    "id": "11dFghVXANMlKmJXsNCbNl",
                    "title": "Cut To The Feeling",
                    "artists": [{ "name": "Carly\u{00a0}Rae Jepsen" }],
                    "duration_ms": 207959
                }
            ]
        });
        let pl = parse_spotify_entity(&pl_ent).expect("playlist parsed");
        assert_eq!(pl.service, "spotify");
        assert_eq!(pl.name, "Chill Mix");
        assert_eq!(pl.items.len(), 2);
        assert_eq!(pl.items[0].title, "Never Gonna Give You Up");
        assert_eq!(pl.items[0].artist, "Rick Astley");
        let t0 = pl.items[0].track.as_ref().expect("spotify track 0");
        assert_eq!(t0.source, "spotify");
        assert_eq!(t0.id, "4cOdK2wGLETKBW3PvgPWqT");
        assert!(t0.artwork.is_none(), "playlist cover must NOT stamp onto playlist tracks");
        assert!((t0.duration_sec - 213.573).abs() < 0.01);
        let t1 = pl.items[1].track.as_ref().expect("spotify track 1");
        assert_eq!(t1.source, "spotify");
        assert_eq!(t1.id, "11dFghVXANMlKmJXsNCbNl");
        assert_eq!(t1.artist, "Carly Rae Jepsen");
        assert!(t1.artwork.is_none());

        // Album entity: album cover IS propagated to tracks and rewritten to Akamai CDN.
        let alb_ent = serde_json::json!({
            "type": "album",
            "name": "Currents",
            "visualIdentity": {
                "image": [
                    { "url": "https://i.scdn.co/image/small_300", "maxWidth": 300 },
                    { "url": "https://i.scdn.co/image/album_640", "maxWidth": 640 }
                ]
            },
            "trackList": [
                {
                    "uri": "spotify:track:6K4t31amVTZDgR3sKmwUJJ",
                    "title": "The Less I Know The Better",
                    "subtitle": "Tame Impala",
                    "duration": 216320
                }
            ]
        });
        let alb = parse_spotify_entity(&alb_ent).expect("album parsed");
        let at0 = alb.items[0].track.as_ref().expect("album track");
        assert_eq!(at0.source, "spotify");
        assert_eq!(at0.id, "6K4t31amVTZDgR3sKmwUJJ");
        assert_eq!(
            at0.artwork.as_deref(),
            Some("https://image-cdn-ak.spotifycdn.com/image/album_640")
        );

        // Single track entity: uses entity uri + entity cover.
        let single_ent = serde_json::json!({
            "type": "track",
            "uri": "spotify:track:0VjIjW4GlUZAMYd2vXMi3b",
            "name": "Blinding\u{00a0}Lights",
            "artists": [{ "name": "The Weeknd" }],
            "duration": 200040,
            "coverArt": {
                "sources": [{ "url": "https://i.scdn.co/image/single_cover_640", "width": 640 }]
            }
        });
        let single = parse_spotify_entity(&single_ent).expect("single parsed");
        assert_eq!(single.items.len(), 1);
        let st = single.items[0].track.as_ref().expect("single track");
        assert_eq!(st.source, "spotify");
        assert_eq!(st.id, "0VjIjW4GlUZAMYd2vXMi3b");
        assert_eq!(st.title, "Blinding Lights");
        assert_eq!(
            st.artwork.as_deref(),
            Some("https://image-cdn-ak.spotifycdn.com/image/single_cover_640")
        );

        // Exportify CSV with RFC-4180 quotes, commas inside quotes, semicolons in artists, Duration (ms).
        let csv = "\u{feff}Track URI,Track Name,Album Name,Artist Name(s),Duration (ms)\r\n\
spotify:track:7qiZfU4dY1lWllzX7mPBI3,\"Shape of You, \"\"Live\"\"\",Divide,\"Ed Sheeran;Stormzy\",233713\r\n\
spotify:track:3n3Ppam7vgaVa1iaRUc9Lp,Mr. Brightside,Hot Fuss,The Killers,222973\r\n";
        let csv_list = parse_text_tracklist(csv).expect("exportify csv parsed");
        assert_eq!(csv_list.service, "spotify");
        assert_eq!(csv_list.items.len(), 2);
        assert_eq!(csv_list.items[0].title, "Shape of You, \"Live\"");
        assert_eq!(csv_list.items[0].artist, "Ed Sheeran, Stormzy");
        assert!((csv_list.items[0].duration_sec - 233.713).abs() < 0.01);
        let ct0 = csv_list.items[0].track.as_ref().expect("csv track 0");
        assert_eq!(ct0.source, "spotify");
        assert_eq!(ct0.id, "7qiZfU4dY1lWllzX7mPBI3");
        let ct1 = csv_list.items[1].track.as_ref().expect("csv track 1");
        assert_eq!(ct1.source, "spotify");
        assert_eq!(ct1.id, "3n3Ppam7vgaVa1iaRUc9Lp");

        // merge_spotify_with_playable keeps Spotify identity, inherits artwork/duration, warms SUBST.
        let playable = Track {
            source: "youtube".into(),
            id: "dQw4w9WgXcQ".into(),
            title: "Never Gonna Give You Up (Official Video)".into(),
            artist: "Rick Astley".into(),
            artwork: Some("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg".into()),
            duration_sec: 213.0,
            url: String::new(),
        };
        let merged = merge_spotify_with_playable(t0, &playable);
        assert_eq!(merged.source, "spotify");
        assert_eq!(merged.id, "4cOdK2wGLETKBW3PvgPWqT");
        assert_eq!(merged.title, "Never Gonna Give You Up");
        assert_eq!(merged.artist, "Rick Astley");
        assert_eq!(
            merged.artwork.as_deref(),
            Some("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
        );
        assert!((merged.duration_sec - 213.573).abs() < 0.01);
        // When Spotify already has album artwork, merge preserves Spotify artwork over YT artwork.
        let merged_alb = merge_spotify_with_playable(at0, &playable);
        assert_eq!(
            merged_alb.artwork.as_deref(),
            Some("https://image-cdn-ak.spotifycdn.com/image/album_640")
        );
    }

    #[test]
    fn provider_pacer_spacing_and_backoff_work() {
        // Pacer spacing & backoff logic
        let mut p = ProviderPacer::new();
        let t0 = Instant::now();
        assert_eq!(p.reserve_wait(t0), Duration::ZERO);
        assert_eq!(p.reserve_wait(t0), Duration::from_millis(PACE_BASE_MS));
        p.note_err(t0);
        assert_eq!(p.interval, Duration::from_millis(PACE_BACKOFF_MS));
        assert!(p.reserve_wait(t0) >= Duration::from_millis(PACE_BACKOFF_MS));
        p.note_ok();
        assert_eq!(p.interval, Duration::from_millis(PACE_BASE_MS));
    }

    #[test]
    fn mass_1000_tracks_and_artists_benchmark() {
        struct Case {
            cat: &'static str,
            want_title: String,
            want_artist: String,
            want_dur: f64,
            cand_src: &'static str,
            cand_title: String,
            cand_artist: String,
            cand_dur: f64,
        }

        let mut positives: Vec<Case> = Vec::with_capacity(1000);
        let mut push_pos = |cat: &'static str,
                            wt: &str,
                            wa: &str,
                            wd: f64,
                            src: &'static str,
                            ct: &str,
                            ca: &str,
                            cd: f64| {
            positives.push(Case {
                cat,
                want_title: wt.to_string(),
                want_artist: wa.to_string(),
                want_dur: wd,
                cand_src: src,
                cand_title: ct.to_string(),
                cand_artist: ca.to_string(),
                cand_dur: cd,
            });
        };

        // ── 1. Standard RU & EN originals (160 distinct songs) ──
        let standard_songs: &[(&str, &str, f64)] = &[
            // Western pop / indie / alt / electronic / rock / metal / hip-hop (80)
            ("Tame Impala", "Loser", 215.0),
            ("Tame Impala", "The Less I Know The Better", 216.0),
            ("Tame Impala", "Borderline", 237.0),
            ("Tame Impala", "Let It Happen", 467.0),
            ("Radiohead", "Creep", 238.0),
            ("Radiohead", "No Surprises", 229.0),
            ("Radiohead", "Karma Police", 264.0),
            ("Radiohead", "Paranoid Android", 387.0),
            ("Linkin Park", "Numb", 187.0),
            ("Linkin Park", "In The End", 216.0),
            ("Linkin Park", "Faint", 162.0),
            ("Linkin Park", "Crawling", 209.0),
            ("Arctic Monkeys", "505", 253.0),
            ("Arctic Monkeys", "Do I Wanna Know?", 272.0),
            ("Arctic Monkeys", "R U Mine?", 201.0),
            ("Arctic Monkeys", "Fluorescent Adolescent", 177.0),
            ("The Weeknd", "Blinding Lights", 200.0),
            ("The Weeknd", "Starboy", 230.0),
            ("The Weeknd", "After Hours", 361.0),
            ("The Weeknd", "Save Your Tears", 215.0),
            ("Daft Punk", "Instant Crush", 337.0),
            ("Daft Punk", "Get Lucky", 248.0),
            ("Daft Punk", "Around the World", 429.0),
            ("Daft Punk", "Veridis Quo", 345.0),
            ("Nirvana", "Smells Like Teen Spirit", 301.0),
            ("Nirvana", "Lithium", 257.0),
            ("Nirvana", "Come As You Are", 219.0),
            ("Nirvana", "Heart-Shaped Box", 281.0),
            ("Juice WRLD", "Lucid Dreams", 239.0),
            ("Juice WRLD", "Robbery", 240.0),
            ("Juice WRLD", "All Girls Are The Same", 165.0),
            ("Juice WRLD", "Hurt Me", 122.0),
            ("Travis Scott", "90210", 339.0),
            ("Travis Scott", "goosebumps", 243.0),
            ("Travis Scott", "SICKO MODE", 312.0),
            ("Travis Scott", "HIGHEST IN THE ROOM", 175.0),
            ("Playboi Carti", "Sky", 193.0),
            ("Playboi Carti", "Magnolia", 181.0),
            ("Playboi Carti", "Shoota", 153.0),
            ("Kendrick Lamar", "HUMBLE.", 177.0),
            ("Kendrick Lamar", "Money Trees", 386.0),
            ("Kendrick Lamar", "DNA.", 185.0),
            ("Billie Eilish", "bad guy", 194.0),
            ("Billie Eilish", "lovely", 200.0),
            ("Billie Eilish", "Happier Than Ever", 298.0),
            ("Eminem", "Lose Yourself", 326.0),
            ("Eminem", "Without Me", 290.0),
            ("Eminem", "Stan", 404.0),
            ("Kanye West", "Flashing Lights", 237.0),
            ("Kanye West", "Runaway", 547.0),
            ("Kanye West", "Stronger", 311.0),
            ("Twenty One Pilots", "Stressed Out", 202.0),
            ("Twenty One Pilots", "Ride", 214.0),
            ("Twenty One Pilots", "Heathens", 195.0),
            ("Lil Peep", "Star Shopping", 142.0),
            ("Lil Peep", "Save That Shit", 231.0),
            ("Lil Peep", "Beamer Boy", 203.0),
            ("Metallica", "Enter Sandman", 331.0),
            ("Metallica", "Master of Puppets", 515.0),
            ("Metallica", "Nothing Else Matters", 388.0),
            ("System Of A Down", "Chop Suey!", 210.0),
            ("System Of A Down", "Toxicity", 218.0),
            ("Slipknot", "Duality", 252.0),
            ("Slipknot", "Psychosocial", 284.0),
            ("Rammstein", "Sonne", 272.0),
            ("Rammstein", "Du Hast", 234.0),
            ("Deftones", "Change (In the House of Flies)", 299.0),
            ("Deftones", "Be Quiet and Drive", 308.0),
            ("M83", "Midnight City", 243.0),
            ("Crystal Castles", "Crimewave", 258.0),
            ("Kavinsky", "Nightcall", 258.0),
            ("Justice", "D.A.N.C.E.", 242.0),
            ("Aphex Twin", "Windowlicker", 367.0),
            ("Lana Del Rey", "Summertime Sadness", 265.0),
            ("The Neighbourhood", "Sweater Weather", 240.0),
            ("Cigarettes After Sex", "Apocalypse", 290.0),
            ("Gorillaz", "Feel Good Inc.", 222.0),
            ("Queen", "Bohemian Rhapsody", 355.0),
            ("Pink Floyd", "Comfortably Numb", 382.0),
            ("Led Zeppelin", "Stairway to Heaven", 482.0),
            // Russian rock / rap / indie / pop / post-punk (80)
            ("Кино", "Группа крови", 286.0),
            ("Кино", "Звезда по имени Солнце", 225.0),
            ("Кино", "Кукушка", 400.0),
            ("Кино", "Пачка сигарет", 268.0),
            ("Король и Шут", "Лесник", 191.0),
            ("Король и Шут", "Кукла колдуна", 203.0),
            ("Король и Шут", "Прыгну со скалы", 192.0),
            ("Король и Шут", "Проклятый старый дом", 257.0),
            ("Нервы", "Батареи", 205.0),
            ("Нервы", "Кофе мой друг", 201.0),
            ("Нервы", "Слишком влюблён", 213.0),
            ("Три дня дождя", "Отпускай", 196.0),
            ("Три дня дождя", "Демоны", 174.0),
            ("Три дня дождя", "Перезаряжай", 185.0),
            ("Скриптонит", "Цепи", 209.0),
            ("Скриптонит", "Положение", 278.0),
            ("Скриптонит", "Это любовь", 295.0),
            ("Скриптонит", "Космос", 210.0),
            ("OG Buda", "Пассивка", 148.0),
            ("OG Buda", "Бандит", 160.0),
            ("OG Buda", "Групи", 171.0),
            ("MORGENSHTERN", "Cadillac", 177.0),
            ("MORGENSHTERN", "Новый Мерин", 189.0),
            ("ЛСП", "Монетка", 212.0),
            ("ЛСП", "Тело", 234.0),
            ("ЛСП", "Номера", 252.0),
            ("Оксимирон", "Город под подошвой", 246.0),
            ("Оксимирон", "Где нас нет", 265.0),
            ("Элджей", "Розовое вино", 246.0),
            ("Элджей", "Минимал", 217.0),
            ("Макс Корж", "Малиновый закат", 232.0),
            ("Макс Корж", "Жить в кайф", 255.0),
            ("Макс Корж", "Малый повзрослел", 214.0),
            ("Баста", "Сансара", 322.0),
            ("Баста", "Моя игра", 342.0),
            ("Баста", "Выпускной", 328.0),
            ("Каспийский Груз", "Табор уходит в небо", 248.0),
            ("Каспийский Груз", "Доедешь пиши", 235.0),
            ("Хаски", "Панелька", 221.0),
            ("Хаски", "Пуля дура", 204.0),
            ("Монеточка", "Каждый раз", 208.0),
            ("Монеточка", "Нимфоманка", 194.0),
            ("Земфира", "Искала", 214.0),
            ("Земфира", "Хочешь?", 197.0),
            ("Земфира", "Ариведерчи", 167.0),
            ("Пошлая Молли", "Нон стоп", 164.0),
            ("Пошлая Молли", "Любимая песня твоей сестры", 175.0),
            ("PHARAOH", "Black Siemens", 161.0),
            ("PHARAOH", "Дико, например", 165.0),
            ("PHARAOH", "5 минут назад", 188.0),
            ("Платина", "Санта Клаус", 144.0),
            ("Платина", "Ламбо", 159.0),
            ("Кишлак", "Я уёбываю в джаз", 198.0),
            ("Кишлак", "Музыка", 176.0),
            ("Полматери", "Ярче звёзд", 155.0),
            ("Полматери", "Псы", 142.0),
            ("Щенки", "Белое платье", 184.0),
            ("Щенки", "Мертвые сердца", 192.0),
            ("DEAD BLONDE", "Мальчик на девятке", 193.0),
            ("DEAD BLONDE", "Бесприданница", 188.0),
            ("MACAN", "ASPHALT 8", 136.0),
            ("MACAN", "Кино", 168.0),
            ("zhanulka", "кис-кис", 132.0),
            ("zhanulka", "не я", 145.0),
            ("Молчат Дома", "Судно", 141.0),
            ("Молчат Дома", "Клетка", 283.0),
            ("Сплин", "Выхода нет", 225.0),
            ("Сплин", "Моё сердце", 248.0),
            ("Би-2", "Полковнику никто не пишет", 294.0),
            ("Би-2", "Серебро", 285.0),
            ("Мумий Тролль", "Владивосток 2000", 160.0),
            ("Агата Кристи", "Как на войне", 247.0),
            ("Звери", "Районы-кварталы", 204.0),
            ("Джизус", "Девочка в классе", 185.0),
            ("GONE.Fludd", "МАМБЛ", 169.0),
            ("Big Baby Tape", "Gimme The Loot", 140.0),
            ("kizaru", "Дежавю", 173.0),
            ("OBLADAET", "PLAYERS CLUB", 158.0),
            ("Markul", "Скалы", 190.0),
            ("Гражданская Оборона", "Всё идёт по плану", 298.0),
        ];
        assert_eq!(standard_songs.len(), 160);
        for (idx, &(art, tit, dur)) in standard_songs.iter().enumerate() {
            let src = if idx % 3 == 0 {
                "youtube"
            } else if idx % 3 == 1 {
                "soundcloud"
            } else {
                "bandcamp"
            };
            let cd = dur + ((idx % 5) as f64 - 2.0);
            push_pos("1_standard", tit, art, dur, src, tit, art, cd);
        }

        // ── 2. Stylized / Unicode / Symbol / Diacritic / Cyrillic<->Latin artists (160 pairs) ──
        let stylized_pairs: &[(&str, &str, &str, &str, f64)] = &[
            // Symbol & leet artists (both directions)
            ("$uicideboy$", "Antarctica", "Suicideboys", "Antarctica", 112.0),
            ("Suicideboys", "Paris", "$uicideboy$", "Paris", 107.0),
            ("$uicideboy$", "And To Those I Love", "SUICIDEBOYS", "And To Those I Love", 168.0),
            ("A$AP Rocky", "Praise The Lord", "ASAP Rocky", "Praise The Lord", 205.0),
            ("ASAP Rocky", "Everyday", "A$AP Rocky", "Everyday", 260.0),
            ("A$AP Rocky", "L$D", "ASAP Rocky", "LSD", 238.0),
            ("P!nk", "Try", "Pink", "Try", 247.0),
            ("Pink", "Just Give Me a Reason", "P!nk", "Just Give Me a Reason", 242.0),
            ("P!nk", "So What", "PINK", "So What", 215.0),
            ("MØ", "Final Song", "MO", "Final Song", 235.0),
            ("MO", "Kamikaze", "MØ", "Kamikaze", 210.0),
            ("MØ", "Lean On", "MO - Topic", "Lean On", 176.0),
            ("MØ", "Drum", "cloud_dropper", "MO - Drum", 183.0),
            ("t.A.T.u.", "All The Things She Said", "tatu", "All The Things She Said", 214.0),
            ("tatu", "Not Gonna Get Us", "t.A.T.u.", "Not Gonna Get Us", 262.0),
            ("t.A.T.u.", "Нас не догонят", "Тату", "Нас не догонят", 278.0),
            ("Тату", "Я сошла с ума", "t.A.T.u.", "Я сошла с ума", 210.0),
            ("DEAD BLONDE", "Мальчик на девятке", "Dead Blonde", "Мальчик на девятке", 193.0),
            ("DEAD BLONDE", "Снег растаял на плечах", "Дед Блонд", "Снег растаял на плечах", 190.0),
            ("Дед Блонд", "Банкомат", "DEAD BLONDE", "Банкомат", 178.0),
            ("50 Cent", "In Da Club", "Fifty Cent", "In Da Club", 193.0),
            ("Fifty Cent", "Candy Shop", "50 Cent", "Candy Shop", 209.0),
            ("50 Cent", "P.I.M.P.", "50 Cent", "PIMP", 249.0),
            ("21 Savage", "Bank Account", "Twenty One Savage", "Bank Account", 220.0),
            ("Twenty One Savage", "a lot", "21 Savage", "a lot", 288.0),
            ("21 Savage", "Redrum", "21 Savage - Topic", "Redrum", 270.0),
            ("30 Seconds to Mars", "The Kill", "Thirty Seconds to Mars", "The Kill", 231.0),
            ("Thirty Seconds to Mars", "Kings and Queens", "30 Seconds to Mars", "Kings and Queens", 347.0),
            ("30 Seconds to Mars", "Closer to the Edge", "Thirty Seconds To Mars", "Closer to the Edge", 274.0),
            ("Twenty One Pilots", "Chlorine", "21 Pilots", "Chlorine", 324.0),
            ("21 Pilots", "Jumpsuit", "Twenty One Pilots", "Jumpsuit", 238.0),
            ("Ke$ha", "TiK ToK", "Kesha", "Tik Tok", 200.0),
            ("Kesha", "Die Young", "Ke$ha", "Die Young", 212.0),
            ("Joey Bada$$", "Devastated", "Joey Badass", "Devastated", 207.0),
            ("Ty Dolla $ign", "Paranoid", "Ty Dolla Sign", "Paranoid", 214.0),
            ("Panic! At The Disco", "High Hopes", "Panic At The Disco", "High Hopes", 190.0),
            ("Panic At The Disco", "Emperor's New Clothes", "Panic! At The Disco", "Emperors New Clothes", 158.0),
            ("AC/DC", "Back In Black", "ACDC", "Back In Black", 255.0),
            ("ACDC", "Highway to Hell", "AC/DC", "Highway to Hell", 208.0),
            ("Дайте танк (!)", "Утро", "Дайте танк", "Утро", 196.0),
            // Unicode / Nordic / Latin diacritics + NFD (both directions)
            ("Beyoncé", "Halo", "Beyonce", "Halo", 261.0),
            ("Beyonce", "Crazy In Love", "Beyoncé", "Crazy In Love", 236.0),
            ("Beyonce\u{0301}", "Single Ladies", "Beyonce", "Single Ladies", 193.0),
            ("Beyoncé", "Formation", "Beyonce\u{0301}", "Formation", 206.0),
            ("Måneskin", "Beggin'", "Maneskin", "Beggin", 211.0),
            ("Maneskin", "I WANNA BE YOUR SLAVE", "Måneskin", "I Wanna Be Your Slave", 173.0),
            ("Måneskin", "ZITTI E BUONI", "MANESKIN", "Zitti e Buoni", 194.0),
            ("Sigur Rós", "Hoppípolla", "Sigur Ros", "Hoppipolla", 268.0),
            ("Sigur Ros", "Svefn-g-englar", "Sigur Rós", "Svefn-g-englar", 604.0),
            ("Sigur Rós", "Starálfur", "Sigur Ros", "Staralfur", 407.0),
            ("Motörhead", "Ace of Spades", "Motorhead", "Ace of Spades", 169.0),
            ("Motorhead", "Overkill", "Motörhead", "Overkill", 314.0),
            ("Röyksopp", "What Else Is There?", "Royksopp", "What Else Is There", 317.0),
            ("Royksopp", "Eple", "Röyksopp", "Eple", 216.0),
            ("Röyksopp", "Remind Me", "Royksopp", "Remind Me", 219.0),
            ("Björk", "Army of Me", "Bjork", "Army of Me", 234.0),
            ("Bjork", "Hyperballad", "Björk", "Hyperballad", 321.0),
            ("Tiësto", "Red Lights", "Tiesto", "Red Lights", 262.0),
            ("Tiesto", "The Business", "Tiësto", "The Business", 164.0),
            ("Rosalía", "MALAMENTE", "Rosalia", "Malamente", 149.0),
            ("Rosalia", "DESPECHÁ", "Rosalía", "Despecha", 157.0),
            ("BØRNS", "Electric Love", "BORNS", "Electric Love", 218.0),
            ("Mötley Crüe", "Kickstart My Heart", "Motley Crue", "Kickstart My Heart", 282.0),
            ("Blue Öyster Cult", "Don't Fear The Reaper", "Blue Oyster Cult", "Dont Fear The Reaper", 308.0),
            ("Céline Dion", "My Heart Will Go On", "Celine Dion", "My Heart Will Go On", 280.0),
            ("Sébastien Tellier", "La Ritournelle", "Sebastien Tellier", "La Ritournelle", 451.0),
            ("Café Tacvba", "Eres", "Cafe Tacvba", "Eres", 267.0),
            ("Ñengo Flow", "Cuando Me Dirá", "Nengo Flow", "Cuando Me Dira", 222.0),
            ("Álvaro Soler", "Sofía", "Alvaro Soler", "Sofia", 210.0),
            ("Françoise Hardy", "Tous les garçons et les filles", "Francoise Hardy", "Tous les garcons et les filles", 187.0),
            ("Łona", "Rozmowa", "Lona", "Rozmowa", 204.0),
            ("Željko Joksimović", "Lane Moje", "Zeljko Joksimovic", "Lane Moje", 183.0),
            ("Hüsker Dü", "Diane", "Husker Du", "Diane", 281.0),
            ("Queensrÿche", "Silent Lucidity", "Queensryche", "Silent Lucidity", 345.0),
            ("Die Ärzte", "Schrei nach Liebe", "Die Arzte", "Schrei nach Liebe", 252.0),
            ("Rammstein", "Weißes Fleisch", "Rammstein", "Weisses Fleisch", 216.0),
            ("Cœur de Pirate", "Comme des enfants", "Coeur de Pirate", "Comme des enfants", 170.0),
            ("Æther Realm", "The Sun, The Moon, The Star", "Aether Realm", "The Sun The Moon The Star", 420.0),
            ("Zoé", "Labios Rotos", "Zoe", "Labios Rotos", 242.0),
            ("Chlöe", "Have Mercy", "Chloe", "Have Mercy", 148.0),
            // Russian <-> Latin transliteration & aliases (BOTH directions = 80 pairs!)
            ("Скриптонит", "Цепи", "Skryptonite", "Tsepi", 209.0),
            ("Skryptonite", "Положение", "Скриптонит", "Положение", 278.0),
            ("Скриптонит", "Космос", "Scriptonite", "Kosmos", 210.0),
            ("Scriptonite", "Вечеринка", "Скриптонит", "Вечеринка", 260.0),
            ("MORGENSHTERN", "Cadillac", "Моргенштерн", "Cadillac", 177.0),
            ("Моргенштерн", "Пососи", "MORGENSHTERN", "Pososi", 144.0),
            ("Моргенштерн", "Аристократ", "Morgenstern", "Aristokrat", 156.0),
            ("ЛСП", "Монетка", "LSP", "Монетка", 212.0),
            ("LSP", "Тело", "ЛСП", "Тело", 234.0),
            ("ЛСП", "Канкан", "LSP", "Kankan", 219.0),
            ("Оксимирон", "Город под подошвой", "Oxxxymiron", "Город под подошвой", 246.0),
            ("Oxxxymiron", "Где нас нет", "Оксимирон", "Где нас нет", 265.0),
            ("Оксимирон", "Переплетено", "Oxxxymiron", "Perepleteno", 290.0),
            ("Элджей", "Розовое вино", "Allj", "Розовое вино", 246.0),
            ("Allj", "Минимал", "Элджей", "Минимал", 217.0),
            ("Элджей", "Рваные джинсы", "Eldzhey", "Рваные джинсы", 203.0),
            ("Eldzhey", "360", "Элджей", "360", 170.0),
            ("Макс Корж", "Малиновый закат", "Max Korzh", "Малиновый закат", 232.0),
            ("Max Korzh", "Жить в кайф", "Макс Корж", "Жить в кайф", 255.0),
            ("Макс Корж", "Горы по колено", "Maks Korzh", "Gory po koleno", 240.0),
            ("Баста", "Сансара", "Basta", "Sansara", 322.0),
            ("Basta", "Моя игра", "Баста", "Моя игра", 342.0),
            ("Баста", "Медлячок", "Basta", "Medlyachok", 315.0),
            ("Фараон", "Black Siemens", "PHARAOH", "Black Siemens", 161.0),
            ("PHARAOH", "Дико, например", "Фараон", "Дико, например", 165.0),
            ("Фараон", "Пять минут назад", "Pharaoh", "Пять минут назад", 188.0),
            ("Платина", "Санта Клаус", "Platina", "Санта Клаус", 144.0),
            ("Platina", "Ламбо", "Платина", "Ламбо", 159.0),
            ("Кишлак", "Музыка", "Kishlak", "Muzyka", 176.0),
            ("Kishlak", "Слезы", "Кишлак", "Слёзы", 190.0),
            ("Полматери", "Ярче звёзд", "Polmateri", "Ярче звезд", 155.0),
            ("Polmateri", "Псы", "Полматери", "Псы", 142.0),
            ("Щенки", "Белое платье", "Schenki", "Белое платье", 184.0),
            ("Schenki", "Мертвые сердца", "Щенки", "Мёртвые сердца", 192.0),
            ("Щенки", "Солнце", "Shchenki", "Solntse", 175.0),
            ("Нервы", "Батареи", "Nervy", "Batarei", 205.0),
            ("Nervy", "Кофе мой друг", "Нервы", "Кофе мой друг", 201.0),
            ("Кино", "Группа крови", "Kino", "Gruppa krovi", 286.0),
            ("Kino", "Спокойная ночь", "Кино", "Спокойная ночь", 367.0),
            ("Король и Шут", "Лесник", "Korol i Shut", "Lesnik", 191.0),
            ("Korol i Shut", "Кукла колдуна", "Король и Шут", "Кукла колдуна", 203.0),
            ("Три дня дождя", "Отпускай", "Tri dnya dozhdya", "Otpuskai", 196.0),
            ("Tri dnya dozhdya", "Демоны", "Три дня дождя", "Демоны", 174.0),
            ("Каспийский Груз", "Табор уходит в небо", "Kaspiyskiy Gruz", "Табор уходит в небо", 248.0),
            ("Kaspiyskiy Gruz", "Доедешь пиши", "Каспийский Груз", "Доедешь пиши", 235.0),
            ("Хаски", "Панелька", "Husky", "Панелька", 221.0),
            ("Husky", "Пуля дура", "Хаски", "Пуля дура", 204.0),
            ("Хаски", "Иуда", "Haski", "Iuda", 195.0),
            ("Монеточка", "Каждый раз", "Monetochka", "Kazhdyi raz", 208.0),
            ("Monetochka", "Нимфоманка", "Монеточка", "Нимфоманка", 194.0),
            ("Земфира", "Искала", "Zemfira", "Iskala", 214.0),
            ("Zemfira", "Хочешь?", "Земфира", "Хочешь", 197.0),
            ("Пошлая Молли", "Нон стоп", "Poshlaya Molly", "Нон стоп", 164.0),
            ("Poshlaya Molly", "ТМСТС", "Пошлая Молли", "ТМСТС", 180.0),
            ("Пошлая Молли", "Буду твоим пёсиком", "Poshlaya Molli", "Буду твоим песиком", 169.0),
            ("Макан", "ASPHALT 8", "MACAN", "ASPHALT 8", 136.0),
            ("MACAN", "Кино", "Макан", "Кино", 168.0),
            ("Егор Крид", "Самая самая", "Egor Kreed", "Самая самая", 230.0),
            ("Egor Kreed", "Невеста", "Егор Крид", "Невеста", 215.0),
            ("Мияги", "Captain", "Miyagi", "Captain", 213.0),
            ("Miyagi", "Самурай", "Мияги", "Самурай", 228.0),
            ("Эндшпиль", "Малиновый рассвет", "Endspiel", "Малиновый рассвет", 210.0),
            ("Endspiel", "Косандра", "Эндшпиль", "Косандра", 219.0),
            ("Сплин", "Выхода нет", "Splean", "Выхода нет", 225.0),
            ("Splean", "Орбит без сахара", "Сплин", "Орбит без сахара", 140.0),
            ("Нойз МС", "Выдыхай", "Noize MC", "Выдыхай", 222.0),
            ("Noize MC", "Из окна", "Нойз МС", "Из окна", 238.0),
            ("Дельфин", "Весна", "Dolphin", "Весна", 252.0),
            ("Dolphin", "Любовь", "Дельфин", "Любовь", 268.0),
            ("Фейс", "Юморист", "FACE", "Юморист", 172.0),
            ("FACE", "Бургер", "Фейс", "Бургер", 150.0),
            ("Мэйби Бэйби", "Аскорбинка", "Maybe Baby", "Аскорбинка", 145.0),
            ("Maybe Baby", "Похрюкай", "Мэйби Бэйби", "Похрюкай", 138.0),
            ("Пирокинезис", "Сигаретка без кнопки", "pyrokinesis", "Сигаретка без кнопки", 198.0),
            ("pyrokinesis", "Цветами радуги", "Пирокинезис", "Цветами радуги", 215.0),
            ("Молчат Дома", "Судно", "Molchat Doma", "Sudno", 141.0),
            ("Molchat Doma", "Танцевать", "Молчат Дома", "Танцевать", 202.0),
            ("Нюша", "Выбирать чудо", "NYUSHA", "Выбирать чудо", 260.0),
            ("Джизус", "Моё одиночество", "Dzhizus", "Moe odinochestvo", 176.0),
            ("Би-2", "Варвара", "Bi-2", "Varvara", 295.0),
        ];
        assert_eq!(stylized_pairs.len(), 160);
        for (idx, &(wa, wt, ca, ct, dur)) in stylized_pairs.iter().enumerate() {
            let src = if idx % 2 == 0 { "youtube" } else { "soundcloud" };
            push_pos("2_stylized", wt, wa, dur, src, ct, ca, dur);
        }

        // ── 3. YouTube channel suffixes (- Topic, VEVO, Official, Music, Records, TV) (100 pairs) ──
        let yt_suffixes = [
            " - Topic",
            "VEVO",
            " Official",
            " Music",
            " Official Music",
            " Official Channel",
            " Records",
            " TV",
            " - Official",
            " - Topic",
        ];
        for i in 0..100 {
            let (art, tit, dur) = standard_songs[i];
            let suf = yt_suffixes[i % yt_suffixes.len()];
            let ca = if suf == "VEVO" {
                format!("{}VEVO", art.replace(' ', ""))
            } else {
                format!("{art}{suf}")
            };
            push_pos("3_yt_suffix", tit, art, dur, "youtube", tit, &ca, dur + 1.0);
        }

        // ── 4. SoundCloud "Artist - Title" + no-space handles (120 pairs) ──
        let sc_uploaders = [
            "cloud_reuploads_99",
            "underground_vault",
            "fan_archive_2025",
            "mp3_dropper_ru",
            "night_tape_club",
            "vinyl_rips_hd",
        ];
        for i in 0..60 {
            let (art, tit, dur) = standard_songs[i];
            let sep = match i % 3 {
                0 => " - ",
                1 => " — ",
                _ => " – ",
            };
            let ct = format!("{art}{sep}{tit}");
            let ca = sc_uploaders[i % sc_uploaders.len()];
            push_pos("4_sc_art_in_title", tit, art, dur, "soundcloud", &ct, ca, dur);
        }
        // SoundCloud no-space handles (60 pairs: indices 60..120)
        for i in 0..60 {
            let (art, tit, dur) = standard_songs[60 + i];
            let handle: String = art
                .to_lowercase()
                .chars()
                .filter(|c| c.is_alphanumeric())
                .collect();
            let ca = if i % 4 == 0 {
                ru_to_lat(&handle)
            } else {
                handle
            };
            push_pos("4_sc_nospace", tit, art, dur, "soundcloud", tit, &ca, dur);
        }

        // ── 5. Multi-artist & collab formats (100 pairs) ──
        let collabs: &[(&str, &str, &str, &str, f64)] = &[
            ("Miyagi & Эндшпиль", "I Got Love", "Miyagi, Эндшпиль, Рем Дигга", "I Got Love (feat. Рем Дигга)", 276.0),
            ("Miyagi, Эндшпиль", "I Got Love (feat. Рем Дигга)", "Miyagi & Эндшпиль", "I Got Love", 276.0),
            ("Miyagi × Эндшпиль", "Fire Man", "Miyagi & Эндшпиль", "Fire Man", 215.0),
            ("Miyagi x Эндшпиль", "Тамада", "Miyagi", "Тамада feat. Эндшпиль", 224.0),
            ("Скриптонит, Truwer", "Цепи", "Скриптонит", "Цепи feat Truwer", 209.0),
            ("Скриптонит feat. Niman", "Танцуй сама", "Скриптонит, Niman", "Танцуй сама", 244.0),
            ("Баста и Гуф", "Моя игра", "Баста", "Моя игра при уч. Гуф", 342.0),
            ("Баста, Гуф", "Самурай", "Баста при уч. Гуф", "Самурай", 280.0),
            ("OG Buda, MAYOT", "Вина", "OG Buda × MAYOT", "Вина", 162.0),
            ("OG Buda & SODA LUV", "Дрип", "OG Buda", "Дрип ft SODA LUV", 155.0),
            ("PHARAOH, Boulevard Depo", "5 минут назад", "PHARAOH x Boulevard Depo", "5 минут назад", 188.0),
            ("PHARAOH feat. ЛСП", "Порнозвезда", "PHARAOH & ЛСП", "Порнозвезда", 198.0),
            ("ЛСП & Oxxxymiron", "Безумие", "ЛСП", "Безумие (feat. Oxxxymiron)", 230.0),
            ("Элджей, Feduk", "Розовое вино", "Allj & Feduk", "Розовое вино", 246.0),
            ("Big Baby Tape, kizaru", "99 Problems", "Big Baby Tape & kizaru", "99 Problems", 165.0),
            ("Big Baby Tape x Aarne", "Supersonic", "Big Baby Tape, Aarne", "Supersonic", 158.0),
            ("The Weeknd, Daft Punk", "Starboy", "The Weeknd", "Starboy (feat. Daft Punk)", 230.0),
            ("The Weeknd feat. Daft Punk", "I Feel It Coming", "The Weeknd & Daft Punk", "I Feel It Coming", 269.0),
            ("Daft Punk feat. Pharrell Williams", "Get Lucky", "Daft Punk, Pharrell Williams", "Get Lucky", 248.0),
            ("Travis Scott, Kendrick Lamar", "goosebumps", "Travis Scott", "goosebumps ft. Kendrick Lamar", 243.0),
            ("Travis Scott feat. Drake", "SICKO MODE", "Travis Scott", "SICKO MODE", 312.0),
            ("Billie Eilish & Khalid", "lovely", "Billie Eilish, Khalid", "lovely (with Khalid)", 200.0),
            ("Eminem feat. Dido", "Stan", "Eminem, Dido", "Stan", 404.0),
            ("Eminem & Rihanna", "Love The Way You Lie", "Eminem", "Love The Way You Lie (feat. Rihanna)", 263.0),
            ("Kanye West, Jay-Z", "Ni**as In Paris", "Kanye West & Jay-Z", "Nias In Paris", 219.0),
            ("Lil Peep & XXXTENTACION", "Falling Down", "Lil Peep, XXXTENTACION", "Falling Down", 196.0),
            ("Lil Peep feat. Lil Tracy", "Witchblades", "Lil Peep x Lil Tracy", "Witchblades", 150.0),
            ("Post Malone, Swae Lee", "Sunflower", "Post Malone & Swae Lee", "Sunflower", 158.0),
            ("Drake, Future", "Life Is Good", "Drake", "Life Is Good (feat. Future)", 237.0),
            ("Calvin Harris & Dua Lipa", "One Kiss", "Calvin Harris, Dua Lipa", "One Kiss", 214.0),
            ("Major Lazer, DJ Snake, MØ", "Lean On", "Major Lazer & DJ Snake", "Lean On (feat. MØ)", 176.0),
            ("David Guetta feat. Sia", "Titanium", "David Guetta, Sia", "Titanium", 245.0),
            ("Gorillaz feat. De La Soul", "Feel Good Inc.", "Gorillaz", "Feel Good Inc.", 222.0),
            ("Queen & David Bowie", "Under Pressure", "Queen, David Bowie", "Under Pressure", 248.0),
            ("Linkin Park & Jay-Z", "Numb/Encore", "Linkin Park, Jay-Z", "Numb Encore", 205.0),
            ("MORGENSHTERN & Элджей", "Cadillac", "Моргенштерн, Allj", "Cadillac", 177.0),
            ("HammAli & Navai", "Пустите меня на танцпол", "HammAli, Navai", "Пустите меня на танцпол", 214.0),
            ("Мальбэк и Сюзанна", "Равнодушие", "Мальбэк, Сюзанна", "Равнодушие", 198.0),
            ("Три дня дождя, Тринадцать карат", "Больше не буду", "Три дня дождя & Тринадцать карат", "Больше не буду", 185.0),
            ("Платина, OG Buda", "Это не любовь", "Платина × OG Buda", "Это не любовь", 166.0),
            ("Saluki, 104", "Тупик", "Saluki & 104", "Тупик", 202.0),
            ("Каспийский Груз feat. Слим", "18+", "Каспийский Груз", "18+ (feat. Slim)", 230.0),
            ("JONY, The Limba", "Босс", "JONY & The Limba", "Босс", 174.0),
            ("BUSHIDO ZHO, Aarne", "Тесно", "BUSHIDO ZHO x Aarne", "Тесно", 152.0),
            ("Playboi Carti feat. Lil Uzi Vert", "Shoota", "Playboi Carti, Lil Uzi Vert", "Shoota", 153.0),
            ("Juice WRLD & Marshmello", "Come & Go", "Juice WRLD, Marshmello", "Come and Go", 205.0),
            ("21 Savage & Metro Boomin", "Runnin", "21 Savage, Metro Boomin", "Runnin", 195.0),
            ("A$AP Rocky feat. Skepta", "Praise The Lord", "ASAP Rocky", "Praise The Lord (Da Shine) [feat. Skepta]", 205.0),
            ("Kendrick Lamar & SZA", "All The Stars", "Kendrick Lamar, SZA", "All The Stars", 232.0),
            ("Skrillex, Fred again.., Flowdan", "Rumble", "Skrillex & Fred again", "Rumble", 146.0),
        ];
        assert_eq!(collabs.len(), 50);
        // Push both forward (50) and reverse / SC reupload variant (50) = 100
        for (i, &(wa, wt, ca, ct, dur)) in collabs.iter().enumerate() {
            push_pos("5_collab_fwd", wt, wa, dur, "youtube", ct, ca, dur);
            let sc_ct = format!("{ca} - {ct}");
            let sc_ca = sc_uploaders[i % sc_uploaders.len()];
            push_pos("5_collab_sc", wt, wa, dur, "soundcloud", &sc_ct, sc_ca, dur + 1.0);
        }

        // ── 6. Punctuation / apostrophes / quotes / dashes / & vs and / Pt. vs Part / Vol. vs Volume / № vs # / ... / ё vs е (90 pairs) ──
        let punct_pairs: &[(&str, &str, &str, f64)] = &[
            ("$uicideboy$", "Kill Yourself Pt. 2", "Kill Yourself Part 2", 155.0),
            ("$uicideboy$", "Kill Yourself (Part III)", "Kill Yourself Pt. 3", 142.0),
            ("$uicideboy$", "Kill Yourself Pt. 4", "Kill Yourself (Part IV)", 160.0),
            ("Led Zeppelin", "Rock & Roll", "Rock and Roll", 220.0),
            ("Juice WRLD", "Come & Go", "Come and Go", 205.0),
            ("Queen", "Don't Stop Me Now", "Dont Stop Me Now", 209.0),
            ("Guns N' Roses", "Sweet Child O' Mine", "Sweet Child O Mine", 356.0),
            ("AC/DC", "Rock 'n' Roll Train", "Rock n Roll Train", 261.0),
            ("Arctic Monkeys", "Do I Wanna Know?", "Do I Wanna Know", 272.0),
            ("Arctic Monkeys", "Why'd You Only Call Me When You're High?", "Whyd You Only Call Me When Youre High", 161.0),
            ("The Beatles", "Sgt. Pepper's Lonely Hearts Club Band", "Sgt Peppers Lonely Hearts Club Band", 122.0),
            ("Pink Floyd", "Shine On You Crazy Diamond (Pts. 1-5)", "Shine On You Crazy Diamond", 811.0),
            ("Daft Punk", "Harder, Better, Faster, Stronger", "Harder Better Faster Stronger", 224.0),
            ("Kendrick Lamar", "m.A.A.d city", "maad city", 350.0),
            ("Kendrick Lamar", "Bitch, Don't Kill My Vibe", "Bitch Dont Kill My Vibe", 310.0),
            ("Travis Scott", "CAN'T SAY", "Cant Say", 198.0),
            ("Kanye West", "Can't Tell Me Nothing", "Cant Tell Me Nothing", 271.0),
            ("Eminem", "'Till I Collapse", "Till I Collapse", 297.0),
            ("Nirvana", "Heart-Shaped Box", "Heart Shaped Box", 281.0),
            ("System Of A Down", "B.Y.O.B.", "BYOB", 255.0),
            ("Radiohead", "Exit Music (For A Film)", "Exit Music", 264.0),
            ("Linkin Park", "What I've Done", "What Ive Done", 205.0),
            ("Billie Eilish", "when the party's over", "when the partys over", 196.0),
            ("The Weeknd", "Can't Feel My Face", "Cant Feel My Face", 213.0),
            ("Tame Impala", "Feels Like We Only Go Backwards", "Feels Like We Only Go Backwards...", 192.0),
            ("M83", "Wait...", "Wait", 343.0),
            ("Daft Punk", "Chronicles Vol. 1", "Chronicles Volume 1", 210.0),
            ("Daft Punk", "Chronicles Volume 2", "Chronicles Vol. 2", 215.0),
            ("Daft Punk", "Chronicles Vol. III", "Chronicles Volume 3", 220.0),
            ("Кино", "Звезда по имени «Солнце»", "Звезда по имени Солнце", 225.0),
            ("Кино", "Песня без слов...", "Песня без слов", 306.0),
            ("Кино", "Троллейбус №1", "Троллейбус #1", 172.0),
            ("Кино", "Фильм № 2", "Фильм #2", 180.0),
            ("Скриптонит", "Вёсла", "Весла", 205.0),
            ("Скриптонит", "Тёмные аллеи", "Темные аллеи", 218.0),
            ("Монеточка", "Всё прошло", "Все прошло", 190.0),
            ("Гражданская Оборона", "Всё идёт по плану", "Все идет по плану", 298.0),
            ("Нервы", "Слишком влюблён", "Слишком влюблен", 213.0),
            ("Сплин", "Моё сердце", "Мое сердце", 248.0),
            ("Полматери", "Ярче звёзд", "Ярче звезд", 155.0),
            ("Щенки", "Мёртвые сердца", "Мертвые сердца", 192.0),
            ("Кишлак", "Слёзы", "Слезы", 190.0),
            ("Земфира", "Хочешь?", "Хочешь", 197.0),
            ("Земфира", "П.М.М.Л.", "ПММЛ", 215.0),
            ("Король и Шут", "Ели мясо мужики...", "Ели мясо мужики", 134.0),
            ("Король и Шут", "Дурак и молния", "Дурак & молния", 115.0),
            ("Пошлая Молли", "Буду твоим пёсиком", "Буду твоим песиком", 169.0),
            ("Джизус", "Моё одиночество", "Мое одиночество", 176.0),
            ("Три дня дождя", "Где ты?", "Где ты", 181.0),
            ("ЛСП", "Бэйби...", "Бэйби", 210.0),
            ("Баста", "Тёмная ночь", "Темная ночь", 230.0),
            ("Оксимирон", "Кто убил Марка?", "Кто убил Марка", 574.0),
            ("Макс Корж", "Жить в кайф!", "Жить в кайф", 255.0),
            ("PHARAOH", "Дико, например", "Дико например", 165.0),
            ("Платина", "Бриллианты...", "Бриллианты", 148.0),
            ("Хаски", "Чёрным-черно", "Черным черно", 215.0),
            ("Каспийский Груз", "Всё за $1", "Все за 1", 225.0),
            ("zhanulka", "кис-кис", "кис кис", 132.0),
            ("Звери", "Районы-кварталы", "Районы кварталы", 204.0),
            ("Би-2", "Моё рок-н-ролл", "Мое рок н ролл", 300.0),
            ("Мумий Тролль", "Утекай!", "Утекай", 141.0),
            ("Агата Кристи", "Опиум для никого...", "Опиум для никого", 235.0),
            ("Молчат Дома", "Крыши...", "Крыши", 172.0),
            ("DEAD BLONDE", "«Мальчик на девятке»", "Мальчик на девятке", 193.0),
            ("MACAN", "Без названия...", "Без названия", 165.0),
            ("OG Buda", "Даёт 2", "Дает 2", 152.0),
            ("MORGENSHTERN", "Лёд", "Лед", 160.0),
            ("Элджей", "Рваные джинсы...", "Рваные джинсы", 203.0),
            ("Metallica", "One...", "One", 447.0),
            ("Metallica", "Seek & Destroy", "Seek and Destroy", 415.0),
            ("Slipknot", "Wait and Bleed", "Wait & Bleed", 147.0),
            ("Nirvana", "Rape Me!", "Rape Me", 170.0),
            ("Deftones", "My Own Summer (Shove It)", "My Own Summer", 215.0),
            ("Gorillaz", "Clint Eastwood...", "Clint Eastwood", 340.0),
            ("Lana Del Rey", "Young and Beautiful", "Young & Beautiful", 236.0),
            ("The Neighbourhood", "Daddy Issues...", "Daddy Issues", 260.0),
            ("Cigarettes After Sex", "K.", "K", 317.0),
            ("Pink Floyd", "Another Brick in the Wall, Pt. 2", "Another Brick in the Wall Part 2", 239.0),
            ("Pink Floyd", "Another Brick in the Wall Part II", "Another Brick in the Wall Pt. 2", 239.0),
            ("Queen", "We Will Rock You!", "We Will Rock You", 122.0),
            ("Queen", "Another One Bites the Dust...", "Another One Bites the Dust", 214.0),
            ("Twenty One Pilots", "Tear in My Heart...", "Tear in My Heart", 188.0),
            ("Lil Peep", "Crybaby...", "Crybaby", 248.0),
            ("Playboi Carti", "Stop Breathing!", "Stop Breathing", 218.0),
            ("Rammstein", "Ich Will!", "Ich Will", 217.0),
            ("Kavinsky", "Pacific Coast Highway...", "Pacific Coast Highway", 379.0),
            ("Justice", "We Are Your Friends!", "We Are Your Friends", 258.0),
            ("Aphex Twin", "Avril 14th...", "Avril 14th", 125.0),
            ("Crystal Castles", "Vanished...", "Vanished", 242.0),
            ("Radiohead", "Everything In Its Right Place...", "Everything In Its Right Place", 251.0),
        ];
        assert_eq!(punct_pairs.len(), 90);
        for (i, &(art, wt, ct, dur)) in punct_pairs.iter().enumerate() {
            let src = if i % 2 == 0 { "youtube" } else { "soundcloud" };
            push_pos("6_punctuation", wt, art, dur, src, ct, art, dur);
        }

        // ── 7. Extra noise in candidate title (90 pairs) ──
        let noise_tags = [
            " (Official Video)",
            " [Official Audio]",
            " (Lyrics)",
            " - 2011 Remaster",
            " (Explicit)",
            " (Deluxe)",
            " [HQ]",
            " | Prod. by Metro Boomin",
            " (Official Music Video)",
            " [Official Visualizer]",
            " - Remastered 2020",
            " (Bonus Track)",
            " | Клип",
            " (Премьера клипа)",
            " [4K Remaster]",
            " - Single Version",
            " (Lyric Video)",
            " [Audio]",
        ];
        for i in 0..90 {
            let (art, tit, dur) = standard_songs[i];
            let noise = noise_tags[i % noise_tags.len()];
            let ct = format!("{tit}{noise}");
            let src = if i % 2 == 0 { "youtube" } else { "soundcloud" };
            push_pos("7_noise", tit, art, dur, src, &ct, art, dur + 2.0);
        }

        // ── 8. Official music video duration delta (+65s to +115s) (50 pairs) ──
        for i in 0..50 {
            let (art, tit, dur) = standard_songs[i];
            let delta = 65.0 + (i as f64); // +65s .. +114s
            let (src, ct, ca) = if i % 5 == 0 {
                // SoundCloud/YT "Artist - Title (Official Video)" WITH +65..+114s MV delta!
                ("youtube", format!("{art} - {tit} (Official Video)"), format!("{art} Official"))
            } else {
                ("youtube", format!("{tit} (Official Music Video)"), format!("{art} - Topic"))
            };
            push_pos("8_mv_duration", tit, art, dur, src, &ct, &ca, dur + delta);
        }

        // ── 9. Variant positive matches (80 pairs) ──
        let variant_pairs: &[(&str, &str, &str, &str, f64, f64)] = &[
            // Speed up / Sped up / Nightcore / 1.25x / Ускоренная (20)
            ("Juice WRLD", "Hurt Me (speed up)", "Juice WRLD", "Hurt Me (sped up)", 102.0, 101.0),
            ("Tame Impala", "The Less I Know The Better (speed up)", "night_edits", "Tame Impala - The Less I Know The Better (Sped Up)", 175.0, 176.0),
            ("The Weeknd", "Blinding Lights (sped up)", "The Weeknd", "Blinding Lights (Speed Up)", 165.0, 166.0),
            ("Arctic Monkeys", "505 (speed up)", "sc_sped", "Arctic Monkeys - 505 (Nightcore)", 200.0, 198.0),
            ("Billie Eilish", "bad guy (speed up)", "Billie Eilish", "bad guy (1.25x)", 155.0, 156.0),
            ("Скриптонит", "Цепи (speed up)", "fan_sc", "Скриптонит - Цепи (ускоренная)", 170.0, 168.0),
            ("Кино", "Группа крови (ускоренная)", "Кино", "Группа крови (speed up)", 230.0, 228.0),
            ("Три дня дождя", "Демоны (speed up)", "sc_fast", "Три дня дождя - Демоны (спидап)", 142.0, 141.0),
            ("ЛСП", "Монетка (спидап)", "ЛСП", "Монетка (sped up)", 175.0, 174.0),
            ("Пошлая Молли", "Нон стоп (speed up)", "Пошлая Молли", "Нон стоп speedup", 132.0, 134.0),
            ("zhanulka", "не я (speed up)", "zhanulka", "не я (sped up)", 118.0, 117.0),
            ("DEAD BLONDE", "Мальчик на девятке (speed up)", "DEAD BLONDE", "Мальчик на девятке (ускоренная версия)", 158.0, 160.0),
            ("OG Buda", "Пассивка (speed up)", "ogbuda", "Пассивка (1.2x)", 122.0, 121.0),
            ("Lil Peep", "Star Shopping (Nightcore)", "nc_channel", "Lil Peep - Star Shopping (Speed Up)", 115.0, 116.0),
            ("Radiohead", "Creep (sped up)", "Radiohead", "Creep (Fast Version)", 190.0, 188.0),
            ("Playboi Carti", "Sky (speed up)", "Playboi Carti", "Sky (sped up)", 156.0, 155.0),
            ("Travis Scott", "goosebumps (speed up)", "Travis Scott", "goosebumps (Nightcore)", 195.0, 197.0),
            ("Linkin Park", "Numb (Nightcore)", "Linkin Park", "Numb (1.3x)", 148.0, 150.0),
            ("Молчат Дома", "Судно (speed up)", "Molchat Doma", "Sudno (sped up)", 116.0, 115.0),
            ("PHARAOH", "Black Siemens (speed up)", "Фараон", "Black Siemens (спид ап)", 130.0, 132.0),
            // Slowed & Slowed + Reverb (20)
            ("The Weeknd", "After Hours (slowed)", "The Weeknd", "After Hours (Slowed Down)", 420.0, 418.0),
            ("The Weeknd", "Blinding Lights (slowed + reverb)", "slow_vibes", "The Weeknd - Blinding Lights (Slowed & Reverb)", 240.0, 242.0),
            ("Tame Impala", "Let It Happen (slowed + reverb)", "Tame Impala", "Let It Happen (slowed and reverb)", 530.0, 528.0),
            ("Radiohead", "Creep (slowed)", "Radiohead", "Creep (Slowed + Reverb)", 280.0, 282.0),
            ("Arctic Monkeys", "505 (slowed + reverb)", "Arctic Monkeys", "505 (slowed reverb)", 300.0, 298.0),
            ("Скриптонит", "Положение (slowed + reverb)", "Скриптонит", "Положение (замедленная + реверб)", 330.0, 328.0),
            ("Кино", "Спокойная ночь (замедленная)", "Кино", "Спокойная ночь (slowed)", 420.0, 418.0),
            ("Три дня дождя", "Отпускай (slowed + reverb)", "Три дня дождя", "Отпускай (slowed + reverb)", 230.0, 231.0),
            ("Молчат Дома", "Судно (slowed + reverb)", "Molchat Doma", "Sudno (slowed & reverb)", 175.0, 174.0),
            ("Lil Peep", "Star Shopping (slowed + reverb)", "Lil Peep", "Star Shopping (slowed reverb)", 172.0, 173.0),
            ("Juice WRLD", "Lucid Dreams (slowed)", "Juice WRLD", "Lucid Dreams (slow version)", 285.0, 283.0),
            ("Playboi Carti", "Sky (slowed + reverb)", "Playboi Carti", "Sky (slowed & reverbed)", 235.0, 234.0),
            ("ЛСП", "Тело (замедленная + реверб)", "ЛСП", "Тело (slowed + reverb)", 275.0, 276.0),
            ("PHARAOH", "Дико, например (slowed)", "PHARAOH", "Дико, например (замедленная)", 198.0, 200.0),
            ("Платина", "Санта Клаус (slowed + reverb)", "Платина", "Санта Клаус (slowed & reverb)", 175.0, 174.0),
            ("Travis Scott", "90210 (slowed + reverb)", "Travis Scott", "90210 (slowed reverb)", 400.0, 398.0),
            ("Lana Del Rey", "Summertime Sadness (slowed + reverb)", "Lana Del Rey", "Summertime Sadness (slowed + reverb)", 315.0, 314.0),
            ("The Neighbourhood", "Sweater Weather (slowed)", "The Neighbourhood", "Sweater Weather (slowed down)", 288.0, 286.0),
            ("Cigarettes After Sex", "Apocalypse (slowed + reverb)", "Cigarettes After Sex", "Apocalypse (slowed and reverb)", 340.0, 341.0),
            ("Kavinsky", "Nightcall (slowed + reverb)", "Kavinsky", "Nightcall (slowed reverb)", 305.0, 304.0),
            // Remix / Acoustic / Instrumental / Live / 8D / Bass Boosted / Piano (40)
            ("The Weeknd", "Blinding Lights (Remix)", "The Weeknd", "Blinding Lights (Major Lazer Remix)", 210.0, 212.0),
            ("Lana Del Rey", "Summertime Sadness (Remix)", "Lana Del Rey", "Summertime Sadness (Cedric Gervais Remix)", 215.0, 214.0),
            ("Скриптонит", "Положение (Remix)", "Скриптонит", "Положение (Phonk Remix)", 210.0, 208.0),
            ("Король и Шут", "Лесник (Ремикс)", "Король и Шут", "Лесник (RMX)", 195.0, 194.0),
            ("Daft Punk", "Around the World (Remix)", "Daft Punk", "Around the World (VIP Mix)", 320.0, 318.0),
            ("Linkin Park", "In The End (Remix)", "Linkin Park", "In The End (Mellen Gi Remix)", 218.0, 217.0),
            ("Playboi Carti", "Sky (Remix)", "Playboi Carti", "Sky (Jersey Club)", 180.0, 182.0),
            ("Travis Scott", "goosebumps (Remix)", "Travis Scott", "goosebumps (HVME Remix)", 162.0, 164.0),
            ("Radiohead", "Creep (Acoustic)", "Radiohead", "Creep (Acoustic Version)", 258.0, 256.0),
            ("Nirvana", "Lithium (Acoustic)", "Nirvana", "Lithium - Acoustic", 240.0, 242.0),
            ("Linkin Park", "Numb (Acoustic)", "Linkin Park", "Numb (Acoustic)", 195.0, 194.0),
            ("Кино", "Кукушка (Акустика)", "Кино", "Кукушка (акустическая версия)", 350.0, 348.0),
            ("Нервы", "Батареи (Акустическая версия)", "Нервы", "Батареи (Acoustic)", 210.0, 208.0),
            ("Земфира", "Хочешь (Акустика)", "Земфира", "Хочешь (акустическая)", 202.0, 200.0),
            ("Макс Корж", "Малиновый закат (Акустика)", "Max Korzh", "Малиновый закат (Acoustic)", 225.0, 224.0),
            ("Три дня дождя", "Отпускай (Acoustic)", "Три дня дождя", "Отпускай (акустика)", 195.0, 194.0),
            ("Eminem", "Lose Yourself (Instrumental)", "Eminem", "Lose Yourself (Instrumental)", 326.0, 325.0),
            ("Kanye West", "Flashing Lights (Instrumental)", "Kanye West", "Flashing Lights - Instrumental", 237.0, 236.0),
            ("Kendrick Lamar", "HUMBLE. (Instrumental)", "Kendrick Lamar", "HUMBLE Instrumental", 177.0, 178.0),
            ("Скриптонит", "Цепи (Минус)", "Скриптонит", "Цепи (Instrumental)", 209.0, 210.0),
            ("Баста", "Моя игра (Инструментал)", "Баста", "Моя игра (минусовка)", 340.0, 338.0),
            ("Оксимирон", "Город под подошвой (Минусовка)", "Oxxxymiron", "Город под подошвой (Instrumental)", 246.0, 245.0),
            ("Queen", "Bohemian Rhapsody (Live)", "Queen", "Bohemian Rhapsody (Live at Wembley)", 365.0, 368.0),
            ("Nirvana", "Smells Like Teen Spirit (Live)", "Nirvana", "Smells Like Teen Spirit - Live", 310.0, 312.0),
            ("Кино", "Группа крови (Live)", "Кино", "Группа крови (Лайв)", 295.0, 293.0),
            ("Король и Шут", "Кукла колдуна (Лайв)", "Король и Шут", "Кукла колдуна (Live Version)", 210.0, 212.0),
            ("Metallica", "Master of Puppets (Live)", "Metallica", "Master of Puppets (Live Session)", 520.0, 525.0),
            ("Pink Floyd", "Comfortably Numb (Live)", "Pink Floyd", "Comfortably Numb (Live in Pompeii)", 400.0, 405.0),
            ("The Weeknd", "Blinding Lights (8D Audio)", "The Weeknd", "Blinding Lights [8D]", 200.0, 201.0),
            ("Billie Eilish", "bad guy (8D)", "Billie Eilish", "bad guy (8D Audio)", 194.0, 195.0),
            ("Travis Scott", "SICKO MODE (8D Audio)", "Travis Scott", "SICKO MODE (8D)", 312.0, 313.0),
            ("Скриптонит", "Космос (8D)", "Скриптонит", "Космос (8д)", 210.0, 211.0),
            ("MORGENSHTERN", "Cadillac (8D Audio)", "MORGENSHTERN", "Cadillac (8D)", 177.0, 178.0),
            ("Playboi Carti", "Magnolia (Bass Boosted)", "Playboi Carti", "Magnolia (BassBoost)", 181.0, 182.0),
            ("Big Baby Tape", "Gimme The Loot (Bass Boosted)", "Big Baby Tape", "Gimme The Loot (Бассбуст)", 140.0, 141.0),
            ("OG Buda", "Бандит (Басбуст)", "OG Buda", "Бандит (Bass Boosted)", 160.0, 161.0),
            ("MACAN", "ASPHALT 8 (Bass Boost)", "MACAN", "ASPHALT 8 (Bass Boosted)", 136.0, 137.0),
            ("Eminem", "Without Me (Bass Boosted)", "Eminem", "Without Me (BassBoosted)", 290.0, 291.0),
            ("Linkin Park", "Numb (Piano Version)", "Linkin Park", "Numb (Piano)", 190.0, 192.0),
            ("Radiohead", "No Surprises (Piano)", "Radiohead", "No Surprises (Piano Solo)", 225.0, 224.0),
        ];
        assert_eq!(variant_pairs.len(), 80);
        for (i, &(wa, wt, ca, ct, wd, cd)) in variant_pairs.iter().enumerate() {
            let src = if i % 2 == 0 { "soundcloud" } else { "youtube" };
            push_pos("9_variants", wt, wa, wd, src, ct, ca, cd);
        }

        // ── 10. Short 1-word / numeric titles AND long multi-word titles (50 pairs) ──
        let short_and_long: &[(&str, &str, &str, &str, f64)] = &[
            // Short 1-word / 1-char / numeric (25)
            ("Tame Impala", "Loser", "cloud_99", "Tame Impala - Loser", 215.0),
            ("Radiohead", "Creep", "Radiohead - Topic", "Creep (Official Video)", 238.0),
            ("Linkin Park", "Numb", "LinkinParkVEVO", "Numb [Official Audio]", 187.0),
            ("Земфира", "Я", "Земфира", "Я", 180.0),
            ("Земфира", "Я", "sc_fan", "Земфира - Я", 180.0),
            ("Земфира", "Я", "Zemfira - Topic", "Я (Official Audio)", 180.0),
            ("t.A.T.u.", "200", "tatu", "200", 210.0),
            ("Arctic Monkeys", "505", "Arctic Monkeys - Topic", "505", 253.0),
            ("Arctic Monkeys", "505", "sc_indie", "Arctic Monkeys - 505 [HQ]", 253.0),
            ("Travis Scott", "90210", "Travis Scott", "90210 (feat. Kacy Hill)", 339.0),
            ("Travis Scott", "90210", "reupload_ts", "Travis Scott - 90210", 339.0),
            ("The Weeknd", "XO", "The Weeknd - Topic", "XO", 200.0),
            ("The Weeknd", "XO", "weeknd_vault", "The Weeknd - XO (Audio)", 200.0),
            ("Playboi Carti", "Sky", "Playboi Carti - Topic", "Sky (Official Video)", 193.0),
            ("Metallica", "One", "Metallica Official", "One - Remastered", 447.0),
            ("M83", "Wait", "M83", "Wait (Official Audio)", 343.0),
            ("ЛСП", "Тело", "LSP", "Тело", 234.0),
            ("Скриптонит", "Цепи", "Skryptonite", "Цепи", 209.0),
            ("Полматери", "Псы", "Polmateri", "Псы", 142.0),
            ("MORGENSHTERN", "Лёд", "Моргенштерн", "Лед", 160.0),
            ("Элджей", "360", "Allj", "360", 170.0),
            ("MACAN", "Кино", "Макан", "Кино", 168.0),
            ("Кишлак", "Дым", "Kishlak", "Дым", 165.0),
            ("Баста", "Сон", "Basta", "Сон", 240.0),
            ("Хаски", "Иуда", "Husky", "Иуда", 195.0),
            // Long multi-word titles + slight word reorder / deluxe noise (25)
            ("Tame Impala", "The Less I Know The Better", "Tame Impala - Topic", "The Less I Know The Better (Official Audio)", 216.0),
            ("Nirvana", "Smells Like Teen Spirit", "NirvanaVEVO", "Smells Like Teen Spirit (Remastered 2021)", 301.0),
            ("My Chemical Romance", "Welcome to the Black Parade", "My Chemical Romance", "Welcome to the Black Parade [Official Music Video]", 311.0),
            ("Tears for Fears", "Everybody Wants to Rule the World", "Tears for Fears - Topic", "Everybody Wants to Rule the World - Remastered", 251.0),
            ("Pink Floyd", "Wish You Were Here", "Pink Floyd Official", "Wish You Were Here (2011 Remaster)", 334.0),
            ("The Beatles", "While My Guitar Gently Weeps", "The Beatles - Topic", "While My Guitar Gently Weeps (Remastered 2009)", 285.0),
            ("Panic! At The Disco", "I Write Sins Not Tragedies", "Panic At The Disco", "I Write Sins Not Tragedies (Official Video)", 186.0),
            ("Fall Out Boy", "Sugar, We're Goin Down", "Fall Out Boy", "Sugar Were Goin Down", 229.0),
            ("Red Hot Chili Peppers", "Under the Bridge", "Red Hot Chili Peppers Official", "Under the Bridge (Official Audio)", 264.0),
            ("Guns N' Roses", "Welcome To The Jungle", "Guns N Roses", "Welcome To The Jungle - Remastered", 273.0),
            ("Queen", "Don't Stop Me Now", "Queen Official", "Dont Stop Me Now (2011 Remaster)", 209.0),
            ("Led Zeppelin", "Babe I'm Gonna Leave You", "Led Zeppelin", "Babe Im Gonna Leave You (Remaster)", 402.0),
            ("Кино", "Звезда по имени Солнце", "Kino - Topic", "Звезда по имени Солнце (Ремастер)", 225.0),
            ("Король и Шут", "Проклятый старый дом", "Korol i Shut", "Проклятый старый дом (Official Audio)", 257.0),
            ("Гражданская Оборона", "Всё идёт по плану", "Grazhdanskaya Oborona", "Все идет по плану", 298.0),
            ("Би-2", "Полковнику никто не пишет", "Bi-2 Official", "Полковнику никто не пишет (Official Video)", 294.0),
            ("Пошлая Молли", "Любимая песня твоей сестры", "Poshlaya Molly", "Любимая песня твоей сестры [HQ]", 175.0),
            ("Каспийский Груз", "Табор уходит в небо", "Kaspiyskiy Gruz", "Табор уходит в небо (Official Audio)", 248.0),
            ("Оксимирон", "Город под подошвой", "Oxxxymiron Official", "Город под подошвой | Клип", 246.0),
            ("Скриптонит", "Это любовь", "Skryptonite", "Это любовь (Official Audio)", 295.0),
            ("Нервы", "Кофе мой друг", "Nervy", "Кофе мой друг (Official Video)", 201.0),
            ("Три дня дождя", "Где ты", "Tri dnya dozhdya", "Где ты (Official Audio)", 181.0),
            ("Макс Корж", "Горы по колено", "Max Korzh Official", "Горы по колено (Премьера)", 240.0),
            ("Баста", "Выпускной (Медлячок)", "Basta", "Выпускной", 328.0),
            ("HammAli & Navai", "Пустите меня на танцпол", "HammAli, Navai", "Пустите меня на танцпол (Official Audio)", 214.0),
        ];
        assert_eq!(short_and_long.len(), 50);
        for (i, &(wa, wt, ca, ct, dur)) in short_and_long.iter().enumerate() {
            let src = if i % 2 == 0 { "youtube" } else { "soundcloud" };
            push_pos("10_short_long", wt, wa, dur, src, ct, ca, dur);
        }

        // Verify exact 1,000 positive pairs and all 1,000 are genuinely distinct!
        assert_eq!(positives.len(), 1000, "benchmark must contain exactly 1000 positive cases");
        let unique_keys: HashSet<String> = positives
            .iter()
            .map(|c| {
                format!(
                    "{}|{}|{}|{}|{}|{}|{:.0}|{:.0}",
                    c.cat, c.want_artist, c.want_title, c.cand_src, c.cand_artist, c.cand_title, c.want_dur, c.cand_dur
                )
            })
            .collect();
        assert_eq!(unique_keys.len(), 1000, "all 1000 benchmark pairs must be distinct");

        let mut pos_failures: Vec<String> = Vec::new();
        for (i, c) in positives.iter().enumerate() {
            let cand = Track {
                source: c.cand_src.into(),
                id: format!("pos_{i}"),
                title: c.cand_title.clone(),
                artist: c.cand_artist.clone(),
                artwork: None,
                duration_sec: c.cand_dur,
                url: String::new(),
            };
            let sc = score(&cand, &c.want_title, &c.want_artist, c.want_dur);
            if sc.is_none_or(|v| v < 3) {
                pos_failures.push(format!(
                    "#{i} [{}] want=({} — {} {:.0}s) cand=([{}] {} — {} {:.0}s) => {:?}",
                    c.cat, c.want_artist, c.want_title, c.want_dur, c.cand_src, c.cand_artist, c.cand_title, c.cand_dur, sc
                ));
            }
        }

        // ── Strict Negative / Anti-False-Positive Corpus (100 cases) ──
        let negatives: &[(&str, &str, &str, f64, &str, &str, &str, f64)] = &[
            // Wrong artist, exact same title (25)
            ("neg_wrong_artist", "Tame Impala", "Loser", 215.0, "youtube", "Beck", "Loser", 235.0),
            ("neg_wrong_artist", "Radiohead", "Creep", 238.0, "youtube", "Stone Temple Pilots", "Creep", 240.0),
            ("neg_wrong_artist", "Radiohead", "Creep", 238.0, "youtube", "TLC", "Creep", 268.0),
            ("neg_wrong_artist", "Linkin Park", "Numb", 187.0, "youtube", "Usher", "Numb", 226.0),
            ("neg_wrong_artist", "Playboi Carti", "Sky", 193.0, "youtube", "Sonique", "Sky", 250.0),
            ("neg_wrong_artist", "Metallica", "One", 447.0, "youtube", "U2", "One", 276.0),
            ("neg_wrong_artist", "Metallica", "One", 447.0, "youtube", "Swedish House Mafia", "One", 240.0),
            ("neg_wrong_artist", "M83", "Midnight City", 243.0, "youtube", "Another Artist", "Midnight City", 243.0),
            ("neg_wrong_artist", "The Weeknd", "Starboy", 230.0, "youtube", "Random Cover Band", "Starboy", 230.0),
            ("neg_wrong_artist", "Скриптонит", "Цепи", 209.0, "soundcloud", "Другой Рэпер", "Цепи", 209.0),
            ("neg_wrong_artist", "Кино", "Кукушка", 400.0, "youtube", "Полина Гагарина", "Кукушка", 232.0),
            ("neg_wrong_artist", "Земфира", "Искала", 214.0, "youtube", "Неизвестный Артист", "Искала", 214.0),
            ("neg_wrong_artist", "ЛСП", "Монетка", 212.0, "soundcloud", "Фан Кавер", "Монетка", 212.0),
            ("neg_wrong_artist", "Баста", "Сансара", 322.0, "youtube", "Хор Мальчиков", "Сансара", 322.0),
            ("neg_wrong_artist", "Король и Шут", "Лесник", 191.0, "youtube", "Гитарист Вася", "Лесник", 191.0),
            ("neg_wrong_artist", "Нервы", "Батареи", 205.0, "soundcloud", "Инди Группа", "Батареи", 205.0),
            ("neg_wrong_artist", "Три дня дождя", "Демоны", 174.0, "youtube", "Imagine Dragons", "Демоны", 174.0),
            ("neg_wrong_artist", "OG Buda", "Бандит", 160.0, "soundcloud", "Тимати", "Бандит", 160.0),
            ("neg_wrong_artist", "MORGENSHTERN", "Cadillac", 177.0, "youtube", "Unknown MC", "Cadillac", 177.0),
            ("neg_wrong_artist", "Beyoncé", "Halo", 261.0, "youtube", "Depeche Mode", "Halo", 270.0),
            ("neg_wrong_artist", "Måneskin", "Beggin'", 211.0, "youtube", "Madcon", "Beggin", 216.0),
            // Subtle artist+title crossover & short-artist substring traps (4)
            ("neg_crossover", "Lil Baby", "Baby", 180.0, "youtube", "Lil Pump", "Baby", 180.0),
            ("neg_crossover", "DJ Snake", "Snake", 190.0, "youtube", "DJ Khaled", "Snake", 190.0),
            ("neg_short_artist", "MØ", "Final Song", 235.0, "youtube", "Monetochka", "Final Song", 235.0),
            ("neg_short_artist", "U2", "Beautiful Day", 248.0, "youtube", "Studio2", "Beautiful Day", 248.0),
            // Wrong song by SAME artist + short-title substring + Part/Vol mismatch traps (20)
            ("neg_wrong_song", "Linkin Park", "Numb", 187.0, "youtube", "Linkin Park", "In The End", 216.0),
            ("neg_wrong_song", "Radiohead", "Creep", 238.0, "youtube", "Radiohead", "No Surprises", 229.0),
            ("neg_wrong_song", "Tame Impala", "Loser", 215.0, "youtube", "Tame Impala", "Borderline", 237.0),
            ("neg_wrong_song", "Кино", "Группа крови", 286.0, "youtube", "Кино", "Пачка сигарет", 268.0),
            ("neg_wrong_song", "Скриптонит", "Цепи", 209.0, "youtube", "Скриптонит", "Положение", 278.0),
            ("neg_wrong_song", "Земфира", "Я", 180.0, "youtube", "Земфира", "Моя любовь", 180.0),
            ("neg_wrong_song", "Земфира", "Я", 180.0, "youtube", "Земфира", "Я полюбила вас", 180.0),
            ("neg_wrong_song", "The Weeknd", "XO", 200.0, "youtube", "The Weeknd", "Exotic", 200.0),
            ("neg_wrong_song", "Arctic Monkeys", "505", 253.0, "youtube", "Arctic Monkeys", "Track 15050", 253.0),
            ("neg_wrong_song", "Playboi Carti", "Sky", 193.0, "youtube", "Playboi Carti", "Whisky", 193.0),
            ("neg_wrong_song", "Metallica", "One", 447.0, "youtube", "Metallica", "Someone", 447.0),
            ("neg_wrong_song", "t.A.T.u.", "200", 210.0, "youtube", "t.A.T.u.", "200 по встречной", 210.0),
            ("neg_part_mismatch", "$uicideboy$", "Kill Yourself (Part III)", 142.0, "youtube", "$uicideboy$", "Kill Yourself (Part IV)", 142.0),
            ("neg_part_mismatch", "$uicideboy$", "Kill Yourself Pt. 2", 155.0, "youtube", "$uicideboy$", "Kill Yourself Part 3", 155.0),
            ("neg_part_mismatch", "Daft Punk", "Chronicles Vol. 1", 210.0, "youtube", "Daft Punk", "Chronicles Vol. 2", 210.0),
            ("neg_part_mismatch", "Pink Floyd", "Another Brick in the Wall Part 1", 191.0, "youtube", "Pink Floyd", "Another Brick in the Wall Part 2", 239.0),
            ("neg_wrong_song", "Король и Шут", "Лесник", 191.0, "youtube", "Король и Шут", "Кукла колдуна", 203.0),
            ("neg_wrong_song", "Billie Eilish", "bad guy", 194.0, "youtube", "Billie Eilish", "lovely", 200.0),
            ("neg_wrong_song", "Eminem", "Lose Yourself", 326.0, "youtube", "Eminem", "Without Me", 290.0),
            ("neg_wrong_song", "Travis Scott", "90210", 339.0, "youtube", "Travis Scott", "goosebumps", 243.0),
            // Plain original MUST REJECT strict variants (25)
            ("neg_orig_vs_var", "Juice WRLD", "Hurt Me", 122.0, "soundcloud", "Juice WRLD", "Hurt Me (speed up)", 102.0),
            ("neg_orig_vs_var", "Juice WRLD", "Hurt Me", 122.0, "soundcloud", "Juice WRLD", "Hurt Me (sped up)", 102.0),
            ("neg_orig_vs_var", "Tame Impala", "Loser", 215.0, "soundcloud", "Tame Impala", "Loser (Nightcore)", 180.0),
            ("neg_orig_vs_var", "Tame Impala", "Loser", 215.0, "soundcloud", "Tame Impala", "Loser (1.25x)", 175.0),
            ("neg_orig_vs_var", "Скриптонит", "Цепи", 209.0, "soundcloud", "Скриптонит", "Цепи (ускоренная)", 170.0),
            ("neg_orig_vs_var", "The Weeknd", "Blinding Lights", 200.0, "soundcloud", "The Weeknd", "Blinding Lights (slowed)", 235.0),
            ("neg_orig_vs_var", "The Weeknd", "Blinding Lights", 200.0, "soundcloud", "The Weeknd", "Blinding Lights (slowed + reverb)", 240.0),
            ("neg_orig_vs_var", "Кино", "Группа крови", 286.0, "soundcloud", "Кино", "Группа крови (замедленная)", 330.0),
            ("neg_orig_vs_var", "The Weeknd", "After Hours", 361.0, "soundcloud", "The Weeknd", "After Hours (Reverb)", 370.0),
            ("neg_orig_vs_var", "Lana Del Rey", "Summertime Sadness", 265.0, "youtube", "Lana Del Rey", "Summertime Sadness (Remix)", 215.0),
            ("neg_orig_vs_var", "Скриптонит", "Положение", 278.0, "soundcloud", "Скриптонит", "Положение (Phonk Remix)", 210.0),
            ("neg_orig_vs_var", "Daft Punk", "Get Lucky", 248.0, "soundcloud", "Daft Punk", "Get Lucky (DJ X Bootleg)", 250.0),
            ("neg_orig_vs_var", "Radiohead", "Creep", 238.0, "youtube", "Radiohead", "Creep (Acoustic)", 250.0),
            ("neg_orig_vs_var", "Кино", "Кукушка", 400.0, "youtube", "Кино", "Кукушка (Акустика)", 360.0),
            ("neg_orig_vs_var", "Eminem", "Lose Yourself", 326.0, "youtube", "Eminem", "Lose Yourself (Instrumental)", 326.0),
            ("neg_orig_vs_var", "Баста", "Моя игра", 342.0, "youtube", "Баста", "Моя игра (Минусовка)", 342.0),
            ("neg_orig_vs_var", "Queen", "Bohemian Rhapsody", 355.0, "youtube", "Queen", "Bohemian Rhapsody (Karaoke)", 355.0),
            ("neg_orig_vs_var", "Billie Eilish", "bad guy", 194.0, "youtube", "Billie Eilish", "bad guy (8D Audio)", 194.0),
            ("neg_orig_vs_var", "Playboi Carti", "Sky", 193.0, "soundcloud", "Playboi Carti", "Sky (Bass Boosted)", 193.0),
            ("neg_orig_vs_var", "Linkin Park", "Numb", 187.0, "youtube", "Linkin Park", "Numb (Piano Version)", 190.0),
            ("neg_orig_vs_var", "Arctic Monkeys", "505", 253.0, "youtube", "Arctic Monkeys", "505 (Cover)", 250.0),
            ("neg_orig_vs_var", "Queen", "Bohemian Rhapsody", 355.0, "youtube", "Queen", "Bohemian Rhapsody (Tribute)", 355.0),
            ("neg_orig_vs_var", "Nirvana", "Lithium", 257.0, "youtube", "Nirvana", "Lithium (Originally Performed by Nirvana)", 257.0),
            ("neg_orig_vs_var", "Tame Impala", "Loser", 215.0, "soundcloud", "nc_fan", "Nightcore - Tame Impala - Loser", 180.0),
            ("neg_orig_vs_var", "MACAN", "ASPHALT 8", 136.0, "soundcloud", "MACAN", "ASPHALT 8 (Бассбуст)", 136.0),
            // Live-discovered SoundCloud traps: Unicode math bold, glued CJK+Remix, Play Along, 432 Hz, Mashup
            ("neg_live_trap", "Полматери", "Ярче звёзд", 155.0, "soundcloud", "pea4i", "ярче звезд - полматери (𝘀𝗽𝗲𝗱 𝘂𝗽)", 156.0),
            ("neg_live_trap", "Kendrick Lamar", "HUMBLE.", 177.0, "soundcloud", "福岡の社畜", "Kendrick Lamar - HUMBLE.(福岡の社畜Remix)", 175.0),
            ("neg_live_trap", "Linkin Park", "Numb", 187.0, "soundcloud", "Vitor Freitas", "Numb (linkin Park / Play Along)", 190.0),
            ("neg_live_trap", "Travis Scott", "90210", 339.0, "soundcloud", "xixdemonios", "Travis Scott - 90210 (432 Hz)", 341.0),
            ("neg_live_trap", "A$AP Rocky", "Praise The Lord", 205.0, "soundcloud", "A$AP Rocky, SKEPTA, HOME", "asap rocky ft. skepta - praise the lord x home - resonance", 207.0),
            // Strict variant MUST REJECT plain original & conflicting variants (20)
            ("neg_var_vs_orig", "Juice WRLD", "Hurt Me (speed up)", 102.0, "youtube", "Juice WRLD", "Hurt Me", 122.0),
            ("neg_var_vs_orig", "Juice WRLD", "Hurt Me (speed up)", 102.0, "soundcloud", "Juice WRLD", "Hurt Me (slowed)", 145.0),
            ("neg_var_vs_orig", "Juice WRLD", "Hurt Me (speed up)", 102.0, "soundcloud", "Juice WRLD", "Hurt Me (Remix)", 115.0),
            ("neg_var_vs_orig", "The Weeknd", "Blinding Lights (slowed)", 235.0, "youtube", "The Weeknd", "Blinding Lights", 200.0),
            ("neg_var_vs_orig", "The Weeknd", "Blinding Lights (slowed)", 235.0, "soundcloud", "The Weeknd", "Blinding Lights (speed up)", 165.0),
            ("neg_var_vs_orig", "The Weeknd", "Blinding Lights (slowed + reverb)", 240.0, "youtube", "The Weeknd", "Blinding Lights", 200.0),
            ("neg_var_vs_orig", "The Weeknd", "Blinding Lights (slowed + reverb)", 240.0, "soundcloud", "The Weeknd", "Blinding Lights (Nightcore)", 165.0),
            ("neg_var_vs_orig", "Lana Del Rey", "Summertime Sadness (Remix)", 215.0, "youtube", "Lana Del Rey", "Summertime Sadness", 265.0),
            ("neg_var_vs_orig", "Lana Del Rey", "Summertime Sadness (Remix)", 215.0, "soundcloud", "Lana Del Rey", "Summertime Sadness (Acoustic)", 250.0),
            ("neg_var_vs_orig", "Radiohead", "Creep (Acoustic)", 250.0, "youtube", "Radiohead", "Creep", 238.0),
            ("neg_var_vs_orig", "Radiohead", "Creep (Acoustic)", 250.0, "youtube", "Radiohead", "Creep (Instrumental)", 238.0),
            ("neg_var_vs_orig", "Eminem", "Lose Yourself (Instrumental)", 326.0, "youtube", "Eminem", "Lose Yourself", 326.0),
            ("neg_var_vs_orig", "Eminem", "Lose Yourself (Instrumental)", 326.0, "youtube", "Eminem", "Lose Yourself (Acoustic)", 326.0),
            ("neg_var_vs_orig", "Billie Eilish", "bad guy (8D Audio)", 194.0, "youtube", "Billie Eilish", "bad guy", 194.0),
            ("neg_var_vs_orig", "Billie Eilish", "bad guy (8D Audio)", 194.0, "soundcloud", "Billie Eilish", "bad guy (slowed)", 225.0),
            ("neg_var_vs_orig", "Playboi Carti", "Sky (Bass Boosted)", 193.0, "youtube", "Playboi Carti", "Sky", 193.0),
            ("neg_var_vs_orig", "Playboi Carti", "Sky (Bass Boosted)", 193.0, "soundcloud", "Playboi Carti", "Sky (speed up)", 156.0),
            ("neg_var_vs_orig", "Linkin Park", "Numb (Nightcore)", 150.0, "youtube", "Linkin Park", "Numb", 187.0),
            ("neg_var_vs_orig", "Linkin Park", "Numb (Piano Version)", 190.0, "youtube", "Linkin Park", "Numb", 187.0),
            ("neg_var_vs_orig", "Скриптонит", "Цепи (ускоренная)", 170.0, "youtube", "Скриптонит", "Цепи", 209.0),
            // Duration violations: Go+ 30s snippets & huge length mismatches (10)
            ("neg_go_plus", "The Weeknd", "Blinding Lights", 200.0, "soundcloud", "The Weeknd", "Blinding Lights", 30.0),
            ("neg_go_plus", "Tame Impala", "Loser", 215.0, "soundcloud", "Tame Impala", "Loser", 29.5),
            ("neg_go_plus", "Скриптонит", "Цепи", 209.0, "soundcloud", "Скриптонит", "Цепи", 30.0),
            ("neg_go_plus", "Radiohead", "Creep", 238.0, "soundcloud", "Radiohead", "Creep", 31.0),
            ("neg_go_plus", "Linkin Park", "Numb", 187.0, "soundcloud", "Linkin Park", "Numb", 30.0),
            ("neg_dur_huge", "The Weeknd", "Blinding Lights", 200.0, "youtube", "The Weeknd", "Blinding Lights", 3600.0),
            ("neg_dur_huge", "Tame Impala", "Loser", 215.0, "youtube", "Tame Impala", "Loser", 450.0),
            ("neg_dur_huge", "Radiohead", "Creep", 238.0, "youtube", "Radiohead", "Creep", 500.0),
            ("neg_dur_huge", "Кино", "Группа крови", 286.0, "youtube", "Кино", "Группа крови", 600.0),
            ("neg_dur_huge", "Linkin Park", "Numb", 187.0, "youtube", "Linkin Park", "Numb", 340.0),
        ];
        assert_eq!(negatives.len(), 105);

        let mut neg_failures: Vec<String> = Vec::new();
        for (i, &(cat, wa, wt, wd, src, ca, ct, cd)) in negatives.iter().enumerate() {
            let cand = Track {
                source: src.into(),
                id: format!("neg_{i}"),
                title: ct.into(),
                artist: ca.into(),
                artwork: None,
                duration_sec: cd,
                url: String::new(),
            };
            if let Some(sc) = score(&cand, wt, wa, wd) {
                neg_failures.push(format!(
                    "NEG #{i} [{cat}] want=({wa} — {wt} {wd:.0}s) FALSELY MATCHED cand=([{src}] {ca} — {ct} {cd:.0}s) score={sc}"
                ));
            }
        }

        // Ranking checks: studio original must outrank live; exact slowed must outrank slowed+reverb
        let studio = Track {
            source: "youtube".into(),
            id: "r1".into(),
            title: "Creep".into(),
            artist: "Radiohead".into(),
            artwork: None,
            duration_sec: 238.0,
            url: String::new(),
        };
        let live_cand = Track {
            source: "youtube".into(),
            id: "r2".into(),
            title: "Creep (Live)".into(),
            artist: "Radiohead".into(),
            artwork: None,
            duration_sec: 245.0,
            url: String::new(),
        };
        assert!(
            score(&studio, "Creep", "Radiohead", 238.0).unwrap()
                > score(&live_cand, "Creep", "Radiohead", 238.0).unwrap()
        );
        assert!(
            score(&live_cand, "Creep (Live)", "Radiohead", 245.0).unwrap()
                > score(&studio, "Creep (Live)", "Radiohead", 245.0).unwrap()
        );
        // Official artist upload must strictly outrank random SoundCloud reupload
        let official_wknd = Track {
            source: "youtube".into(),
            id: "r3".into(),
            title: "Blinding Lights".into(),
            artist: "The Weeknd".into(),
            artwork: None,
            duration_sec: 200.0,
            url: String::new(),
        };
        let reupload_wknd = Track {
            source: "soundcloud".into(),
            id: "r4".into(),
            title: "The Weeknd - Blinding Lights (Coopex & EBEN & Tim Moyo)".into(),
            artist: "Amy Porterfield".into(),
            artwork: None,
            duration_sec: 197.0,
            url: String::new(),
        };
        assert!(
            score(&official_wknd, "Blinding Lights", "The Weeknd", 200.0).unwrap()
                > score(&reupload_wknd, "Blinding Lights", "The Weeknd", 200.0).unwrap()
        );

        assert!(
            pos_failures.is_empty() && neg_failures.is_empty(),
            "mass_1000 FAILED: positives {}/1000 ({} failed), negatives {}/{} ({} falsely matched)\nPOS FAILURES (first 40):\n{}\nNEG FAILURES (first 40):\n{}",
            1000 - pos_failures.len(),
            pos_failures.len(),
            negatives.len() - neg_failures.len(),
            negatives.len(),
            neg_failures.len(),
            pos_failures.iter().take(40).cloned().collect::<Vec<_>>().join("\n"),
            neg_failures.iter().take(40).cloned().collect::<Vec<_>>().join("\n"),
        );
    }
}

#[cfg(test)]
mod live {
    /// Network: cargo test --lib import::live -- --ignored --nocapture
    #[test]
    #[ignore]
    fn fetch_and_match() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        for link in [
            "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M",
            "https://music.youtube.com/playlist?list=PLn9gKKHdePkjbIXppVtZJ6RpRQNQaa6Zc",
            "https://soundcloud.com/fallinginreverseofficial/sets/popular-monster-3",
            "https://music.yandex.ru/users/music-blog/playlists/2131",
            "https://music.yandex.ru/playlists/b0a55e85-65c6-ce15-1478-6c693d6c525c",
        ] {
            match rt.block_on(super::import_fetch(link.into())) {
                Ok(l) => {
                    println!("{} | {} | {} items | first: {:?}", l.service, l.name, l.items.len(), l.items.first().map(|i| (&i.artist, &i.title, i.track.is_some())));
                    if l.service != "youtube" {
                        for it in l.items.iter().filter(|i| i.track.is_none()).take(4) {
                            let m = rt.block_on(super::import_match(it.title.clone(), it.artist.clone(), it.duration_sec));
                            println!("   match {} — {} → {:?}", it.artist, it.title, m.map(|t| format!("{} — {} ({})", t.artist, t.title, t.source)));
                        }
                    }
                }
                Err(e) => println!("ERR {link}: {e}"),
            }
        }
    }
}

#[cfg(test)]
mod job_live {
    /// Network: cargo test --lib import::job_live -- --ignored --nocapture
    #[test]
    #[ignore]
    fn background_job() {
        let dir = std::env::temp_dir().join(format!("poly-import-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        super::super::library::init_library(dir.to_string_lossy().into()).unwrap();
        let list = super::RT.block_on(super::import_fetch("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M".into())).unwrap();
        super::import_start(list, String::new(), false).unwrap();
        loop {
            std::thread::sleep(std::time::Duration::from_secs(2));
            let j = super::import_status().unwrap();
            println!("{}/{} found {} not {} failed {} waiting {}", j.done, j.total, j.found, j.not_found.len(), j.failed.len(), j.waiting);
            if !j.running {
                let pl = super::super::library::playlists().unwrap();
                println!("playlist {:?}: {} tracks", j.name, pl.iter().find(|p| p.id == j.playlist_id).map_or(0, |p| p.tracks.len()));
                break;
            }
        }
    }
}

#[cfg(test)]
mod live_match {
    /// `cargo test --lib live_match -- --ignored --nocapture`: a real song is found and
    /// the chosen copy's stream resolves (hits YouTube / SoundCloud).
    #[test]
    #[ignore]
    fn finds_a_copy_that_plays() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let t = super::match_once("Bohemian Rhapsody", "Queen", 355.0).await.expect("services answer").expect("found");
            println!("picked {} {} — {} / {}", t.source, t.id, t.artist, t.title);
            assert!(super::plays(&t).await, "the picked copy must play");
        });
    }

    #[test]
    #[ignore]
    fn vk_live_end_to_end() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        // 1. Public VK playlist
        let pl = rt.block_on(super::import_fetch("https://vk.com/music/playlist/-147845620_5".into())).expect("VK playlist fetch");
        println!("VK PLAYLIST: service={} name={:?} items={}", pl.service, pl.name, pl.items.len());
        assert_eq!(pl.service, "vk");
        assert!(pl.items.len() >= 20, "expected >= 20 tracks, got {}", pl.items.len());
        for it in pl.items.iter().take(3) {
            println!("  track: {} — {} ({:.0}s)", it.artist, it.title, it.duration_sec);
            assert!(!it.title.contains("&amp;"), "HTML entity leaked: {}", it.title);
        }

        // 2. Match 3 tracks from the fetched VK playlist via import_match
        let mut matched = 0usize;
        for it in pl.items.iter().take(4) {
            let m = rt.block_on(super::import_match(it.title.clone(), it.artist.clone(), it.duration_sec));
            println!("  MATCH {} — {} => {:?}", it.artist, it.title, m.as_ref().map(|t| format!("{} — {} [{}]", t.artist, t.title, t.source)));
            if m.is_some() {
                matched += 1;
            }
        }
        assert!(matched >= 2, "expected at least 2/4 VK tracks to match, got {matched}");

        // 3. Public VK audios (playlist_id = -1) with LIMIT cap
        let aud = rt.block_on(super::import_fetch("vk.com/audios-147845620".into())).expect("VK audios fetch");
        println!("VK AUDIOS: service={} name={:?} items={}", aud.service, aud.name, aud.items.len());
        assert_eq!(aud.service, "vk");
        assert_eq!(aud.items.len(), super::LIMIT);

        // 4. Private VK audios gives clear Russian privacy error
        let priv_err = rt.block_on(super::import_fetch("https://vk.com/audios1".into())).unwrap_err();
        println!("VK PRIVATE ERR: {priv_err}");
        assert!(priv_err.to_string().contains("приватности VK"));

        // 5. Text tracklist import
        let txt = rt.block_on(super::import_fetch("1. Джизус — Моё одиночество\n2. Queen - Bohemian Rhapsody".into())).expect("text list");
        println!("TEXT LIST: service={} items={}", txt.service, txt.items.len());
        assert_eq!(txt.service, "text");
        assert_eq!(txt.items.len(), 2);
    }

    #[test]
    #[ignore]
    fn apple_music_live_smoke() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let pl = rt
            .block_on(super::import_fetch(
                "https://music.apple.com/us/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb".into(),
            ))
            .expect("Apple Music playlist fetch");
        println!("APPLE PLAYLIST: service={} name={:?} items={}", pl.service, pl.name, pl.items.len());
        assert_eq!(pl.service, "apple");
        assert!(!pl.name.is_empty());
        assert!(pl.items.len() >= 20, "expected >= 20 tracks, got {}", pl.items.len());
        for it in pl.items.iter().take(3) {
            println!("  pl track: {} — {} ({:.1}s)", it.artist, it.title, it.duration_sec);
            assert!(!it.artist.is_empty());
            assert!(!it.title.is_empty());
        }

        let alb = rt
            .block_on(super::import_fetch(
                "https://music.apple.com/us/album/after-hours/1499378108".into(),
            ))
            .expect("Apple Music album fetch");
        println!("APPLE ALBUM: service={} name={:?} items={}", alb.service, alb.name, alb.items.len());
        assert_eq!(alb.service, "apple");
        assert_eq!(alb.items.len(), 14);

        let alb_song = rt
            .block_on(super::import_fetch(
                "https://music.apple.com/us/album/after-hours/1499378108?i=1499378607".into(),
            ))
            .expect("Apple Music album?i= song fetch");
        println!("APPLE ALBUM?i=: service={} name={:?} items={}", alb_song.service, alb_song.name, alb_song.items.len());
        assert_eq!(alb_song.service, "apple");
        assert_eq!(alb_song.items.len(), 1);
        assert_eq!(alb_song.items[0].title, "Blinding Lights");

        let song = rt
            .block_on(super::import_fetch(
                "https://music.apple.com/us/song/blinding-lights/1499378607".into(),
            ))
            .expect("Apple Music song fetch");
        println!("APPLE SONG: service={} name={:?} items={}", song.service, song.name, song.items.len());
        assert_eq!(song.service, "apple");
        assert_eq!(song.items.len(), 1);
        assert_eq!(song.items[0].title, "Blinding Lights");
        assert_eq!(song.items[0].artist, "The Weeknd");
    }

    /// Network stress test:
    /// `cargo test --manifest-path P:\flutter_app\rust\Cargo.toml --lib live_transfer_50_tracks -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn live_transfer_50_tracks() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let tracks: &[(&str, &str, f64)] = &[
            ("Tame Impala", "Loser", 223.0),
            ("$uicideboy$", "Antarctica", 112.0),
            ("Måneskin", "Beggin'", 211.0),
            ("Beyoncé", "Halo", 261.0),
            ("t.A.T.u.", "All The Things She Said", 214.0),
            ("Скриптонит", "Цепи", 209.0),
            ("OG Buda", "Пассивка", 148.0),
            ("Juice WRLD", "Hurt Me (speed up)", 102.0),
            ("Кино", "Группа крови", 286.0),
            ("Radiohead", "Creep", 238.0),
            ("Arctic Monkeys", "505", 253.0),
            ("Три дня дождя", "Демоны", 174.0),
            ("ЛСП", "Тело", 234.0),
            ("Пошлая Молли", "Нон стоп", 164.0),
            ("zhanulka", "не я", 145.0),
            ("PHARAOH", "Дико, например", 165.0),
            ("Miyagi & Эндшпиль", "I Got Love", 276.0),
            ("MORGENSHTERN", "Cadillac", 177.0),
            ("Оксимирон", "Город под подошвой", 246.0),
            ("Элджей", "Розовое вино", 246.0),
            ("Макс Корж", "Малиновый закат", 232.0),
            ("Баста", "Сансара", 322.0),
            ("Король и Шут", "Лесник", 191.0),
            ("Нервы", "Кофе мой друг", 201.0),
            ("Монеточка", "Каждый раз", 208.0),
            ("Земфира", "Хочешь?", 197.0),
            ("Платина", "Санта Клаус", 144.0),
            ("Кишлак", "Я уёбываю в джаз", 198.0),
            ("DEAD BLONDE", "Мальчик на девятке", 193.0),
            ("MACAN", "ASPHALT 8", 136.0),
            ("Молчат Дома", "Судно", 141.0),
            ("Сплин", "Выхода нет", 225.0),
            ("Хаски", "Панелька", 221.0),
            ("Каспийский Груз", "Табор уходит в небо", 248.0),
            ("Полматери", "Ярче звёзд", 155.0),
            ("A$AP Rocky", "Praise The Lord", 205.0),
            ("P!nk", "Try", 247.0),
            ("MØ", "Final Song", 235.0),
            ("Motörhead", "Ace of Spades", 169.0),
            ("Sigur Rós", "Hoppípolla", 268.0),
            ("Röyksopp", "What Else Is There?", 317.0),
            ("30 Seconds to Mars", "The Kill", 231.0),
            ("Twenty One Pilots", "Stressed Out", 202.0),
            ("Linkin Park", "Numb", 187.0),
            ("Daft Punk", "Instant Crush", 337.0),
            ("The Weeknd", "Blinding Lights", 200.0),
            ("Nirvana", "Lithium", 257.0),
            ("Travis Scott", "90210", 339.0),
            ("Playboi Carti", "Sky", 193.0),
            ("Kendrick Lamar", "HUMBLE.", 177.0),
        ];
        assert_eq!(tracks.len(), 50);

        rt.block_on(async {
            super::reset_yt_circuit();
            let t_all = std::time::Instant::now();
            let mut found_cnt = 0usize;
            let mut yt_cnt = 0usize;
            let mut sc_cnt = 0usize;
            let mut bc_cnt = 0usize;
            let mut net_errs = 0usize;
            let mut misses: Vec<String> = Vec::new();

            for (idx, &(artist, title, dur)) in tracks.iter().enumerate() {
                let t0 = std::time::Instant::now();
                match super::match_once(title, artist, dur).await {
                    Ok(Some(t)) => {
                        found_cnt += 1;
                        match t.source.as_str() {
                            "youtube" => yt_cnt += 1,
                            "soundcloud" => sc_cnt += 1,
                            "bandcamp" => bc_cnt += 1,
                            _ => {}
                        }
                        println!(
                            "MATCH [{:02}/50] OK   [{:10}] ({:4}ms) {} — {} => {} — {} ({:.0}s)",
                            idx + 1,
                            t.source,
                            t0.elapsed().as_millis(),
                            artist,
                            title,
                            t.artist,
                            t.title,
                            t.duration_sec
                        );
                    }
                    Ok(None) => {
                        println!(
                            "MATCH [{:02}/50] MISS ({:4}ms) {} — {} ({:.0}s) | queries={:?}",
                            idx + 1,
                            t0.elapsed().as_millis(),
                            artist,
                            title,
                            dur,
                            super::build_search_queries(title, artist)
                        );
                        // Diagnostic dump on miss so we see WHY YT/SC returned candidates that score() rejected!
                        let q0 = super::build_search_queries(title, artist)
                            .into_iter()
                            .next()
                            .unwrap_or_default();
                        for src in ["youtube", "soundcloud"] {
                            match super::search_source(&q0, src).await {
                                Ok(list) => {
                                    println!("   DIAG {src}({q0:?}) => {} hits:", list.len());
                                    for c in list.iter().take(5) {
                                        let sc = super::score(c, title, artist, dur);
                                        println!(
                                            "      - {} — {} ({:.0}s) score={sc:?}",
                                            c.artist, c.title, c.duration_sec
                                        );
                                    }
                                }
                                Err(e) => println!("   DIAG {src}({q0:?}) ERR: {e}"),
                            }
                        }
                        misses.push(format!("{artist} — {title} (MISS)"));
                    }
                    Err(e) => {
                        net_errs += 1;
                        println!(
                            "MATCH [{:02}/50] ERR  ({:4}ms) {} — {} -> {e}",
                            idx + 1,
                            t0.elapsed().as_millis(),
                            artist,
                            title
                        );
                        misses.push(format!("{artist} — {title} (ERR: {e})"));
                    }
                }
            }

            println!(
                "=== TRANSFER SUMMARY: {found_cnt}/50 matched (YT={yt_cnt}, SC={sc_cnt}, BC={bc_cnt}, net_errs={net_errs}) in {:.1}s ===",
                t_all.elapsed().as_secs_f64()
            );
            assert_eq!(
                found_cnt, 50,
                "only {found_cnt}/50 matched! Misses:\n{}",
                misses.join("\n")
            );
        });
    }
}

#[cfg(test)]
mod security_unit_tests {
    use super::*;

    #[test]
    fn first_url_handles_expanding_unicode_without_panic() {
        // 'İ' (U+0130) expands from 2 bytes to 3 bytes under `.to_lowercase()`,
        // which used to panic with out-of-bounds / non-char-boundary slice.
        let s = "İİİİİİİİİİ vk.com/music/playlist/1_2";
        assert_eq!(
            first_url(s).as_deref(),
            Some("https://vk.com/music/playlist/1_2")
        );
        // Also test duplicate-prefix truncation with 'İ' inside the URL tail.
        let dup = "VK.COM/music/İİİİvk.com/dup";
        assert_eq!(
            first_url(dup).as_deref(),
            Some("https://VK.COM/music/İİİİ")
        );
        // Cyrillic shifted boundary test.
        let cyr = "İstanbul привет vk.com/audios123";
        assert_eq!(first_url(cyr).as_deref(), Some("https://vk.com/audios123"));
    }

    #[test]
    fn redirect_hop_validators_block_ssrf_hosts_and_ports() {
        assert!(validate_redirect_hop("https://vk.cc/abc", is_vk_redirect_host, "bad").is_ok());
        assert!(validate_redirect_hop("https://vk.com/music/playlist/1_2", is_vk_redirect_host, "bad").is_ok());
        assert!(validate_redirect_hop("https://m.vk.ru/audios1", is_vk_redirect_host, "bad").is_ok());
        for bad in [
            "http://vk.cc/abc",
            "https://vk.cc:8443/abc",
            "https://127.0.0.1/admin",
            "https://169.254.169.254/latest/meta-data",
            "https://evil.example/vk.com",
            "https://vk.com@127.0.0.1/x",
        ] {
            assert!(
                validate_redirect_hop(bad, is_vk_redirect_host, "bad").is_err(),
                "expected VK redirect hop {bad:?} to be rejected"
            );
        }

        assert!(validate_redirect_hop("https://spotify.link/abc", is_spotify_redirect_host, "bad").is_ok());
        assert!(validate_redirect_hop("https://spoti.fi/xyz", is_spotify_redirect_host, "bad").is_ok());
        assert!(validate_redirect_hop("https://open.spotify.com/playlist/123", is_spotify_redirect_host, "bad").is_ok());
        for bad in [
            "http://open.spotify.com/playlist/123",
            "https://open.spotify.com:443/playlist/123",
            "https://127.0.0.1:8080/internal",
            "https://evil.spotify.com.attacker.test/x",
        ] {
            assert!(
                validate_redirect_hop(bad, is_spotify_redirect_host, "bad").is_err(),
                "expected Spotify redirect hop {bad:?} to be rejected"
            );
        }
    }

    #[test]
    fn id_ok_rejects_dot_traversal() {
        assert!(id_ok("PL123_abc-def.1"));
        assert!(!id_ok("."));
        assert!(!id_ok(".."));
        assert!(!id_ok("foo..bar"));
    }

    #[test]
    fn import_fetch_detects_exportify_csv_before_first_url() {
        // Real Exportify CSV with `https://open.spotify.com/track/...` and `spotify:track:...`
        // URLs inside cells: previously `first_url` hijacked the entire CSV as one URL!
        let csv = concat!(
            "Track URI,Track Name,Artist Name(s),Album Name,Duration (ms)\n",
            "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT,Never Gonna Give You Up,Rick Astley,Whenever You Need Somebody,213573\n",
            "spotify:track:7qiZfU4dY1lWllzX7mPBI3,Shape of You,Ed Sheeran,Divide,233713\n",
        );
        // Sanity check: first_url WOULD have grabbed a URL if called first.
        assert!(first_url(csv).is_some());

        let parsed = RT.block_on(import_fetch(csv.to_string())).expect("CSV parsed without network");
        assert_eq!(parsed.service, "spotify");
        assert_eq!(parsed.items.len(), 2);
        assert_eq!(parsed.items[0].title, "Never Gonna Give You Up");
        assert_eq!(parsed.items[0].artist, "Rick Astley");
        assert_eq!(parsed.items[0].track.as_ref().map(|t| t.id.as_str()), Some("4cOdK2wGLETKBW3PvgPWqT"));
        assert_eq!(parsed.items[1].title, "Shape of You");
        assert_eq!(parsed.items[1].track.as_ref().map(|t| t.id.as_str()), Some("7qiZfU4dY1lWllzX7mPBI3"));
    }

    #[test]
    fn redirect_resolution_supports_www_relative_location_and_safe_https_upgrade() {
        // Relative Location resolved via Url::join.
        assert_eq!(
            resolve_redirect_location(
                "https://spotify.link/abc",
                "/playlist/12345",
                is_spotify_redirect_host,
                "bad"
            )
            .unwrap(),
            "https://spotify.link/playlist/12345"
        );
        // Safe http:// -> https:// upgrade with www.* hosts.
        assert_eq!(
            resolve_redirect_location(
                "https://vk.cc/abc",
                "http://www.vk.com/music/playlist/1_2",
                is_vk_redirect_host,
                "bad"
            )
            .unwrap(),
            "https://www.vk.com/music/playlist/1_2"
        );
        assert_eq!(
            resolve_redirect_location(
                "https://on.soundcloud.com/abc",
                "http://www.soundcloud.com/artist/sets/mix",
                is_soundcloud_redirect_host,
                "bad"
            )
            .unwrap(),
            "https://www.soundcloud.com/artist/sets/mix"
        );
        assert!(resolve_redirect_location(
            "https://spotify.link/abc",
            "https://spotify.onelink.me/foo/bar",
            is_spotify_redirect_host,
            "bad"
        )
        .is_ok());
        // Unsafe hops rejected: non-default port, disallowed host, javascript scheme, userinfo.
        for bad in [
            "http://www.vk.com:8080/music/playlist/1_2",
            "https://evil.example/vk.com",
            "http://127.0.0.1/admin",
            "javascript:alert(1)",
            "https://user@vk.com/music/playlist/1_2",
        ] {
            assert!(
                resolve_redirect_location("https://vk.cc/abc", bad, is_vk_redirect_host, "bad").is_err(),
                "expected redirect {bad:?} to be rejected"
            );
        }
    }

    #[test]
    fn duration_parsers_reject_non_finite_and_filter_out_skip_works() {
        let huge = format!("PT{}S", "9".repeat(400));
        assert_eq!(parse_iso8601_duration(&huge), 0.0);
        assert_eq!(parse_iso8601_duration("PT1e309S"), 0.0);
        assert_eq!(parse_iso8601_duration("PT3M42S"), 222.0);

        let huge_og = format!(
            r#"<meta property="og:title" content="Song by Artist on Apple Music"><meta property="og:description" content="Duration {}:00">"#,
            "9".repeat(400)
        );
        let (_, item) = parse_apple_og_meta(&huge_og).unwrap();
        assert_eq!(item.duration_sec, 0.0);

        let tracks = vec![
            Track {
                source: "youtube".into(),
                id: "skip_me".into(),
                title: "Song".into(),
                artist: "Artist".into(),
                artwork: None,
                duration_sec: 180.0,
                url: String::new(),
            },
            Track {
                source: "soundcloud".into(),
                id: "keep_me".into(),
                title: "Song".into(),
                artist: "Artist".into(),
                artwork: None,
                duration_sec: 180.0,
                url: String::new(),
            },
        ];
        let filtered = filter_out_skip(tracks, Some(("youtube", "skip_me")));
        assert_eq!(filtered.len(), 1);
        assert_eq!(filtered[0].id, "keep_me");
    }

    #[test]
    fn client_spotify_gql_local_tracks_symbolic_and_anti_fp_guards() {
        let mk = |src: &str, artist: &str, title: &str, dur: f64| Track {
            source: src.into(),
            id: format!("t_{}", title.len()),
            title: title.into(),
            artist: artist.into(),
            artwork: None,
            duration_sec: dur,
            url: String::new(),
        };

        // Pathfinder GraphQL page with >100 totalCount, Track, Episode (skipped), and LocalTrack URI decoding
        let gql = json!({
            "data": {
                "playlistV2": {
                    "__typename": "Playlist",
                    "name": "Big 792 Playlist",
                    "content": {
                        "totalCount": 792,
                        "items": [
                            {
                                "itemV2": {
                                    "data": {
                                        "__typename": "Track",
                                        "uri": "spotify:track:190jyVPHYjAqEaOGmMzdyk",
                                        "name": "Beauty And A Beat",
                                        "trackDuration": { "totalMilliseconds": 227986 },
                                        "artists": { "items": [{ "profile": { "name": "Justin Bieber" } }] },
                                        "albumOfTrack": { "name": "Believe", "coverArt": { "sources": [{ "width": 640, "url": "https://i.scdn.co/image/big" }] } }
                                    }
                                }
                            },
                            {
                                "itemV2": { "data": { "__typename": "Episode", "uri": "spotify:episode:123", "name": "Podcast" } }
                            },
                            {
                                "itemV2": {
                                    "data": {
                                        "__typename": "LocalTrack",
                                        "uri": "spotify:local:MakenCat:MiSide+Soundtrack:Ambient+-+LoopRoom:88",
                                        "name": "Ambient - LoopRoom",
                                        "artistName": "MakenCat",
                                        "albumName": "MiSide Soundtrack"
                                    }
                                }
                            },
                            {
                                "itemV2": {
                                    "data": {
                                        "__typename": "LocalTrack",
                                        "uri": "spotify:local:::requiem_for_you_-_my_heart_starts_with_you_KLICKAUD:123"
                                    }
                                }
                            }
                        ]
                    }
                }
            }
        });
        let (name, total, raw_len, items) = parse_spotify_gql_playlist_page(&gql).expect("gql parsed");
        assert_eq!(name.as_deref(), Some("Big 792 Playlist"));
        assert_eq!(total, 792);
        assert_eq!(raw_len, 4);
        assert_eq!(items.len(), 3);
        assert_eq!(items[1].artist, "MakenCat (MiSide Soundtrack)");
        assert_eq!(items[1].title, "Ambient - LoopRoom");
        assert!((items[1].duration_sec - 88.0).abs() < 0.01);
        assert_eq!(items[2].artist, "requiem for you");
        assert_eq!(items[2].title, "my heart starts with you");
        assert!((items[2].duration_sec - 123.0).abs() < 0.01);

        // Positive rescues
        assert!(score(&mk("youtube", "xXAniBeatMusicXx", "Miside OST - Ambient - LoopRoom", 89.0), &items[1].title, &items[1].artist, 88.0).is_some());
        assert!(score(&mk("youtube", "HentaiXtreme, Rory in early 20s", "^_^", 217.0), "^_^", "HentaiXtreme, Rory in early 20s", 217.2).is_some());
        assert!(score(&mk("soundcloud", "*4", "frᐸ3nd - maple", 127.7), "fr<3nd", "Maple", 127.6).is_some());
        assert!(score(&mk("soundcloud", "may", "bouquet ˚˖𓍢ִ໋❀", 120.0), "bouquet", "may", 120.0).is_some());
        assert!(score(&mk("soundcloud", "fuse", "୧୨ Different ୧୨ (ノ= ⩊ = )ノ : ☆Prod Fuse☆", 67.3), "Diffrent", "fuse", 67.2).is_some());
        assert!(score(&mk("soundcloud", "Gomi ⍣ ೋ #✰Hope #✰Youcandoit", "私たちは手をつないで一緒に死んでいきます・❥・", 62.9), "私たちは手をつないで一緒に死んでいきます・❥・", "Gomi", 62.8).is_some());
        assert!(score(&mk("soundcloud", "requiem for you", "jisatsu girl (自殺) (cover)", 184.1), "jisatsu girl (自殺)", "requiem for you", 184.0).is_some());
        assert!(score(&mk("soundcloud", "катаоми", "он пробил + хироши, эликсир", 100.7), "он пробил", "", 100.0).is_some());
        assert!(score(&mk("soundcloud", "whoisnewell", "сыро, холодно + QWY1NX (p/ neverforever)", 141.2), "сыро холодно QWY1NX p neverforever", "", 141.0).is_some());
        assert!(score(&mk("soundcloud", "FPVbet", "ondabet– PSP COH", 111.5), "PSP COH", "ondawsflp", 111.4).is_some());
        assert_eq!(has_archive_alias_suffix("requiem reuploads").as_deref(), Some("requiem"));
        assert!(score(&mk("youtube", "Audrey Garner", "requiem for you - pathetic", 263.0), "pathetic", "requiem archive", 261.9).is_some());
        assert!(score(&mk("youtube", "GRAVEWAVE LYRICS", "REQUIEM FOR YOU - MY HEART WON'T BEAT | SUB ESPAÑOL & LYRICS", 154.0), "my heart won't beat", "requiem archive", 153.6).is_some());

        // Anti-false-positive guards
        assert!(score(&mk("soundcloud", "requiem for you", "skinwalker", 120.0), "skin", "requiem for you", 120.0).is_none());
        assert!(score(&mk("soundcloud", "requiem for you", "homesick", 64.0), "sick", "requiem for you", 63.5).is_none());
        assert!(score(&mk("soundcloud", "Skittles Requiem", "Pathetic (Ellis Ross theme)", 252.0), "pathetic", "requiem archive", 261.9).is_none());
        assert!(score(&mk("soundcloud", "cl0ud9", "Sunset Skye - [Prod. ranonbeats & skeletal]", 121.8), "sunset", "skeletal", 91.4).is_none());
        assert!(score(&mk("soundcloud", "Empty", "pupsies - Misery. (BEST PART LOOPED + SPED UP)", 133.0), "misery. - sped up", "pupsies", 152.6).is_none());
        assert!(score(&mk("soundcloud", "БогиСмертиЛюбятЯблоки", "он пробил пердаки", 99.8), "он пробил", "", 100.0).is_none());
        assert!(score(&mk("youtube", "infobells", "Just Me Nursery Rhymes for Children (Learn body parts)", 133.0), "just for me", "", 129.0).is_none());
        assert!(score(&mk("soundcloud", "Pseudoname", "I Waited All of Valentines Day, You Never Came - Sayako (Cover)", 124.6), "I Waited All Of Valentines Day, You Never Came", "Sayako", 124.5).is_none());
    }

    #[test]
    fn apple_amp_next_url_blocks_ssrf_and_traversal() {
        assert_eq!(
            safe_amp_next_url("/v1/catalog/us/playlists/pl.123/tracks?offset=100").as_deref(),
            Some("https://amp-api.music.apple.com/v1/catalog/us/playlists/pl.123/tracks?offset=100")
        );
        assert_eq!(
            safe_amp_next_url("https://amp-api.music.apple.com/v1/catalog/us/albums/123/tracks").as_deref(),
            Some("https://amp-api.music.apple.com/v1/catalog/us/albums/123/tracks")
        );
        for bad in [
            "https://evil.example/v1/catalog/us/tracks",
            "http://amp-api.music.apple.com/v1/catalog/us/tracks",
            "https://amp-api.music.apple.com:8443/v1/catalog/us/tracks",
            "https://user@amp-api.music.apple.com/v1/catalog/us/tracks",
            "/v1/../admin/secret",
            "/v1/%2e%2e/admin",
            "//evil.example/v1/tracks",
            "/v2/catalog/us/tracks",
            "/v1/catalog/us/tracks\r\nX-Injected: 1",
        ] {
            assert!(safe_amp_next_url(bad).is_none(), "must reject {bad}");
        }
    }
}
