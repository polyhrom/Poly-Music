//! Moving in from other services: a link to a playlist / album / likes on YouTube
//! (Music), SoundCloud, Spotify, Apple Music, VK Music or Yandex Music → its name and tracks.
//!
//! YouTube and SoundCloud tracks are playable as they are. Spotify, Apple Music, VK
//! and Yandex only give "artist — title" lists; the app then matches each line with
//! [`import_match`] (YouTube Music first, SoundCloud second) and shows progress.
//!
//! Links come from users, so only fixed API hosts of the services are requested and
//! only ids parsed from the link go into those requests.

use std::collections::HashSet;
use std::sync::atomic::{AtomicU32, Ordering as AtomicOrdering};
use std::sync::{LazyLock, Mutex as StdMutex};
use std::time::{Duration, Instant};

use serde_json::Value;

use super::core::{https_host, host_is, to_track, on_local, Track, RT};

const LIMIT: usize = 1000;

static IMPORT_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(15))
        .build()
        .expect("import http client")
});

static NO_REDIRECT_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(12))
        .build()
        .expect("no-redirect http client")
});

/// Lightweight per-run circuit breaker: if YouTube Music is blocked/throttled
/// on the user's network (e.g. Russia without VPN/Zapret), switch straight to
/// SoundCloud instead of hanging 10-36s on every single track.
static YT_CONSEC_FAILS: AtomicU32 = AtomicU32::new(0);
static YT_SKIP_UNTIL: LazyLock<StdMutex<Option<Instant>>> = LazyLock::new(|| StdMutex::new(None));

