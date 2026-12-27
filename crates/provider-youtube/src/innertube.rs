//! Keyless YouTube access straight from the device — no yt-dlp, no local service.
//!
//! This is what makes the Android build standalone. InnerTube (the API youtube.com's
//! own front-end talks to) needs no developer key, only the right client identity:
//!
//! * **Search** goes through `WEB_REMIX` (music.youtube.com), which returns song
//!   results rather than the general video mix.
//! * **Playback** goes through `VISIONOS`. That client is the one yt-dlp itself falls
//!   back to with no JavaScript runtime available, and it is the reason this module can
//!   exist: its `streamingData` carries plain `url` fields, so there is no
//!   `signatureCipher` to decrypt and no `n` parameter to transform — both of which
//!   would need a JS interpreter to run YouTube's player script.
//! * Every request carries a **visitor id** fetched from `/sw.js_data` (2.5 KB, vs. a
//!   ~1 MB watch page). Without it the player endpoint answers `UNPLAYABLE` /
//!   "Sign in to confirm you're not a bot"; with it, `OK`.
//!
//! Responses are walked as untyped JSON on purpose. YouTube reshuffles its renderer
//! nesting regularly, so this looks for the few renderer names it needs anywhere in the
//! tree instead of modelling a schema that would break on the next layout change.

use std::sync::RwLock;
use std::time::{Duration, Instant};

use polyhrome_shared::{ProviderError, SearchCandidate};
use serde_json::{json, Value};

const PLAYER_CLIENT_NAME: &str = "VISIONOS";
const PLAYER_CLIENT_VERSION: &str = "0.1";
/// InnerTube's numeric id for `VISIONOS`, sent as `X-YouTube-Client-Name`.
const PLAYER_CLIENT_ID: &str = "101";
const PLAYER_USER_AGENT: &str =
    "com.google.ios.youtube/20.03.02 (RealityDevice14,1; U; visionOS 1.0.21N305; en_US)";

const MUSIC_CLIENT_NAME: &str = "WEB_REMIX";
const MUSIC_CLIENT_VERSION: &str = "1.20240401.01.00";
const MUSIC_USER_AGENT: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) \
     Chrome/131.0.0.0 Safari/537.36";

/// Visitor ids stay valid for hours; refetching one per search would double every
/// request's latency for nothing.
const VISITOR_TTL: Duration = Duration::from_secs(6 * 60 * 60);

static VISITOR: RwLock<Option<(String, Instant)>> = RwLock::new(None);
/// Serializes visitor-id fetches so concurrent cold-start/expiry requests don't stampede `/sw.js_data`.
static VISITOR_REFRESH_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

const MAX_INNERTUBE_JSON_BYTES: usize = 8 * 1024 * 1024;
const MAX_SW_JS_DATA_BYTES: usize = 1024 * 1024;
const MAX_JSON_WALK_DEPTH: usize = 64;

fn net(e: impl std::fmt::Display) -> ProviderError {
    ProviderError::Network(e.to_string())
}

async fn read_body_limited(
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

/// A playable audio stream plus the metadata that came with it.
#[derive(Debug, Clone)]
pub struct AudioStream {
    pub url: String,
    /// googlevideo URLs are bound to the client that asked for them: the media
    /// request must carry the same User-Agent.
    pub user_agent: String,
    /// Container as the rest of the app names them: `m4a`, `webm`, `mp3`.
    pub ext: &'static str,
    pub codec: String,
    pub bitrate_kbps: Option<f64>,
    pub content_length: Option<u64>,
    pub title: Option<String>,
    pub artist: Option<String>,
    pub thumbnail_url: Option<String>,
    pub duration_sec: Option<f64>,
    /// Loudness relative to YouTube's target in dB (`playerConfig.audioConfig.loudnessDb`).
    pub loudness_db: Option<f64>,
}

fn cached_visitor() -> Option<String> {
    let guard = VISITOR.read().unwrap_or_else(|p| p.into_inner());
    let (id, fetched) = guard.as_ref()?;
    (fetched.elapsed() < VISITOR_TTL).then(|| id.clone())
}

/// Cached visitor id, fetched on first use (single-flight refresh via async mutex).
async fn visitor_id(client: &reqwest::Client) -> Result<String, ProviderError> {
    if let Some(id) = cached_visitor() {
        return Ok(id);
    }

    let _refresh_guard = VISITOR_REFRESH_LOCK.lock().await;
    if let Some(id) = cached_visitor() {
        return Ok(id);
    }

    // `/sw.js_data` is the service worker's bootstrap payload: a few KB of JSON with the
    // visitor id in it, and no HTML parsing needed.
    let resp = client
        .get("https://www.youtube.com/sw.js_data")
        .header(reqwest::header::USER_AGENT, MUSIC_USER_AGENT)
        .send()
        .await
        .map_err(net)?;
    let bytes = read_body_limited(resp, MAX_SW_JS_DATA_BYTES).await?;
    let body = String::from_utf8_lossy(&bytes);

    // Visitor ids are base64-ish blobs that always start with "Cg".
    let id = body
        .split('"')
        .filter(|s| s.starts_with("Cg") && s.len() >= 24)
        .max_by_key(|s| s.len())
        .ok_or_else(|| ProviderError::Network("no visitor id in sw.js_data".to_string()))?
        .to_string();

    *VISITOR.write().unwrap_or_else(|p| p.into_inner()) = Some((id.clone(), Instant::now()));
    Ok(id)
}

/// Searches music.youtube.com for songs with configurable locale (`gl`/`hl`) and optional InnerTube `params`.
async fn search_music_with_params(
    client: &reqwest::Client,
    query: &str,
    limit: usize,
    params: Option<&str>,
    gl: &str,
    hl: &str,
) -> Result<Vec<SearchCandidate>, ProviderError> {
    let visitor = visitor_id(client).await?;
    let mut body = json!({
        "context": {"client": {
            "clientName": MUSIC_CLIENT_NAME,
            "clientVersion": MUSIC_CLIENT_VERSION,
            "hl": hl,
            "gl": gl,
            "visitorData": visitor,
        }},
        "query": query,
    });
    if let Some(p) = params {
        body["params"] = json!(p);
    }
    let json = post_to(
        client,
        "music.youtube.com",
        "search",
        MUSIC_USER_AGENT,
        None,
        MUSIC_CLIENT_VERSION,
        body,
        &visitor,
    )
    .await?;

    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    collect_music_items(&json, &mut out, &mut seen);
    out.truncate(limit);
    Ok(out)
}

/// Searches music.youtube.com for songs (RU region).
pub async fn search(
    client: &reqwest::Client,
    query: &str,
    limit: usize,
) -> Result<Vec<SearchCandidate>, ProviderError> {
    // "Songs" filter: tracks only, no albums/artists/playlists/podcasts in the mix.
    search_music_with_params(
        client,
        query,
        limit,
        Some("EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"),
        "RU",
        "ru",
    )
    .await
}

/// Searches music.youtube.com for songs in the US catalog (rescues tracks hidden in RU region).
pub async fn search_us(
    client: &reqwest::Client,
    query: &str,
    limit: usize,
) -> Result<Vec<SearchCandidate>, ProviderError> {
    search_music_with_params(
        client,
        query,
        limit,
        Some("EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"),
        "US",
        "en",
    )
    .await
}

/// Searches music.youtube.com for Videos (rescues game OSTs, slowed/reverb edits, and unofficial uploads).
pub async fn search_videos(
    client: &reqwest::Client,
    query: &str,
    limit: usize,
) -> Result<Vec<SearchCandidate>, ProviderError> {
    search_music_with_params(
        client,
        query,
        limit,
        Some("EgWKAQIQAWoKEAkQChAFEAMQBA%3D%3D"),
        "US",
        "en",
    )
    .await
}

fn music_context(visitor: &str) -> Value {
    json!({"client": {
        "clientName": MUSIC_CLIENT_NAME,
        "clientVersion": MUSIC_CLIENT_VERSION,
        "hl": "ru",
        "gl": "RU",
        "visitorData": visitor,
    }})
}

async fn music_call(client: &reqwest::Client, path: &str, body: Value, visitor: &str) -> Result<Value, ProviderError> {
    post_to(client, "music.youtube.com", path, MUSIC_USER_AGENT, None, MUSIC_CLIENT_VERSION, body, visitor).await
}

fn first_with_key<'a>(node: &'a Value, key: &str) -> Option<&'a Value> {
    match node {
        Value::Object(map) => map.get(key).or_else(|| map.values().find_map(|v| first_with_key(v, key))),
        Value::Array(items) => items.iter().find_map(|v| first_with_key(v, key)),
        _ => None,
    }
}

fn norm_name(s: &str) -> String {
    s.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect()
}

/// The artist's page on music.youtube.com: found by name (Artists filter), then
/// browsed — header (name, picture, subscribers) and their songs (the full "Песни"
/// list when the page links one, else the top-songs shelf).
pub async fn artist_profile(client: &reqwest::Client, name: &str) -> Result<polyhrome_shared::ArtistProfile, ProviderError> {
    let visitor = visitor_id(client).await?;
    let found = music_call(
        client,
        "search",
        json!({"context": music_context(&visitor), "query": name,
               // "Artists" filter.
               "params": "EgWKAQIgAWoKEAkQAxAEEAoQBQ%3D%3D"}),
        &visitor,
    )
    .await?;
    // Each artist row: its browse id (UC…) and its displayed name.
    let mut artists: Vec<(String, String)> = Vec::new();
    fn rows(node: &Value, out: &mut Vec<(String, String)>) {
        match node {
            Value::Object(map) => {
                if let Some(row) = map.get("musicResponsiveListItemRenderer") {
                    let id = first_with_key(row, "browseId").and_then(Value::as_str).filter(|s| s.starts_with("UC"));
                    let title = row.pointer("/flexColumns/0/musicResponsiveListItemFlexColumnRenderer/text").and_then(runs_text);
                    if let (Some(id), Some(t)) = (id, title) {
                        out.push((id.to_string(), t));
                    }
                }
                map.values().for_each(|v| rows(v, out));
            }
            Value::Array(items) => items.iter().for_each(|v| rows(v, out)),
            _ => {}
        }
    }
    rows(&found, &mut artists);
    artists.dedup_by(|a, b| a.0 == b.0);
    let want = norm_name(name);
    // Only the artist with this very name — never a look-alike.
    let browse_id = artists
        .iter()
        .find(|(_, t)| norm_name(t) == want)
        .map(|(id, _)| id.clone())
        .ok_or_else(|| ProviderError::NotFound(format!("YouTube Music: {name}")))?;

    let page = music_call(client, "browse", json!({"context": music_context(&visitor), "browseId": browse_id}), &visitor).await?;
    let header = page.get("header").and_then(|h| h.as_object()).and_then(|m| m.values().next()).cloned().unwrap_or(Value::Null);
    let title = header.get("title").and_then(runs_text).unwrap_or_else(|| name.to_string());
    let subtitle = first_with_key(&header, "subscriberCountText").and_then(runs_text);
    let avatar = deepest_thumbnail(&header);

    // The songs shelf; its title links the full list (a VL… playlist).
    let shelf = first_with_key(&page, "musicShelfRenderer").cloned().unwrap_or(Value::Null);
    let all_songs = shelf
        .pointer("/title/runs/0/navigationEndpoint/browseEndpoint/browseId")
        .and_then(Value::as_str)
        .map(str::to_string);
    let mut tracks = Vec::new();
    let mut seen = std::collections::HashSet::new();
    if let Some(list_id) = all_songs {
        if let Ok(list) = music_call(client, "browse", json!({"context": music_context(&visitor), "browseId": list_id}), &visitor).await {
            collect_music_items(&list, &mut tracks, &mut seen);
        }
    }
    if tracks.is_empty() {
        collect_music_items(&shelf, &mut tracks, &mut seen);
    }
    tracks.truncate(100);
    Ok(polyhrome_shared::ArtistProfile { name: title, avatar_url: avatar, subtitle, tracks })
}