fn reset_yt_circuit() {
    YT_CONSEC_FAILS.store(0, AtomicOrdering::Relaxed);
    *YT_SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) = None;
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
    if fails >= 2 {
        *YT_SKIP_UNTIL.lock().unwrap_or_else(|p| p.into_inner()) =
            Some(Instant::now() + Duration::from_secs(90));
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
    let lower = cleaned.to_lowercase();
    for prefix in [
        "vk.com/",
        "m.vk.com/",
        "vk.ru/",
        "m.vk.ru/",
        "music.vk.com/",
        "vk.cc/",
        "music.yandex.ru/",
        "music.yandex.com/",
        "music.yandex.by/",
        "music.yandex.kz/",
        "open.spotify.com/",
        "music.apple.com/",
        "geo.music.apple.com/",
        "embed.music.apple.com/",
        "itunes.apple.com/",
        "music.youtube.com/",
        "youtube.com/",
        "youtu.be/",
        "soundcloud.com/",
    ] {
        if let Some(i) = lower.find(prefix) {
            if i == 0 || cleaned[..i].chars().last().is_some_and(|c| c.is_whitespace() || matches!(c, '(' | '[' | '"' | '\'' | '«')) {
                let raw: String = cleaned[i..].chars().take_while(|c| !c.is_whitespace()).collect();
                let mut url = trim_url_token(raw);
                let url_lower = url.to_lowercase();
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
    !s.is_empty() && s.len() <= 100 && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.')
}

/// Reads a playlist (or album / likes) from a link, or parses a plain-text
/// tracklist ("Artist — Title" per line).
pub async fn import_fetch(link: String) -> anyhow::Result<ImportList> {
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
            https_host(&canonical).is_some_and(|h| h == "soundcloud.com" || h == "m.soundcloud.com"),
            "Не получилось открыть ссылку SoundCloud"
        );
        let canonical = canonical.replacen("://m.soundcloud.com", "://soundcloud.com", 1);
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
    if host == "open.spotify.com"
        || host == "play.spotify.com"
        || host == "spotify.link"
        || host == "spoti.fi"
        || host == "spotify.app.link"
    {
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

/// One redirect hop of a short link, without fetching the target page.
async fn follow_redirect(url: &str) -> anyhow::Result<String> {
    let r = NO_REDIRECT_HTTP.get(url).send().await?;
    Ok(r.headers().get("location").and_then(|v| v.to_str().ok()).unwrap_or("").split('?').next().unwrap_or("").to_string())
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
    let mut cur = url.to_string();
    for _ in 0..4 {
        let host = https_host(&cur).unwrap_or_default();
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
        if loc.starts_with("https://") || loc.starts_with("http://") {
            cur = loc.replacen("http://", "https://", 1);
        } else {
            break;
        }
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

fn parse_spotify_entity(entity: &Value) -> anyhow::Result<ImportList> {
    let name = entity
        .get("name")
        .or_else(|| entity.get("title"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("Spotify")
        .to_string();
    let items: Vec<ImportItem> = match entity.get("trackList").and_then(Value::as_array) {
        Some(list) => list
            .iter()
            .filter_map(|t| {
                let raw_title = t
                    .get("title")
                    .or_else(|| t.get("name"))
                    .and_then(Value::as_str)?
                    .trim();
                if raw_title.is_empty() {
                    return None;
                }
                let title = match t
                    .get("version")
                    .or_else(|| t.get("contentVersion"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                {
                    Some(ver) => append_version_if_missing(raw_title, ver),
                    None => raw_title.to_string(),
                };
                let artist = t
                    .get("subtitle")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .or_else(|| {
                        t.get("artists").and_then(Value::as_array).map(|arr| {
                            arr.iter()
                                .filter_map(|a| a.get("name").and_then(Value::as_str))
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
                Some(ImportItem { title, artist, duration_sec, track: None })
            })
            .collect(),
        None => vec![ImportItem {
            title: match entity
                .get("version")
                .or_else(|| entity.get("contentVersion"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|v| !v.is_empty())
            {
                Some(ver) => append_version_if_missing(&name, ver),
                None => name.clone(),
            },
            artist: entity
                .get("artists")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|a| a.get("name").and_then(Value::as_str))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .filter(|s| !s.is_empty())
                .or_else(|| entity.get("subtitle").and_then(Value::as_str).map(str::to_string))
                .unwrap_or_default(),
            duration_sec: entity
                .get("duration")
                .or_else(|| entity.get("duration_ms"))
                .and_then(Value::as_f64)
                .unwrap_or(0.0)
                / 1000.0,
            track: None,
        }],
    };
    anyhow::ensure!(!items.is_empty(), "В плейлисте нет доступных треков");
    Ok(ImportList { service: "spotify".into(), name, items })
}

/// Spotify without an API key: the public embed page carries the list as JSON.
async fn spotify(kind: String, id: String) -> anyhow::Result<ImportList> {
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
        let resp = match super::core::http()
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
        let html = match resp.text().await {
            Ok(t) => t,
            Err(e) => {
                last_err = Some(e.into());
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
        duration_sec: t.get("durationMs").and_then(Value::as_f64).unwrap_or(0.0) / 1000.0,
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
        let mut req = IMPORT_HTTP
            .get(&api)
            .header(reqwest::header::USER_AGENT, *ua)
            .header(reqwest::header::ACCEPT, "application/json")
            .header(reqwest::header::ACCEPT_LANGUAGE, "ru-RU,ru;q=0.9");
        if let Some(cli) = ym_client {
            req = req.header("X-Yandex-Music-Client", *cli);
        }
        match req.send().await {
            Ok(resp) => match resp.text().await {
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
                Err(e) => last_err = Some(e.into()),
            },
            Err(e) => last_err = Some(e.into()),
        }
    }

    // Legacy web handler fallback for `users/<owner>/playlists/<kind>` when API hits captcha.
    if json.get("result").is_none() {
        if let Some((owner, kind)) = legacy_owner_kind {
            let web_url = format!("https://music.yandex.ru/handlers/playlist.jsx?owner={owner}&kinds={kind}");
            if let Ok(resp) = IMPORT_HTTP
                .get(&web_url)
                .header(reqwest::header::USER_AGENT, "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36")
                .header(reqwest::header::REFERER, "https://music.yandex.ru/")
                .header("X-Retpath-Y", "https://music.yandex.ru/")
                .send()
                .await
            {
                if let Ok(body) = resp.text().await {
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
    matches!(host, "vk.com" | "m.vk.com" | "vk.ru" | "m.vk.ru" | "music.vk.com")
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

async fn follow_vk_redirects(url: &str) -> anyhow::Result<String> {
    let mut cur = url.to_string();
    for _ in 0..4 {
        let host = https_host(&cur).unwrap_or_default();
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
        if loc.starts_with("https://") || loc.starts_with("http://") {
            cur = loc.replacen("http://", "https://", 1);
        } else {
            break;
        }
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
            match IMPORT_HTTP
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
        let bytes = resp.bytes().await?;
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
            let duration_sec = arr.get(5).and_then(Value::as_f64).unwrap_or(0.0);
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
            let val = num.parse::<f64>().unwrap_or(0.0);
            num.clear();
            match ch {
                'H' => total += val * 3600.0,
                'M' => total += val * 60.0,
                'S' => total += val,
                _ => {}
            }
        }
    }
    total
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
        if let Ok(resp) = IMPORT_HTTP
            .get(&url)
            .header(reqwest::header::USER_AGENT, APPLE_UA)
            .header(reqwest::header::REFERER, "https://music.apple.com/")
            .send()
            .await
        {
            if let Ok(js) = resp.text().await {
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
    if t.starts_with("/v1/") {
        Some(format!("https://amp-api.music.apple.com{t}"))
    } else if https_host(t).as_deref() == Some("amp-api.music.apple.com") {
        Some(t.to_string())
    } else {
        None
    }
}

async fn amp_api_get(url: &str, jwt: &str) -> anyhow::Result<(u16, Value)> {
    let resp = IMPORT_HTTP
        .get(url)
        .header(reqwest::header::AUTHORIZATION, format!("Bearer {jwt}"))
        .header(reqwest::header::ORIGIN, "https://music.apple.com")
        .header(reqwest::header::REFERER, "https://music.apple.com/")
        .header(reqwest::header::USER_AGENT, APPLE_UA)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::ACCEPT_LANGUAGE, "ru-RU,ru;q=0.9,en-US;q=0.8")
        .send()
        .await?;
    let status = resp.status().as_u16();
    let body = resp.text().await?;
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
                duration_sec = m * 60.0 + s;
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
    let resp = IMPORT_HTTP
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
    let html = resp.text().await?;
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

/// Parses a plain-text track list ("Artist — Title", "1. Artist - Title", or TSV/CSV rows)
/// so users with private VK profiles (or exports from any service) can paste or upload a list.
fn parse_text_tracklist(input: &str) -> Option<ImportList> {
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

fn norm(s: &str) -> String {
    s.to_lowercase()
        .replace('ё', "е")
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

fn strip_brackets(low: &str) -> String {
    let mut t = low.to_string();
    for (open, close) in [('(', ')'), ('[', ']'), ('{', '}')] {
        while let Some(a) = t.find(open) {
            let after = a + open.len_utf8();
            if let Some(rel_b) = t[after..].find(close) {
                let end = after + rel_b + close.len_utf8();
                t.replace_range(a..end, " ");
            } else {
                break;
            }
        }
    }
    t
}

/// Extracts canonical sorted unique variant family tags from a track title.
fn extract_variant_tags(title: &str) -> Vec<&'static str> {
    let low = title.to_lowercase().replace('ё', "е");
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
            || is_speed_multiplier_tok(s)
        {
            add("sped_up");
        }
        if matches!(s, "slowed" | "chopped" | "screwed") || s.starts_with("замедл") {
            add("slowed");
        }
        if matches!(s, "reverb" | "reverbed") || s.starts_with("реверб") {
            add("reverb");
        }
        if matches!(
            s,
            "remix" | "rmx" | "bootleg" | "бутлег" | "phonk" | "фонк" | "hardstyle" | "хардстайл" | "mashup" | "мэшап"
        ) || s.starts_with("ремикс")
        {
            add("remix");
        }
        if s == "acoustic" || s.starts_with("акуст") {
            add("acoustic");
        }
        if s == "лайв" {
            add("live");
        }
        if matches!(s, "instrumental" | "минус" | "минусовка") || s.starts_with("инструмент") {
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
            match s {
                "flip" | "vip" | "jersey" => add("remix"),
                "live" => add("live"),
                "piano" | "пиано" => add("piano"),
                "cover" => add("cover"),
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
    {
        add("sped_up");
    }
    if has_bigram(&tokens, "slowed", "down") || has_bigram(&tokens, "slow", "version") {
        add("slowed");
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
            | "explicit"
            | "hq"
            | "hd"
            | "4k"
            | "lyrics"
            | "lyric"
            | "official"
    ) || s.starts_with("ускор")
        || s.starts_with("замедл")
        || s.starts_with("реверб")
        || s.starts_with("ремикс")
        || s.starts_with("акуст")
        || s.starts_with("инструмент")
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

fn base_title_clean(title: &str) -> String {
    let low = title.to_lowercase().replace('ё', "е");
    let mut t = strip_brackets(&low);
    for cut in [" feat.", " ft.", " featuring ", " prod.", " prod by "] {
        if let Some(i) = t.find(cut) {
            t.truncate(i);
        }
    }
    loop {
        let mut stripped = false;
        for sep in [" - ", " — ", " – ", " | ", " / "] {
            if let Some((left, right)) = t.rsplit_once(sep) {
                let left_tr = left.trim();
                if !left_tr.is_empty() && is_qualifier_tail(right.trim()) {
                    t = left_tr.to_string();
                    stripped = true;
                    break;
                }
            }
        }
        if !stripped {
            break;
        }
    }

    let raw_toks = split_words_preserve_dot(&t);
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
    let a = norm_words(artist);
    let b = norm_words(&base_title_clean(title));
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

/// Strips what services add around a title: "(Official Video)", "[Lyrics]",
/// "feat. …", "- Remastered 2011", and variant qualifiers (which are scored
/// semantically via [`extract_variant_tags`]).
fn core_title(s: &str) -> String {
    norm(&base_title_clean(s))
}

/// "A, B & C and D feat. E" → [A, B, C, D, E].
fn split_artists(artist: &str) -> Vec<String> {
    let mut a = format!(" {} ", artist.to_lowercase());
    for sep in [" and ", " и ", " x ", " feat. ", " ft. ", " featuring ", " with "] {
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

/// How well a found track fits the wanted one; None = not the same song.
fn score(t: &Track, title: &str, artist: &str, duration_sec: f64) -> Option<i32> {
    let (lt, lw) = (
        t.title.to_lowercase().replace('ё', "е"),
        title.to_lowercase().replace('ё', "е"),
    );
    for junk in ["originally performed", "tribute"] {
        if lt.contains(junk) && !lw.contains(junk) {
            return None;
        }
    }

    let want_vars = extract_variant_tags(title);
    let got_vars = extract_variant_tags(&t.title);
    let mut variant_bonus: i32 = 0;

    if want_vars.is_empty() {
        if got_vars.iter().any(|v| is_strict_variant_tag(v) || *v == "reverb") {
            return None;
        }
        if got_vars.contains(&"live") {
            variant_bonus -= 2;
        }
        if got_vars.contains(&"extended") {
            variant_bonus -= 1;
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

    let want = core_title(title);
    let got = core_title(&t.title);
    if want.is_empty() || got.is_empty() {
        return None;
    }
    let want_l = ru_to_lat(&want);
    let got_l = ru_to_lat(&got);
    let exact = got == want || (!want_l.is_empty() && got_l == want_l);
    let title_ok = exact
        || got.contains(&want)
        || (want.len() >= 6 && want.contains(&got))
        || (!want_l.is_empty() && got_l.contains(&want_l))
        || (want_l.len() >= 6 && want_l.contains(&got_l));
    if !title_ok {
        return None;
    }
    let mut s = if exact { 3 } else { 1 } + variant_bonus;
    let artists: Vec<String> = split_artists(artist).iter().map(|a| norm(a)).filter(|a| !a.is_empty()).collect();
    let hay = norm(&format!("{} {}", t.artist, t.title));
    if artists.iter().any(|a| text_matches(&hay, a)) {
        s += 3;
    } else if !artists.is_empty() {
        return None; // same title, other artist: a cover or another song
    }
    if duration_sec > 0.0 && t.duration_sec > 0.0 {
        // SoundCloud Go+ 30-second snippets must rank below full uploads.
        if duration_sec >= 60.0 && t.duration_sec <= 32.0 {
            return None;
        }
        let d = (t.duration_sec - duration_sec).abs();
        if d > 60.0 {
            return None;
        }
        s += if d <= 5.0 { 2 } else if d <= 15.0 { 1 } else { 0 };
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
        push(format!("{primary} {title}"));
        if !multi.is_empty() {
            push(format!("{multi} {base_or_title}"));
        }
        push(format!("{primary} {base_or_title}"));
    }

    out.truncate(4);
    out
}

/// One search on one service with an explicit network timeout so a blocked
/// provider fails fast instead of freezing the entire import.
async fn search_source(query: &str, source: &str) -> anyhow::Result<Vec<Track>> {
    if source == "bandcamp" {
        let q = query.to_string();
        let found = on_local(move || async move {
            use polyhrome_shared::Provider;
            let mut found = Vec::new();
            let _ = polyhrome_provider_bandcamp::BandcampProvider::new().search(&q, &mut |b| found.extend(b)).await;
            found
        })
        .await
        .ok_or_else(|| anyhow::anyhow!("Bandcamp search unavailable"))?;
        return Ok(found.into_iter().map(to_track).collect());
    }
    let budget = if source == "youtube" {
        Duration::from_secs(6)
    } else {
        Duration::from_secs(9)
    };
    let res = tokio::time::timeout(budget, async {
        match source {
            "youtube" => polyhrome_provider_youtube::search_music(query).await,
            _ => polyhrome_provider_soundcloud::search_tracks(query).await,
        }
    })
    .await
    .map_err(|_| anyhow::anyhow!("{source} search timeout"))??;
    Ok(res.into_iter().map(to_track).collect())
}

/// The copies that are clearly this song, best first.
fn ranked(found: Vec<Track>, title: &str, artist: &str, duration_sec: f64) -> Vec<Track> {
    let mut scored: Vec<(i32, Track)> = found
        .into_iter()
        .filter_map(|t| score(&t, title, artist, duration_sec).map(|s| (s, t)))
        .filter(|(s, _)| *s >= 3)
        .collect();
    scored.sort_by_key(|(s, _)| -*s);
    scored.into_iter().map(|(_, t)| t).collect()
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

/// The first of up to `limit` good matches that really plays.
async fn first_playable(cands: Vec<Track>) -> Option<Track> {
    let limit = if cands.first().is_some_and(|t| t.source == "soundcloud") { 6 } else { 3 };
    for t in cands.into_iter().take(limit) {
        if plays(&t).await {
            return Some(t);
        }
    }
    None
}

/// Ok(Some) found · Ok(None) at least one provider answered and nothing fits/plays ·
/// Err = both YouTube and SoundCloud failed with network errors.
///
/// Crucial for networks where YouTube is blocked/throttled (e.g. Russia without VPN):
/// YouTube failure NEVER aborts before trying SoundCloud, and after 2 consecutive
/// YouTube failures the circuit breaker switches straight to SoundCloud for 90s.
async fn match_once(title: &str, artist: &str, duration_sec: f64) -> anyhow::Result<Option<Track>> {
    let queries = build_search_queries(title, artist);
    if queries.is_empty() {
        return Ok(None);
    }

    let mut any_answered_ok = false;
    let mut last_err: Option<anyhow::Error> = None;

    for query in &queries {
        if !yt_is_skipped() {
            match search_source(query, "youtube").await {
                Ok(yt_found) => {
                    let cands = ranked(yt_found, title, artist, duration_sec);
                    if cands.is_empty() {
                        any_answered_ok = true;
                        note_yt_success();
                    } else if let Some(t) = first_playable(cands).await {
                        note_yt_success();
                        return Ok(Some(t));
                    } else {
                        // Search answered, but stream resolve failed (common when googlevideo.com is throttled).
                        note_yt_failure();
                        any_answered_ok = true;
                    }
                }
                Err(e) => {
                    note_yt_failure();
                    last_err = Some(e);
                }
            }
        }

        match search_source(query, "soundcloud").await {
            Ok(sc_found) => {
                any_answered_ok = true;
                if let Some(t) = first_playable(ranked(sc_found, title, artist, duration_sec)).await {
                    return Ok(Some(t));
                }
            }
            Err(sc_err) => {
                if last_err.is_none() {
                    last_err = Some(sc_err);
                }
            }
        }
    }

    // Fallback: transliterated primary artist on SoundCloud if artist has Cyrillic.
    let first_artist = split_artists(artist).into_iter().next().unwrap_or_default();
    let alt_artist = ru_to_lat(&first_artist);
    if !first_artist.is_empty() && alt_artist != first_artist {
        let alt_q = format!("{alt_artist} {}", title_without_parens(title)).trim().to_string();
        if let Ok(sc_alt) = search_source(&alt_q, "soundcloud").await {
            any_answered_ok = true;
            if let Some(t) = first_playable(ranked(sc_alt, title, artist, duration_sec)).await {
                return Ok(Some(t));
            }
        }
    }

    if any_answered_ok {
        Ok(None)
    } else {
        Err(last_err.unwrap_or_else(|| anyhow::anyhow!("Поиск недоступен")))
    }
}

/// Other copies of a song on YouTube Music and SoundCloud, best first, without `skip`
/// (source, id): what plays instead when that one won't (Go+ preview, blocked video).
pub(crate) async fn alternatives(title: &str, artist: &str, duration_sec: f64, skip: (&str, &str)) -> Vec<Track> {
    let Some(query) = build_search_queries(title, artist).into_iter().next() else {
        return Vec::new();
    };
    let (yt, sc, bc) = tokio::join!(
        search_source(&query, "youtube"),
        search_source(&query, "soundcloud"),
        search_source(&query, "bandcamp"),
    );
    let mut scored: Vec<(i32, Track)> = yt
        .unwrap_or_default()
        .into_iter()
        .chain(sc.unwrap_or_default())
        .chain(bc.unwrap_or_default())
        .filter(|t| !(t.source == skip.0 && t.id == skip.1))
        .filter_map(|t| score(&t, title, artist, duration_sec).map(|s| (s, t)))
        .filter(|(s, _)| *s >= 3)
        .collect();
    scored.sort_by_key(|(s, _)| -*s);
    scored.into_iter().map(|(_, t)| t).take(4).collect()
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

use std::sync::atomic::{AtomicBool, Ordering};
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

async fn match_with_retry(title: &str, artist: &str, duration_sec: f64) -> Outcome {
    const WAITS_SEC: [u64; 6] = [2, 4, 6, 10, 15, 15];
    for (attempt, &wait) in WAITS_SEC.iter().enumerate() {
        if CANCEL.load(Ordering::SeqCst) {
            return Outcome::Cancelled;
        }
        match match_once(title, artist, duration_sec).await {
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
    let playlist = match super::library::create_playlist(name) {
        Ok(p) => p,
        Err(e) => {
            *JOB.lock().unwrap_or_else(|p| p.into_inner()) = prev;
            return Err(e);
        }
    };
    job(|j| j.playlist_id = playlist.id.clone());
    RT.spawn(run(list.items, playlist.id, like));
    Ok(())
}

async fn run(items: Vec<ImportItem>, playlist_id: String, like: bool) {
    use futures_util::StreamExt;
    const FLUSH_BATCH_SIZE: usize = 20;
    const FLUSH_INTERVAL: Duration = Duration::from_millis(1500);

    let n = items.len();
    // Reserve one monotonic timestamp anchor for the whole import so tracks flushed
    // in later batches keep strictly older timestamps than earlier batches (index 0
    // stays newest / top of Favorites, index n-1 stays oldest / bottom of this import).
    let fav_anchor = if like && n > 0 {
        super::library::reserve_import_favorites_anchor(n).ok()
    } else {
        None
    };
    // Decided result per position: Some(Some(track)) found, Some(None) not found/failed.
    let mut results: Vec<Option<Option<Track>>> = vec![None; n];
    let mut flushed = 0usize;
    let mut pending_tracks: Vec<(usize, Track)> = Vec::new();
    let mut seen_ids: HashSet<(String, String)> = HashSet::new();
    let mut seen_meta: HashSet<String> = HashSet::new();
    let mut last_flush = Instant::now();
    // Every item goes through the check: a direct YouTube / SoundCloud track is kept if it
    // plays, otherwise (and for Spotify / Yandex / Apple / VK) the same song is looked for elsewhere.
    let pending: Vec<usize> = (0..items.len()).collect();
    let label = |it: &ImportItem| if it.artist.is_empty() { it.title.clone() } else { format!("{} — {}", it.artist, it.title) };
    let mut stream = futures_util::stream::iter(pending.into_iter().map(|i| {
        let it = items[i].clone();
        async move {
            if let Some(t) = &it.track {
                if plays(t).await {
                    return (i, Outcome::Found(t.clone()));
                }
            }
            (i, match_with_retry(&it.title, &it.artist, it.duration_sec).await)
        }
    }))
    .buffer_unordered(4);

    // Batches decided prefix into the playlist in source order (every N tracks / interval, plus at end)
    // to avoid O(N²) full playlist rewrites on large imports.
    let flush = |results: &Vec<Option<Option<Track>>>,
                 flushed: &mut usize,
                 pending_tracks: &mut Vec<(usize, Track)>,
                 seen_ids: &mut HashSet<(String, String)>,
                 seen_meta: &mut HashSet<String>,
                 last_flush: &mut Instant,
                 force: bool| {
        while *flushed < results.len() {
            let idx = *flushed;
            match &results[idx] {
                Some(Some(t)) => {
                    let id_key = (t.source.clone(), t.id.clone());
                    let meta_key = track_dedup_key(&t.artist, &t.title);
                    let id_new = id_key.1.is_empty() || seen_ids.insert(id_key);
                    let meta_new = meta_key.is_empty() || seen_meta.insert(meta_key);
                    if id_new && meta_new {
                        pending_tracks.push((idx, t.clone()));
                    }
                }
                Some(None) => {}
                None if force => {}
                None => break,
            }
            *flushed += 1;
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
                results[i] = Some(Some(t));
                job(|j| {
                    j.found += 1;
                    j.done += 1;
                    j.waiting = false;
                });
            }
            Outcome::NotFound => {
                results[i] = Some(None);
                let l = label(&items[i]);
                job(|j| {
                    j.not_found.push(l);
                    j.done += 1;
                    j.waiting = false;
                });
            }
            Outcome::Failed => {
                results[i] = Some(None);
                let l = label(&items[i]);
                job(|j| {
                    j.failed.push(l);
                    j.done += 1;
                });
            }
            Outcome::Cancelled => results[i] = Some(None),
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
}