/// Algorithmic radio for a track — the "up next" queue music.youtube.com would build.
pub async fn radio(
    client: &reqwest::Client,
    video_id: &str,
    limit: usize,
) -> Result<Vec<SearchCandidate>, ProviderError> {
    let visitor = visitor_id(client).await?;
    let body = json!({
        "context": {"client": {
            "clientName": MUSIC_CLIENT_NAME,
            "clientVersion": MUSIC_CLIENT_VERSION,
            "hl": "en",
            "gl": "US",
            "visitorData": visitor,
        }},
        "videoId": video_id,
        // `RDAMVM<id>` is the radio playlist music.youtube.com itself starts from a song.
        "playlistId": format!("RDAMVM{video_id}"),
        "isAudioOnly": true,
    });
    let json = post_to(
        client,
        "music.youtube.com",
        "next",
        MUSIC_USER_AGENT,
        None,
        MUSIC_CLIENT_VERSION,
        body,
        &visitor,
    )
    .await?;

    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    seen.insert(video_id.to_string());
    collect_music_items(&json, &mut out, &mut seen);
    out.truncate(limit);
    Ok(out)
}

/// One InnerTube client identity for the `player` call. YouTube's anti-bot check
/// ("Sign in to confirm you're not a bot") is applied per client *and* per network:
/// the one that works on a home connection can be challenged on a mobile carrier's
/// IP, so several are tried in turn.
struct PlayerClient {
    name: &'static str,
    version: &'static str,
    id: &'static str,
    user_agent: &'static str,
    device_make: &'static str,
    device_model: &'static str,
    os_name: &'static str,
    os_version: &'static str,
}

const PLAYER_CLIENTS: &[PlayerClient] = &[
    PlayerClient {
        name: PLAYER_CLIENT_NAME,
        version: PLAYER_CLIENT_VERSION,
        id: PLAYER_CLIENT_ID,
        user_agent: PLAYER_USER_AGENT,
        device_make: "Apple",
        device_model: "RealityDevice14,1",
        os_name: "visionOS",
        os_version: "1.0.21N305",
    },
    PlayerClient {
        name: "IOS",
        version: "20.10.4",
        id: "5",
        user_agent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        device_make: "Apple",
        device_model: "iPhone16,2",
        os_name: "iPhone",
        os_version: "18.3.2.22D82",
    },
    PlayerClient {
        name: "ANDROID",
        version: "20.10.38",
        id: "3",
        user_agent: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
        device_make: "Google",
        device_model: "Pixel 9 Pro",
        os_name: "Android",
        os_version: "11",
    },
    PlayerClient {
        name: "ANDROID_VR",
        version: "1.62.27",
        id: "28",
        user_agent: "com.google.android.apps.youtube.vr.oculus/1.62.27 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
        device_make: "Oculus",
        device_model: "Quest 3",
        os_name: "Android",
        os_version: "12L",
    },
];

/// Resolves a video id to a directly downloadable audio stream. VISIONOS goes first,
/// every time, and gets a second go with a fresh visitor id after a bot check: it is
/// the only client whose stream downloads in full. IOS/ANDROID links answer 403 past
/// the first MiB (no PO token), so they are a last resort and never remembered as the
/// client to start with (that used to break every YouTube track until a restart).
/// A video that is simply unavailable fails fast (every client would say the same).
pub async fn audio_stream(
    client: &reqwest::Client,
    video_id: &str,
) -> Result<AudioStream, ProviderError> {
    let order = [0usize, 0].into_iter().chain(1..PLAYER_CLIENTS.len());
    let mut last_err = None;
    for idx in order {
        match player_stream(client, video_id, &PLAYER_CLIENTS[idx]).await {
            Ok(stream) => return Ok(stream),
            Err(PlayerError::Unavailable(e)) => return Err(e),
            Err(PlayerError::Retry(e)) => {
                if std::env::var_os("YT_DEBUG").is_some() {
                    eprintln!("[yt] {} refused {video_id}: {e}", PLAYER_CLIENTS[idx].name);
                }
                last_err = Some(e);
            }
        }
    }
    Err(last_err.unwrap_or_else(|| ProviderError::Network("YouTube не отдал поток".into())))
}

/// Tries every player client on `video_id` and reports, per client, whether it gets
/// a stream *and* whether that stream actually downloads — run on the phone to see
/// which clients the current network lets through.
pub async fn diagnose(client: &reqwest::Client, video_id: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for pc in PLAYER_CLIENTS {
        let verdict = match player_stream(client, video_id, pc).await {
            Ok(s) => {
                if !crate::is_yt_stream_cdn_url(&s.url) {
                    out.push((pc.name.to_string(), "✗ недопустимый URL потока".to_string()));
                    continue;
                }
                let got = client
                    .get(&s.url)
                    .header(reqwest::header::USER_AGENT, &s.user_agent)
                    .header(reqwest::header::RANGE, "bytes=1048576-1114111") // past 1 MiB: no-PO-token streams 403 there
                    .send()
                    .await;
                match got {
                    Ok(r) if r.status().is_success() => format!("✓ работает (поток {})", r.status().as_u16()),
                    Ok(r) => format!("ссылка есть, но поток не качается: HTTP {}", r.status().as_u16()),
                    Err(e) => format!("ссылка есть, но поток не качается: {e}"),
                }
            }
            Err(PlayerError::Retry(e)) | Err(PlayerError::Unavailable(e)) => format!("✗ {e}"),
        };
        out.push((pc.name.to_string(), verdict));
    }
    out
}

enum PlayerError {
    /// The video itself can't be played (removed, private, region-blocked).
    Unavailable(ProviderError),
    /// This client was refused (bot check, no direct URL, network) — try another.
    Retry(ProviderError),
}

fn is_bot_check(status: &str, reason: &str) -> bool {
    status == "LOGIN_REQUIRED"
        || reason.contains("not a bot")
        || reason.contains("Sign in")
        || reason.contains("Войдите")
        || reason.contains("не робот")
}

async fn player_stream(
    client: &reqwest::Client,
    video_id: &str,
    pc: &PlayerClient,
) -> Result<AudioStream, PlayerError> {
    let visitor = visitor_id(client).await.map_err(PlayerError::Retry)?;
    let body = json!({
        "context": {"client": {
            "clientName": pc.name,
            "clientVersion": pc.version,
            "deviceMake": pc.device_make,
            "deviceModel": pc.device_model,
            "osName": pc.os_name,
            "osVersion": pc.os_version,
            "hl": "ru",
            "gl": "RU",
            "visitorData": visitor,
        }},
        "videoId": video_id,
        "contentCheckOk": true,
        "racyCheckOk": true,
    });
    let json = post_to(client, "www.youtube.com", "player", pc.user_agent, Some(pc.id), pc.version, body, &visitor)
        .await
        .map_err(PlayerError::Retry)?;

    let status = json
        .pointer("/playabilityStatus/status")
        .and_then(Value::as_str)
        .unwrap_or("UNKNOWN");
    if status != "OK" {
        let reason = json
            .pointer("/playabilityStatus/reason")
            .and_then(Value::as_str)
            .unwrap_or(status)
            .to_string();
        if is_bot_check(status, &reason) {
            // A challenged visitor id stays challenged; only invalidate if no fresher id replaced it.
            let mut guard = VISITOR.write().unwrap_or_else(|p| p.into_inner());
            if guard.as_ref().is_some_and(|(cur, _)| cur == &visitor) {
                *guard = None;
            }
            return Err(PlayerError::Retry(ProviderError::Network(format!(
                "YouTube просит войти (антибот-проверка для этой сети, клиент {})",
                pc.name
            ))));
        }
        if status == "UNPLAYABLE" && reason.contains("reload") {
            return Err(PlayerError::Retry(ProviderError::Network(format!("{}: {reason}", pc.name))));
        }
        return Err(PlayerError::Unavailable(ProviderError::NotFound(format!("{video_id}: {reason}"))));
    }

    stream_from_player(&json, video_id, pc.user_agent).map_err(PlayerError::Retry)
}

fn stream_from_player(json: &Value, video_id: &str, user_agent: &str) -> Result<AudioStream, ProviderError> {
    let formats = json
        .pointer("/streamingData/adaptiveFormats")
        .and_then(Value::as_array)
        .ok_or_else(|| ProviderError::NotFound(format!("{video_id}: no adaptive formats")))?;

    let chosen = pick_audio_format(formats).ok_or_else(|| {
        ProviderError::NotFound(format!("{video_id}: no directly playable audio format"))
    })?;

    let stream_url = chosen
        .get("url")
        .and_then(Value::as_str)
        .unwrap_or_default();
    if !crate::is_yt_stream_cdn_url(stream_url) {
        return Err(ProviderError::Network(format!(
            "{video_id}: rejected non-YouTube stream URL"
        )));
    }

    let details = json.pointer("/videoDetails");
    Ok(AudioStream {
        user_agent: user_agent.to_string(),
        url: stream_url.to_string(),
        ext: ext_for_mime(chosen.get("mimeType").and_then(Value::as_str).unwrap_or("")),
        codec: codec_from_mime(chosen.get("mimeType").and_then(Value::as_str).unwrap_or("")),
        bitrate_kbps: chosen
            .get("bitrate")
            .and_then(Value::as_f64)
            .map(|b| b / 1000.0),
        content_length: chosen
            .get("contentLength")
            .and_then(Value::as_str)
            .and_then(|s| s.parse().ok()),
        title: details
            .and_then(|d| d.get("title"))
            .and_then(Value::as_str)
            .map(str::to_string),
        artist: details
            .and_then(|d| d.get("author"))
            .and_then(Value::as_str)
            .map(str::to_string),
        thumbnail_url: details
            .and_then(|d| d.pointer("/thumbnail/thumbnails"))
            .and_then(Value::as_array)
            .and_then(|t| t.last())
            .and_then(|t| t.get("url"))
            .and_then(Value::as_str)
            .filter(|u| crate::is_yt_thumb_cdn_url(u))
            .map(str::to_string),
        duration_sec: details
            .and_then(|d| d.get("lengthSeconds"))
            .and_then(Value::as_str)
            .and_then(|s| s.parse().ok()),
        loudness_db: json
            .pointer("/playerConfig/audioConfig/loudnessDb")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite() && (-35.0..=35.0).contains(v)),
    })
}

/// Highest-bitrate audio the app can actually decode.
///
/// `audio/mp4` (AAC) first: symphonia has no Opus decoder, so a WebM/Opus stream would
/// download fine and then fail to play. Opus is still returned as a last resort for
/// videos that offer nothing else — better a clear decode error than no candidate.
/// Upper bound for [`pick_audio_format`] in kbit/s; 0 = no cap (best quality).
pub static MAX_AUDIO_KBPS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

/// True when a YouTube `audio/mp4` format uses HE-AAC / SBR (`mp4a.40.5`, `mp4a.40.29`,
/// or a <= 24 kHz base sample rate). Symphonia 0.5 (used on Windows/Linux desktop) does
/// not implement SBR and drops all frequencies above ~8 kHz, turning playback into a
/// tinny "barrel" sound — so desktop always avoids HE-AAC whenever AAC-LC is available.
fn is_he_aac(f: &Value) -> bool {
    let mime = f.get("mimeType").and_then(Value::as_str).unwrap_or("");
    let codec = codec_from_mime(mime);
    codec.eq_ignore_ascii_case("mp4a.40.5")
        || codec.eq_ignore_ascii_case("mp4a.40.29")
        || f.get("audioSampleRate")
            .and_then(Value::as_str)
            .and_then(|s| s.parse::<u32>().ok())
            .is_some_and(|sr| (1..=24_000).contains(&sr))
}

fn effective_bitrate(f: &Value) -> u64 {
    // Prefer `averageBitrate` when present: real YouTube `itag 140` (128k AAC-LC) reports
    // peak `bitrate` around 130–134 kbps while `averageBitrate` stays closer to ~129.5 kbps.
    f.get("averageBitrate")
        .and_then(Value::as_u64)
        .filter(|&b| b > 0)
        .or_else(|| f.get("bitrate").and_then(Value::as_u64))
        .unwrap_or(0)
}

fn pick_audio_format(formats: &[Value]) -> Option<&Value> {
    let cap_kbps = MAX_AUDIO_KBPS.load(std::sync::atomic::Ordering::Relaxed);
    pick_audio_format_with_cap(formats, cap_kbps, cfg!(target_os = "android"))
}

fn pick_audio_format_with_cap(formats: &[Value], cap_kbps: u32, allow_he_aac_saver: bool) -> Option<&Value> {
    let audio = |f: &&Value| {
        f.get("mimeType")
            .and_then(Value::as_str)
            .is_some_and(|m| m.starts_with("audio/"))
            && f.get("url").and_then(Value::as_str).is_some_and(|u| !u.is_empty())
    };
    let is_mp4 = |f: &&Value| {
        f.get("mimeType")
            .and_then(Value::as_str)
            .is_some_and(|m| m.starts_with("audio/mp4"))
    };

    // Allow +20% headroom on any non-zero cap so real YouTube `itag 140` (~129–134 kbps)
    // is never rejected by a nominal 128 kbps cap and dropped to 48 kbps HE-AAC (`itag 139`).
    let cap = u64::from(cap_kbps) * 1000;
    let effective_cap = if cap == 0 { 0 } else { cap.saturating_add(cap / 5) };

    let pick = |mp4_only: bool, exclude_he_aac: bool| {
        let all = || {
            formats
                .iter()
                .filter(audio)
                .filter(move |f| !mp4_only || is_mp4(f))
                .filter(move |f| !exclude_he_aac || !is_he_aac(f))
        };
        if effective_cap == 0 {
            return all().max_by_key(|f| effective_bitrate(f));
        }
        all()
            .filter(|f| effective_bitrate(f) <= effective_cap)
            .max_by_key(|f| effective_bitrate(f))
            .or_else(|| all().min_by_key(|f| effective_bitrate(f)))
    };

    // Desktop (Symphonia) never picks HE-AAC when AAC-LC exists. Android (ExoPlayer has
    // native SBR) only allows HE-AAC when the user explicitly chose Data Saver (< 96 kbps).
    let prefer_aac_lc = !allow_he_aac_saver || cap_kbps == 0 || cap_kbps >= 96;
    if prefer_aac_lc {
        pick(true, true)
            .or_else(|| pick(true, false))
            .or_else(|| pick(false, false))
    } else {
        pick(true, false).or_else(|| pick(false, false))
    }
}

fn ext_for_mime(mime: &str) -> &'static str {
    if mime.starts_with("audio/mp4") {
        "m4a"
    } else if mime.starts_with("audio/webm") {
        "webm"
    } else if mime.starts_with("audio/mpeg") {
        "mp3"
    } else {
        "m4a"
    }
}

fn codec_from_mime(mime: &str) -> String {
    mime.split_once("codecs=")
        .map(|(_, c)| c.trim_matches(['"', '\''].as_slice()).to_string())
        .unwrap_or_else(|| mime.split(';').next().unwrap_or(mime).to_string())
}

/// Walks the renderer tree and turns every song row it finds into a candidate.
///
/// Both `search` and `next` wrap their rows in different container renderers, but the
/// rows themselves are always `musicResponsiveListItemRenderer` (search) or
/// `playlistPanelVideoRenderer` (radio queue), so matching on those two names covers
/// both endpoints and survives container reshuffles.
fn collect_music_items(
    node: &Value,
    out: &mut Vec<SearchCandidate>,
    seen: &mut std::collections::HashSet<String>,
) {
    fn walk(
        node: &Value,
        out: &mut Vec<SearchCandidate>,
        seen: &mut std::collections::HashSet<String>,
        depth: usize,
    ) {
        if depth > MAX_JSON_WALK_DEPTH {
            return;
        }
        match node {
            Value::Object(map) => {
                for (key, value) in map {
                    match key.as_str() {
                        "musicResponsiveListItemRenderer" | "playlistPanelVideoRenderer" => {
                            if let Some(candidate) = row_to_candidate(value) {
                                if seen.insert(candidate.external_id.clone()) {
                                    out.push(candidate);
                                }
                            }
                        }
                        _ => walk(value, out, seen, depth + 1),
                    }
                }
            }
            Value::Array(items) => {
                for item in items {
                    walk(item, out, seen, depth + 1);
                }
            }
            _ => {}
        }
    }
    walk(node, out, seen, 0);
}

fn row_to_candidate(row: &Value) -> Option<SearchCandidate> {
    let external_id = first_video_id(row)?;

    // Search rows carry `flexColumns`; radio rows carry `title` + `longBylineText`.
    let columns: Vec<String> = row
        .get("flexColumns")
        .and_then(Value::as_array)
        .map(|cols| cols.iter().filter_map(runs_text).collect())
        .unwrap_or_default();

    let title = columns
        .first()
        .cloned()
        .or_else(|| runs_text(row.get("title")?))?;
    if title.is_empty() {
        return None;
    }

    let subtitle = columns
        .get(1)
        .cloned()
        .or_else(|| row.get("longBylineText").and_then(runs_text))
        .or_else(|| row.get("shortBylineText").and_then(runs_text))
        .unwrap_or_default();

    // "Lil Peep • Album • 2:12" or "Video • Channel • 12K views • 2:12" — skip type labels, view counts, and clock durations.
    let parts: Vec<&str> = subtitle
        .split(['•', '·'])
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .collect();
    let is_meta_label = |p: &str| {
        let low = p.to_lowercase();
        matches!(
            low.as_str(),
            "песня"
                | "song"
                | "видео"
                | "video"
                | "клип"
                | "music video"
                | "single"
                | "сингл"
                | "episode"
                | "эпизод"
                | "top result"
                | "лучший результат"
        ) || parse_clock(p).is_some()
            || low.contains("views")
            || low.contains("просмотр")
            || low.contains("plays")
            || low.contains("прослуш")
    };
    let artist = parts
        .iter()
        .find(|p| !is_meta_label(p))
        .map(|p| (*p).to_string());

    let duration_sec = parts
        .iter()
        .rev()
        .find_map(|p| parse_clock(p))
        .or_else(|| {
            row.pointer("/lengthText")
                .and_then(runs_text)
                .as_deref()
                .and_then(parse_clock)
        });

    let thumbnail_url = deepest_thumbnail(row)
        .or_else(|| Some(format!("https://i.ytimg.com/vi/{external_id}/mqdefault.jpg")));

    Some(SearchCandidate {
        external_id,
        provider_id: "youtube".to_string(),
        title,
        artist: artist.clone(),
        duration_sec,
        channel_or_uploader: artist,
        is_live: false,
        thumbnail_url,
        bitrate_kbps: None,
        codec: None,
        description: None,
    })
}

/// First `videoId` anywhere under a row: search rows hide it in
/// `playlistItemData`, radio rows in `navigationEndpoint/watchEndpoint`.
fn first_video_id(node: &Value) -> Option<String> {
    match node {
        Value::Object(map) => {
            if let Some(id) = map.get("videoId").and_then(Value::as_str) {
                if !id.is_empty() {
                    return Some(id.to_string());
                }
            }
            map.values().find_map(first_video_id)
        }
        Value::Array(items) => items.iter().find_map(first_video_id),
        _ => None,
    }
}

/// Concatenates a `{runs: [{text}, ...]}` / `{simpleText}` node into plain text.
fn runs_text(node: &Value) -> Option<String> {
    if let Some(text) = node.get("simpleText").and_then(Value::as_str) {
        return Some(text.to_string());
    }
    let runs = node
        .pointer("/runs")
        .or_else(|| node.pointer("/text/runs"))
        .or_else(|| node.pointer("/musicResponsiveListItemFlexColumnRenderer/text/runs"))?
        .as_array()?;
    let joined: String = runs
        .iter()
        .filter_map(|r| r.get("text").and_then(Value::as_str))
        .collect();
    Some(joined)
}

/// Largest validated YouTube thumbnail in the row — YouTube lists them smallest-first.
fn deepest_thumbnail(node: &Value) -> Option<String> {
    fn walk(node: &Value, best: &mut (u64, Option<String>), depth: usize) {
        if depth > MAX_JSON_WALK_DEPTH {
            return;
        }
        match node {
            Value::Object(map) => {
                if let (Some(url), Some(width)) = (
                    map.get("url").and_then(Value::as_str),
                    map.get("width").and_then(Value::as_u64),
                ) {
                    if width > best.0 && crate::is_yt_thumb_cdn_url(url) {
                        *best = (width, Some(url.to_string()));
                    }
                }
                for value in map.values() {
                    walk(value, best, depth + 1);
                }
            }
            Value::Array(items) => {
                for item in items {
                    walk(item, best, depth + 1);
                }
            }
            _ => {}
        }
    }
    let mut best = (0, None);
    walk(node, &mut best, 0);
    best.1
}

/// `2:12` / `1:03:07` → seconds.
fn parse_clock(text: &str) -> Option<f64> {
    let text = text.trim();
    if !text.contains(':') {
        return None;
    }
    let mut seconds = 0f64;
    for part in text.split(':') {
        let value: f64 = part.trim().parse().ok()?;
        if !value.is_finite() || value < 0.0 {
            return None;
        }
        seconds = seconds * 60.0 + value;
    }
    seconds.is_finite().then_some(seconds)
}

/// `post` with the host as a separate argument — the endpoint path and the host differ
/// between music.youtube.com (search/next) and www.youtube.com (player).
#[allow(clippy::too_many_arguments)]
/// One segment of YouTube's "most replayed" graph: how often viewers watch or
/// rewatch it, normalised so the hottest segment is 1.0.
#[derive(Debug, Clone, PartialEq)]
pub struct HeatPoint {
    pub start_sec: f64,
    pub dur_sec: f64,
    pub intensity: f64,
}

const WEB_CLIENT_VERSION: &str = "2.20250101.00.00";

/// The "most replayed" heatmap of a video (≈100 segments), or an empty list when
/// YouTube has none for it (too few views). Only the plain WEB client's `next`
/// response carries it — the Music client's does not.
pub async fn most_replayed(client: &reqwest::Client, video_id: &str) -> Result<Vec<HeatPoint>, ProviderError> {
    let visitor = visitor_id(client).await?;
    let body = json!({
        "context": {"client": {
            "clientName": "WEB",
            "clientVersion": WEB_CLIENT_VERSION,
            "hl": "en",
            "visitorData": visitor,
        }},
        "videoId": video_id,
    });
    let json = post_to(client, "www.youtube.com", "next", MUSIC_USER_AGENT, Some("1"), WEB_CLIENT_VERSION, body, &visitor).await?;
    Ok(parse_heat(&json))
}

fn parse_heat(node: &Value) -> Vec<HeatPoint> {
    fn find(node: &Value) -> Option<&Vec<Value>> {
        match node {
            Value::Object(map) => {
                if let Some(markers) = map.get("macroMarkersListEntity").and_then(|m| m.pointer("/markersList/markers")) {
                    return markers.as_array();
                }
                map.values().find_map(find)
            }
            Value::Array(items) => items.iter().find_map(find),
            _ => None,
        }
    }
    let num = |v: Option<&Value>| -> Option<f64> {
        let v = v?;
        v.as_f64().or_else(|| v.as_str()?.parse().ok())
    };
    find(node)
        .map(|markers| {
            markers
                .iter()
                .filter_map(|m| {
                    Some(HeatPoint {
                        start_sec: num(m.get("startMillis"))? / 1000.0,
                        dur_sec: num(m.get("durationMillis"))? / 1000.0,
                        intensity: num(m.get("intensityScoreNormalized"))?,
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

async fn post_to(
    client: &reqwest::Client,
    host: &str,
    path: &str,
    user_agent: &str,
    client_id: Option<&str>,
    client_version: &str,
    body: Value,
    visitor: &str,
) -> Result<Value, ProviderError> {
    let mut request = client
        .post(format!("https://{host}/youtubei/v1/{path}?prettyPrint=false"))
        .header(reqwest::header::USER_AGENT, user_agent)
        .header("X-Goog-Visitor-Id", visitor)
        .header("X-YouTube-Client-Version", client_version)
        .header(reqwest::header::ORIGIN, format!("https://{host}"))
        .header(reqwest::header::REFERER, format!("https://{host}/"));
    if let Some(id) = client_id {
        request = request.header("X-YouTube-Client-Name", id);
    }
    let response = request.json(&body).send().await.map_err(net)?;
    if !response.status().is_success() {
        return Err(ProviderError::Network(format!(
            "InnerTube {path} answered {}",
            response.status()
        )));
    }
    let bytes = read_body_limited(response, MAX_INNERTUBE_JSON_BYTES).await?;
    serde_json::from_slice::<Value>(&bytes).map_err(net)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn heat_markers_parse() {
        let v = json!({"frameworkUpdates": {"entityBatchUpdate": {"mutations": [{"payload": {"macroMarkersListEntity": {"markersList": {"markers": [
            {"startMillis": "0", "durationMillis": "1750", "intensityScoreNormalized": 1},
            {"startMillis": "1750", "durationMillis": "1750", "intensityScoreNormalized": 0.25}
        ]}}}}]}}});
        let h = parse_heat(&v);
        assert_eq!(h.len(), 2);
        assert_eq!(h[1], HeatPoint { start_sec: 1.75, dur_sec: 1.75, intensity: 0.25 });
        assert!(parse_heat(&json!({"x": 1})).is_empty());
    }

    #[test]
    fn clock_parsing_covers_both_lengths() {
        assert_eq!(parse_clock("2:12"), Some(132.0));
        assert_eq!(parse_clock("1:03:07"), Some(3787.0));
        assert_eq!(parse_clock("Песня"), None);
    }

    #[test]
    fn mp4_audio_wins_over_higher_bitrate_opus() {
        // symphonia can't decode Opus, so a 160 kbps WebM must lose to 128 kbps AAC.
        let formats = vec![
            json!({"mimeType": "audio/webm; codecs=\"opus\"", "bitrate": 160000, "url": "o"}),
            json!({"mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "bitrate": 128000, "url": "a"}),
            json!({"mimeType": "audio/mp4; codecs=\"mp4a.40.5\"", "bitrate": 49000, "url": "l"}),
        ];
        let picked = pick_audio_format(&formats).unwrap();
        assert_eq!(picked["url"], "a");
        assert_eq!(ext_for_mime(picked["mimeType"].as_str().unwrap()), "m4a");
        assert_eq!(
            codec_from_mime(picked["mimeType"].as_str().unwrap()),
            "mp4a.40.2"
        );
    }

    #[test]
    fn opus_is_still_offered_when_nothing_else_exists() {
        let formats = vec![
            json!({"mimeType": "video/mp4; codecs=\"avc1\"", "bitrate": 900000, "url": "v"}),
            json!({"mimeType": "audio/webm; codecs=\"opus\"", "bitrate": 70000, "url": "o"}),
        ];
        assert_eq!(pick_audio_format(&formats).unwrap()["url"], "o");
    }

    #[test]
    fn formats_without_a_url_are_never_picked() {
        // Ciphered formats carry `signatureCipher` instead of `url`; picking one would
        // hand the downloader a bogus empty address.
        let formats = vec![
            json!({"mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "bitrate": 128000, "signatureCipher": "s=..."}),
            json!({"mimeType": "audio/webm; codecs=\"opus\"", "bitrate": 60000, "url": "o"}),
        ];
        assert_eq!(pick_audio_format_with_cap(&formats, 0, false).unwrap()["url"], "o");
    }

    #[test]
    fn real_youtube_130k_itag140_survives_128k_cap_and_avoids_he_aac_barrel_bug() {
        // Real YouTube `itag 140` reports ~129.5–131 kbps (`> 128000`). A strict `<= 128000`
        // check previously dropped to `itag 139` (48 kbps HE-AAC 22.05 kHz), which Symphonia
        // decodes without SBR (brick-wall -40 dB cutoff at 8 kHz).
        let formats = vec![
            json!({"itag": 251, "mimeType": "audio/webm; codecs=\"opus\"", "bitrate": 152000, "url": "opus160"}),
            json!({"itag": 140, "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "bitrate": 130850, "averageBitrate": 129512, "audioSampleRate": "44100", "url": "aac140"}),
            json!({"itag": 139, "mimeType": "audio/mp4; codecs=\"mp4a.40.5\"", "bitrate": 48802, "averageBitrate": 48794, "audioSampleRate": "22050", "url": "heaac139"}),
        ];
        // Legacy '128' cap and new '160' cap must both select itag 140 on desktop & Android.
        assert_eq!(pick_audio_format_with_cap(&formats, 128, false).unwrap()["url"], "aac140");
        assert_eq!(pick_audio_format_with_cap(&formats, 128, true).unwrap()["url"], "aac140");
        assert_eq!(pick_audio_format_with_cap(&formats, 160, false).unwrap()["url"], "aac140");
        // Desktop (allow_he_aac_saver = false) must never drop to HE-AAC even under 64k cap.
        assert_eq!(pick_audio_format_with_cap(&formats, 64, false).unwrap()["url"], "aac140");
        // Android (ExoPlayer has native SBR) still honors 64k data saver.
        assert_eq!(pick_audio_format_with_cap(&formats, 64, true).unwrap()["url"], "heaac139");
        // Best quality (cap 0) picks highest AAC-LC when 256k itag 141 is present.
        let mut with_256 = formats.clone();
        with_256.push(json!({"itag": 141, "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "bitrate": 258100, "averageBitrate": 256200, "audioSampleRate": "44100", "url": "aac141"}));
        assert_eq!(pick_audio_format_with_cap(&with_256, 0, false).unwrap()["url"], "aac141");
        assert_eq!(pick_audio_format_with_cap(&with_256, 160, false).unwrap()["url"], "aac140");
    }

    #[test]
    fn he_aac_is_detected_by_codec_or_low_sample_rate() {
        assert!(is_he_aac(&json!({"mimeType": "audio/mp4; codecs=\"mp4a.40.5\"", "audioSampleRate": "44100"})));
        assert!(is_he_aac(&json!({"mimeType": "audio/mp4; codecs=\"mp4a.40.29\"", "audioSampleRate": "44100"})));
        assert!(is_he_aac(&json!({"mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "audioSampleRate": "22050"})));
        assert!(!is_he_aac(&json!({"mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "audioSampleRate": "44100"})));
    }

    #[test]
    fn search_rows_become_candidates() {
        let row = json!({
            "musicResponsiveListItemRenderer": {
                "playlistItemData": {"videoId": "NiWFVHbB_Eo"},
                "thumbnail": {"musicThumbnailRenderer": {"thumbnail": {"thumbnails": [
                    {"url": "https://lh3.googleusercontent.com/small.jpg", "width": 60, "height": 60},
                    {"url": "https://lh3.googleusercontent.com/big.jpg", "width": 544, "height": 544},
                    {"url": "https://127.0.0.1/evil.jpg", "width": 9999, "height": 9999}
                ]}}},
                "flexColumns": [
                    {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "ghost boy"}]}}},
                    {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [
                        {"text": "Lil Peep"}, {"text": " • "}, {"text": "Come Over"}, {"text": " • "}, {"text": "2:12"}
                    ]}}}
                ]
            }
        });
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        collect_music_items(&row, &mut out, &mut seen);
        assert_eq!(out.len(), 1);
        let candidate = &out[0];
        assert_eq!(candidate.external_id, "NiWFVHbB_Eo");
        assert_eq!(candidate.title, "ghost boy");
        assert_eq!(candidate.artist.as_deref(), Some("Lil Peep"));
        assert_eq!(candidate.duration_sec, Some(132.0));
        assert_eq!(
            candidate.thumbnail_url.as_deref(),
            Some("https://lh3.googleusercontent.com/big.jpg")
        );
    }

    #[test]
    fn duplicate_video_ids_collapse() {
        let rows = json!([
            {"playlistPanelVideoRenderer": {
                "navigationEndpoint": {"watchEndpoint": {"videoId": "abc"}},
                "title": {"runs": [{"text": "track"}]},
                "longBylineText": {"runs": [{"text": "artist"}]}
            }},
            {"playlistPanelVideoRenderer": {
                "navigationEndpoint": {"watchEndpoint": {"videoId": "abc"}},
                "title": {"runs": [{"text": "track"}]},
                "longBylineText": {"runs": [{"text": "artist"}]}
            }}
        ]);
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        collect_music_items(&rows, &mut out, &mut seen);
        assert_eq!(out.len(), 1);
    }
}

#[cfg(test)]
mod live {
    /// `cargo test -p polyhrome-provider-youtube live -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn native_audio_stream_is_fetchable() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let client = reqwest::Client::new();
            for pc in super::PLAYER_CLIENTS {
                match super::player_stream(&client, "NiWFVHbB_Eo", pc).await {
                    Ok(s) => {
                        let r = client.get(&s.url).header("Range", "bytes=0-1023").header("User-Agent", &s.user_agent).send().await;
                        println!("client {}: stream ok, GET -> {:?}", pc.name, r.map(|r| r.status()));
                    }
                    Err(super::PlayerError::Retry(e)) => println!("client {}: retry: {e}", pc.name),
                    Err(super::PlayerError::Unavailable(e)) => println!("client {}: unavailable: {e}", pc.name),
                }
            }
            let heat = super::most_replayed(&client, "56WBK4ZK_cw").await;
            println!("heat: {:?}", heat.map(|h| h.len()));
            for id in ["56WBK4ZK_cw", "hYk5mgHd6k8"] {
                match super::audio_stream(&client, id).await {
                    Ok(s) => {
                        let r = client.get(&s.url).header("Range", "bytes=0-1023").send().await;
                        println!("{id}: stream ok, GET -> {:?}", r.map(|r| r.status()));
                    }
                    Err(e) => println!("{id}: audio_stream ERR {e}"),
                }
            }
        });
    }
}

#[cfg(test)]
mod client_chain_tests {
    use super::is_bot_check;

    #[test]
    fn bot_check_is_recognised() {
        assert!(is_bot_check("LOGIN_REQUIRED", "Sign in to confirm you’re not a bot"));
        assert!(is_bot_check("ERROR", "Войдите, чтобы подтвердить, что вы не робот"));
        assert!(!is_bot_check("ERROR", "Video unavailable"));
    }
}

/// A public playlist (or album: `OLAK5uy_…`): its title and tracks, following
/// continuations up to `limit` tracks.
pub async fn playlist(client: &reqwest::Client, playlist_id: &str, limit: usize) -> Result<(String, Vec<SearchCandidate>), ProviderError> {
    let visitor = visitor_id(client).await?;
    let browse_id = if playlist_id.starts_with("VL") { playlist_id.to_string() } else { format!("VL{playlist_id}") };
    let mut json = music_call(client, "browse", json!({"context": music_context(&visitor), "browseId": browse_id}), &visitor).await?;
    let title = ["musicResponsiveHeaderRenderer", "musicDetailHeaderRenderer", "musicEditablePlaylistDetailHeaderRenderer"]
        .iter()
        .find_map(|h| first_with_key(&json, h))
        .and_then(|h| h.get("title"))
        .and_then(runs_text)
        .unwrap_or_default();
    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for _ in 0..40 {
        collect_music_items(&json, &mut out, &mut seen);
        if out.len() >= limit {
            break;
        }
        let token = first_with_key(&json, "continuationCommand")
            .and_then(|c| c.get("token"))
            .or_else(|| first_with_key(&json, "nextContinuationData").and_then(|c| c.get("continuation")))
            .and_then(Value::as_str)
            .map(str::to_string);
        let Some(token) = token else { break };
        json = music_call(client, "browse", json!({"context": music_context(&visitor), "continuation": token}), &visitor).await?;
    }
    out.truncate(limit);
    Ok((title, out))
}

