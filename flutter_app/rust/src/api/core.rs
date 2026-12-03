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
        .max_blocking_threads(8)
        .enable_all()
        .build()
        .expect("tokio runtime")
});
static PORT: OnceLock<u16> = OnceLock::new();
static PROXY_TOKEN: LazyLock<String> = LazyLock::new(|| {
    use rand::RngCore;
    let mut b = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut b);
    b.iter().map(|x| format!("{x:02x}")).collect()
});
static HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| reqwest::Client::builder().build().expect("http client"));

#[derive(Clone)]
struct Resolved {
    url: String,
    user_agent: Option<String>,
    hls: bool,
    at: Instant,
}
static RESOLVED: LazyLock<Mutex<HashMap<String, Resolved>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
const FRESH_FOR: Duration = Duration::from_secs(10 * 60);
/// What every track the UI got is (source:id → title, artist, duration): the proxy only
/// sees source + id, and needs the song's name to find another copy of it.
static META: LazyLock<Mutex<HashMap<String, (String, String, f64)>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
/// source:id that wouldn't play → the copy that plays instead (for this run).
static SUBST: LazyLock<Mutex<HashMap<String, (String, String)>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
/// Recommended loudness adjustment gain in dB (`-loudnessDb` / ReplayGain Track) per `"source:id"`.
static LOUDNESS_GAIN: LazyLock<Mutex<HashMap<String, f64>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
/// Small LRU caches populated by `X-Poly-Prewarm: 1` for instant track transitions.
static SEG0_CACHE: LazyLock<Mutex<VecDeque<(String, Vec<u8>)>>> = LazyLock::new(|| Mutex::new(VecDeque::new()));
static CHUNK0_CACHE: LazyLock<Mutex<VecDeque<(String, u64, String, Vec<u8>)>>> = LazyLock::new(|| Mutex::new(VecDeque::new()));

fn seg0_get(key: &str) -> Option<Vec<u8>> {
    SEG0_CACHE
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .iter()
        .find(|(k, _)| k == key)
        .map(|(_, b)| b.clone())
}

fn seg0_put(key: String, data: Vec<u8>) {
    if data.is_empty() || data.len() > 2 * 1024 * 1024 {
        return;
    }
    let mut q = SEG0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _)| k != &key);
    while q.len() >= 6 {
        q.pop_front();
    }
    q.push_back((key, data));
}

fn chunk0_get(key: &str) -> Option<(u64, String, Vec<u8>)> {
    CHUNK0_CACHE
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .iter()
        .find(|(k, _, _, _)| k == key)
        .map(|(_, total, ctype, b)| (*total, ctype.clone(), b.clone()))
}

fn chunk0_put(key: String, total: u64, ctype: String, data: Vec<u8>) {
    if data.is_empty() || data.len() > 1024 * 1024 {
        return;
    }
    let mut q = CHUNK0_CACHE.lock().unwrap_or_else(|p| p.into_inner());
    q.retain(|(k, _, _, _)| k != &key);
    while q.len() >= 6 {
        q.pop_front();
    }
    q.push_back((key, total, ctype, data));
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
    use lofty::file::TaggedFileExt;
    let Ok(f) = lofty::read_from_path(path) else {
        return None;
    };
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

/// Starts the local audio proxy (once) and returns its port.
pub fn start() -> anyhow::Result<u16> {
    if let Some(p) = PORT.get() {
        return Ok(*p);
    }
    let listener = RT.block_on(TcpListener::bind("127.0.0.1:0"))?;
    let port = listener.local_addr()?.port();
    RT.spawn(async move {
        loop {
            if let Ok((sock, _)) = listener.accept().await {
                tokio::spawn(async move {
                    let _ = serve(sock).await;
                });
            }
        }
    });
    let _ = PORT.set(port);
    Ok(port)
}

fn proxy_url(source: &str, id: &str) -> String {
    format!("http://127.0.0.1:{}/t/{}/{source}/{}", PORT.get().copied().unwrap_or(0), *PROXY_TOKEN, hex(id))
}

pub(crate) fn to_track(c: polyhrome_shared::SearchCandidate) -> Track {
    let url = proxy_url(&c.provider_id, &c.external_id);
    if !c.title.is_empty() {
        let mut m = META.lock().unwrap_or_else(|p| p.into_inner());
        if m.len() > 50_000 {
            m.clear();
        }
        let artist = c.artist.clone().or_else(|| c.channel_or_uploader.clone()).unwrap_or_default();
        m.insert(format!("{}:{}", c.provider_id, c.external_id), (c.title.clone(), artist, c.duration_sec.unwrap_or(0.0)));
    }
    Track {
        source: c.provider_id,
        id: c.external_id,
        title: c.title,
        artist: c.artist.or(c.channel_or_uploader).unwrap_or_default(),
        artwork: c.thumbnail_url.map(|u| hires_art(&u)),
        duration_sec: c.duration_sec.unwrap_or(0.0),
        url,
    }
}

/// Searches SoundCloud and YouTube Music in parallel; SoundCloud results first.
pub async fn search(query: String) -> anyhow::Result<Vec<Track>> {
    search_in(query, "all".into()).await
}

/// Search one source ("soundcloud" | "youtube" | "bandcamp") or "all" of them.
pub async fn search_in(query: String, source: String) -> anyhow::Result<Vec<Track>> {
    use polyhrome_shared::Provider;
    let want = |s: &str| source == "all" || source == s;
    let (q, q2, q3) = (query.clone(), query.clone(), query.clone());
    let sc = want("soundcloud").then(|| RT.spawn(async move { polyhrome_provider_soundcloud::search_tracks(&q).await }));
    let yt = want("youtube").then(|| RT.spawn(async move { polyhrome_provider_youtube::search_music(&q2).await }));
    let bc = want("bandcamp").then(|| {
        RT.spawn(on_local(move || async move {
            let mut found = Vec::new();
            let _ = polyhrome_provider_bandcamp::BandcampProvider::new().search(&q3, &mut |b| found.extend(b)).await;
            found
        }))
    });
    let mut out = Vec::new();
    if let Some(Ok(Ok(list))) = match sc { Some(h) => Some(h.await), None => None } {
        out.extend(list.into_iter().map(to_track));
    }
    if let Some(Ok(Ok(list))) = match yt { Some(h) => Some(h.await), None => None } {
        out.extend(list.into_iter().map(to_track));
    }
    if let Some(Ok(Some(list))) = match bc { Some(h) => Some(h.await), None => None } {
        out.extend(list.into_iter().map(to_track));
    }
    if out.is_empty() {
        anyhow::bail!("ничего не нашлось");
    }
    Ok(out)
}

/// Whether the stream of (source, id) resolves now (cached like a play's resolve).
pub(crate) async fn resolves(source: &str, id: &str) -> bool {
    resolve(source, id, false).await.is_ok()
}

async fn resolve(source: &str, id: &str, fresh: bool) -> anyhow::Result<Resolved> {
    let key = format!("{source}:{id}");
    if !fresh {
        if let Some(r) = RESOLVED.lock().unwrap().get(&key).filter(|r| r.at.elapsed() < FRESH_FOR).cloned() {
            return Ok(r);
        }
    }
    let r = match source {
        "youtube" => {
            anyhow::ensure!(
                (6..=20).contains(&id.len()) && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'),
                "bad youtube id"
            );
            let (url, ua, _ext, loudness_db) = polyhrome_provider_youtube::stream_source_with_loudness(id).await?;
            if let Some(ldb) = loudness_db {
                // InnerTube loudnessDb is how many dB the video sits ABOVE YouTube's target:
                // negate it to get the playback gain adjustment.
                put_loudness_gain(key.clone(), -ldb);
            }
            Resolved { url, user_agent: Some(ua), hls: false, at: Instant::now() }
        }
        "bandcamp" => {
            anyhow::ensure!(https_host(id).is_some_and(|h| host_is(&h, "bandcamp.com")), "bad bandcamp url");
            use polyhrome_shared::Provider;
            let id2 = id.to_string();
            let s = on_local(move || async move { polyhrome_provider_bandcamp::BandcampProvider::new().get_stream_url(&id2).await })
                .await
                .ok_or_else(|| anyhow::anyhow!("Bandcamp недоступен"))??;
            Resolved { url: s.url, user_agent: None, hls: false, at: Instant::now() }
        }
        _ => {
            anyhow::ensure!(
                https_host(id).is_some_and(|h| h == "soundcloud.com" || h == "m.soundcloud.com")
                    || (!id.is_empty() && id.len() <= 20 && id.chars().all(|c| c.is_ascii_digit())),
                "bad soundcloud id"
            );
            let (url, hls) = polyhrome_provider_soundcloud::stream_source(id).await?;
            Resolved { url, user_agent: None, hls, at: Instant::now() }
        }
    };
    RESOLVED.lock().unwrap().insert(key, r.clone());
    Ok(r)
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

async fn aac_layout(playlist_url: &str, init: &str, segments: &[String]) -> Option<std::sync::Arc<AacLayout>> {
    if let Some(l) = AAC_LAYOUTS.lock().unwrap_or_else(|p| p.into_inner()).get(playlist_url).filter(|l| l.at.elapsed() < FRESH_FOR) {
        return Some(l.clone());
    }
    if segments.is_empty() {
        return None;
    }
    let init = HTTP.get(init).send().await.ok().filter(|r| r.status().is_success())?.bytes().await.ok()?;
    let remux = polyhrome_provider_soundcloud::adts::Remux::new(&init)?;
    // Each segment's moof sits in its first KB: fetch just that, all at once.
    let head = |u: String, n: usize| async move {
        let r = HTTP.get(&u).header(reqwest::header::RANGE, format!("bytes=0-{}", n - 1)).send().await.ok()?;
        if !r.status().is_success() {
            return None;
        }
        r.bytes().await.ok()
    };
    let heads = futures_util::future::join_all(segments.iter().map(|u| head(u.clone(), 16 * 1024))).await;
    let mut starts = Vec::with_capacity(segments.len() + 1);
    let mut total = 0u64;
    for (u, h) in segments.iter().zip(heads) {
        let mut len = h.as_deref().and_then(|h| remux.segment_len(h));
        if len.is_none() {
            // A bigger moof than usual: the whole segment then.
            len = head(u.clone(), 4 * 1024 * 1024).await.as_deref().and_then(|h| remux.segment_len(h));
        }
        starts.push(total);
        total += len? as u64;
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
    map.insert(playlist_url.to_string(), l.clone());
    Some(l)
}

/// `bytes=a-` / `bytes=a-b` → (a, b inclusive), clamped to `total`. None = unsatisfiable.
fn byte_range(range: Option<&str>, total: u64) -> Option<(u64, u64)> {
    let Some(r) = range.and_then(|r| r.trim().strip_prefix("bytes=")) else { return Some((0, total.checked_sub(1)?)) };
    let (a, b) = r.split(',').next()?.split_once('-')?;
    let (a, b) = match (a.trim(), b.trim()) {
        ("", n) => {
            let n: u64 = n.parse().ok()?; // the last n bytes
            (total.saturating_sub(n), total - 1)
        }
        (a, "") => (a.parse().ok()?, total.checked_sub(1)?),
        (a, b) => (a.parse().ok()?, b.parse::<u64>().ok()?.min(total.checked_sub(1)?)),
    };
    (a <= b && a < total).then_some((a, b))
}

async fn serve_aac(mut sock: TcpStream, l: &AacLayout, range: Option<&str>, mut tee: Option<Tee>) -> anyhow::Result<()> {
    let total = *l.starts.last().unwrap_or(&0);
    let Some((from, to)) = byte_range(range, total) else {
        sock.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nConnection: close\r\n\r\n").as_bytes()).await?;
        return Ok(());
    };
    let head = if range.is_some() {
        format!("HTTP/1.1 206 Partial Content\r\nContent-Type: audio/aac\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{to}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n", to - from + 1)
    } else {
        format!("HTTP/1.1 200 OK\r\nContent-Type: audio/aac\r\nContent-Length: {total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    };
    sock.write_all(head.as_bytes()).await?;
    // Only the whole file can fill the cache.
    if from != 0 || to + 1 != total {
        tee = None;
    }
    let first = l.starts.partition_point(|&s| s <= from).saturating_sub(1);
    let mut complete = true;
    for i in first..l.segments.len() {
        let (s, e) = (l.starts[i], l.starts[i + 1]);
        if s > to {
            break;
        }
        let cached = if i == 0 { seg0_get(&l.playlist_url) } else { None };
        let adts = match cached {
            Some(v) => v,
            None => {
                let raw = match HTTP.get(&l.segments[i]).send().await {
                    Ok(resp) if resp.status().is_success() => resp.bytes().await.ok(),
                    _ => None,
                };
                let Some(raw) = raw else {
                    complete = false;
                    break;
                };
                l.remux.segment(&raw)
            }
        };
        if adts.len() as u64 != e - s {
            complete = false; // the segment changed under us: stop rather than send garbage
            break;
        }
        let a = from.saturating_sub(s) as usize;
        let b = ((to + 1).min(e) - s) as usize;
        if sock.write_all(&adts[a..b]).await.is_err() {
            return Ok(()); // the player hung up (seek / stop); the tee is dropped
        }
        if let Some(t) = tee.as_mut() {
            t.write(&adts);
        }
    }
    if let Some(t) = tee.take() {
        t.finish(complete);
    }
    Ok(())
}

/// When the source won't give this track (SoundCloud Go+ preview only, a blocked or
/// removed video — what imported playlists and recommendations used to skip as
/// «недоступен»), the same song from the other service, matched by title + artist +
/// length as on import. None = play it as is.
async fn substitute(source: &str, id: &str) -> Option<(String, String)> {
    let key = format!("{source}:{id}");
    if let Some(s) = SUBST.lock().unwrap_or_else(|p| p.into_inner()).get(&key).cloned() {
        return Some(s);
    }
    if resolve(source, id, false).await.is_ok() {
        return None;
    }
    let (title, artist, dur) = META.lock().unwrap_or_else(|p| p.into_inner()).get(&key).cloned()?;
    for t in super::import::alternatives(&title, &artist, dur, (source, id)).await {
        if resolve(&t.source, &t.id, false).await.is_ok() {
            SUBST.lock().unwrap_or_else(|p| p.into_inner()).insert(key, (t.source.clone(), t.id.clone()));
            return Some((t.source, t.id));
        }
    }
    None
}

async fn serve(mut sock: TcpStream) -> anyhow::Result<()> {
    // Read the request head (small: one GET line + headers).
    let mut buf = Vec::with_capacity(2048);
    let mut tmp = [0u8; 1024];
    while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
        let n = sock.read(&mut tmp).await?;
        if n == 0 || buf.len() > 16 * 1024 {
            return Ok(());
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    let head = String::from_utf8_lossy(&buf).to_string();
    let mut lines = head.lines();
    let path = lines.next().and_then(|l| l.split_whitespace().nth(1)).unwrap_or("/").to_string();
    let headers: Vec<(String, String)> = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_string()))
        .collect();
    let range = headers.iter().find(|(k, _)| k == "range").map(|(_, v)| v.clone());
    let no_cache = headers.iter().any(|(k, _)| k == "x-poly-nocache");
    let prewarm = headers.iter().any(|(k, _)| k == "x-poly-prewarm");

    let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
    let route = parts.first().copied().unwrap_or("");
    let (Some(&tok), Some(source), Some(id)) = (parts.get(1), parts.get(2), parts.get(3).and_then(|h| unhex(h))) else {
        sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    };
    if tok != PROXY_TOKEN.as_str() {
        sock.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }
    let source = source.to_string();

    if route == "l" {
        let gain = loudness_gain_for(&source, &id).await;
        let body = match gain {
            Some(g) => format!("{{\"gain_db\":{g:.3}}}"),
            None => "{\"gain_db\":null}".to_string(),
        };
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        sock.write_all(resp.as_bytes()).await?;
        return Ok(());
    }
    if route != "t" {
        sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }
    if prewarm {
        let gain = prewarm_track(&source, &id).await;
        let gain_hdr = gain.map(|g| format!("X-Poly-Gain-Db: {g:.3}\r\n")).unwrap_or_default();
        let resp = format!("HTTP/1.1 204 No Content\r\n{gain_hdr}Content-Length: 0\r\nConnection: close\r\n\r\n");
        sock.write_all(resp.as_bytes()).await?;
        return Ok(());
    }

    // A file imported from the phone: its id is the path inside the app's import dir.
    if source == "local" {
        // Canonicalize both sides first: `imported/../x` would otherwise pass a plain
        // `starts_with` and let the proxy read any file the app can.
        let root = OFFLINE_DIR.get().and_then(|d| d.parent()).map(|r| r.join("imported"));
        let ok = root
            .and_then(|r| std::fs::canonicalize(r).ok())
            .zip(std::fs::canonicalize(&id).ok())
            .filter(|(root, path)| path.starts_with(root) && path.is_file());
        if let Some((_, path)) = ok {
            return serve_file(sock, &path, range.as_deref()).await;
        }
        sock.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    }

    // Downloaded for offline: serve the file (with Range, so seeking works).
    if let Some(file) = offline_file(&source, &id) {
        return serve_file(sock, &file, range.as_deref()).await;
    }
    if let Some(file) = cache_file(&source, &id) {
        touch(&file);
        return serve_file(sock, &file, range.as_deref()).await;
    }
    // Only a request for the whole file from byte 0 can fill the cache.
    let whole = range.as_deref().is_none_or(|r| r.trim() == "bytes=0-");
    let mut tee = if whole && !no_cache { Tee::open(&source, &id) } else { None };
    // The cache keeps the original key: next time it plays from disk under it.
    let (source, id) = substitute(&source, &id).await.unwrap_or((source, id));

    if source == "youtube" {
        return serve_chunked(sock, &source, &id, range.as_deref(), tee).await;
    }

    for attempt in 0..2 {
        let r = match resolve(&source, &id, attempt > 0).await {
            Ok(r) => r,
            Err(e) => {
                let msg = e.to_string();
                let resp = format!("HTTP/1.1 502 Bad Gateway\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{msg}", msg.len());
                sock.write_all(resp.as_bytes()).await?;
                return Ok(());
            }
        };
        if r.hls {
            // The player opened a plain URL, so it expects one MP3 stream: stitch the
            // playlist's segments into it (no Range — ExoPlayer seeks MP3 by bitrate).
            let playlist = match HTTP.get(&r.url).send().await {
                Ok(resp) if resp.status().is_success() => resp.text().await.unwrap_or_default(),
                _ if attempt == 0 => continue,
                _ => String::new(),
            };
            let (init, segments) = polyhrome_provider_soundcloud::adts::playlist(&playlist, &r.url);
            let segments: Vec<String> = segments.into_iter().filter(|u| https_host(u).is_some()).collect();
            // AAC in fragmented MP4 (most SoundCloud tracks since late 2026): rewritten
            // as one ADTS stream, a whole segment at a time.
            if let Some(init) = init.filter(|u| https_host(u).is_some()) {
                let Some(layout) = aac_layout(&r.url, &init, &segments).await else {
                    if attempt == 0 {
                        continue;
                    }
                    sock.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
                    return Ok(());
                };
                return serve_aac(sock, &layout, range.as_deref(), tee).await;
            }
            sock.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nConnection: close\r\n\r\n").await?;
            let mut complete = !segments.is_empty();
            'segs: for seg in segments {
                let Ok(resp) = HTTP.get(&seg).send().await else {
                    complete = false;
                    break;
                };
                if !resp.status().is_success() {
                    complete = false;
                    break;
                }
                let mut body = resp.bytes_stream();
                while let Some(chunk) = body.next().await {
                    let Ok(chunk) = chunk else {
                        complete = false;
                        break 'segs;
                    };
                    if sock.write_all(&chunk).await.is_err() {
                        return Ok(()); // the player hung up (seek / stop); the tee is dropped
                    }
                    if let Some(t) = tee.as_mut() {
                        t.write(&chunk);
                    }
                }
            }
            if let Some(t) = tee.take() {
                t.finish(complete);
            }
            return Ok(());
        }
        let mut req = HTTP.get(&r.url);
        if let Some(ua) = &r.user_agent {
            req = req.header(reqwest::header::USER_AGENT, ua);
        }
        if let Some(rg) = &range {
            req = req.header(reqwest::header::RANGE, rg);
        }
        let up = match req.send().await {
            Ok(up) => up,
            Err(_) if attempt == 0 => continue,
            Err(e) => return Err(e.into()),
        };
        let status = up.status();
        if (status.as_u16() == 403 || status.as_u16() == 410) && attempt == 0 {
            continue; // expired: resolve again
        }
        let mut headers = format!("HTTP/1.1 {} {}\r\n", status.as_u16(), status.canonical_reason().unwrap_or(""));
        for name in ["content-type", "content-length", "content-range"] {
            if let Some(v) = up.headers().get(name).and_then(|v| v.to_str().ok()) {
                headers.push_str(&format!("{name}: {v}\r\n"));
            }
        }
        headers.push_str("Accept-Ranges: bytes\r\nConnection: close\r\n\r\n");
        sock.write_all(headers.as_bytes()).await?;
        // Whole file expected: 200 + Content-Length, or 206 for "bytes 0-…/total".
        let expect = match status.as_u16() {
            200 => up.content_length(),
            206 => up
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .filter(|v| v.trim_start().starts_with("bytes 0-"))
                .and_then(|v| v.rsplit_once('/'))
                .and_then(|(_, t)| t.trim().parse::<u64>().ok()),
            _ => None,
        };
        let mut got = 0u64;
        let mut body = up.bytes_stream();
        while let Some(chunk) = body.next().await {
            let chunk = chunk?;
            if sock.write_all(&chunk).await.is_err() {
                return Ok(()); // the player closed the connection (seek / stop)
            }
            got += chunk.len() as u64;
            if let Some(t) = tee.as_mut() {
                t.write(&chunk);
            }
        }
        if let Some(t) = tee.take() {
            t.finish(expect.is_some_and(|n| n == got && n > 0));
        }
        return Ok(());
    }
    Ok(())
}

async fn local_imported_path(id: &str) -> Option<std::path::PathBuf> {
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
    if offline_file(source, id).is_some() || cache_file(source, id).is_some() {
        return loudness_gain_for(source, id).await;
    }
    let (eff_s, eff_i) = substitute(source, id).await.unwrap_or_else(|| (source.to_string(), id.to_string()));
    let eff_key = format!("{eff_s}:{eff_i}");
    let Ok(r) = resolve(&eff_s, &eff_i, false).await else {
        return None;
    };
    if eff_s == "youtube" {
        if chunk0_get(&eff_key).is_none() {
            let mut req = HTTP.get(&r.url).header(reqwest::header::RANGE, "bytes=0-1048575");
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
                            if let Ok(Ok(bytes)) = tokio::time::timeout(Duration::from_secs(6), up.bytes()).await {
                                if !bytes.is_empty() {
                                    chunk0_put(eff_key.clone(), total, ctype, bytes.to_vec());
                                }
                            }
                        }
                    }
                }
            }
        }
    } else if r.hls {
        if let Ok(Ok(resp)) = tokio::time::timeout(Duration::from_secs(5), HTTP.get(&r.url).send()).await {
            if resp.status().is_success() {
                if let Ok(playlist) = resp.text().await {
                    let (init, segments) = polyhrome_provider_soundcloud::adts::playlist(&playlist, &r.url);
                    let segments: Vec<String> = segments.into_iter().filter(|u| https_host(u).is_some()).collect();
                    if let Some(init) = init.filter(|u| https_host(u).is_some()) {
                        if let Some(layout) = aac_layout(&r.url, &init, &segments).await {
                            if seg0_get(&layout.playlist_url).is_none() && !layout.segments.is_empty() {
                                if let Ok(Ok(seg_resp)) = tokio::time::timeout(Duration::from_secs(5), HTTP.get(&layout.segments[0]).send()).await {
                                    if seg_resp.status().is_success() {
                                        if let Ok(seg_bytes) = seg_resp.bytes().await {
                                            let adts = layout.remux.segment(&seg_bytes);
                                            if adts.len() as u64 == layout.starts[1] - layout.starts[0] {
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

/// googlevideo throttles one open-ended GET to about playback speed and drops it
/// mid-body now and then (ExoPlayer then fails with EOFException, typically right after a
/// seek), so YouTube is fetched in bounded 1 MiB ranges — as the desktop core and yt-dlp
/// do. A dropped piece is re-requested from the exact byte; 403/410 re-resolves the URL.
async fn serve_chunked(mut sock: TcpStream, source: &str, id: &str, range: Option<&str>, mut tee: Option<Tee>) -> anyhow::Result<()> {
    const CHUNK: u64 = 1 << 20;
    const TRIES: u32 = 4;
    // "bytes=S-" or "bytes=S-E"; no header means the whole file.
    let parsed = match range {
        None => Some((0, None)),
        Some(rg) => rg.trim().strip_prefix("bytes=").and_then(|v| v.split_once('-')).and_then(|(a, b)| {
            let a = a.trim().parse::<u64>().ok()?;
            let b = b.trim();
            Some((a, if b.is_empty() { None } else { Some(b.parse::<u64>().ok()?) }))
        }),
    };
    let Some((start, want_end)) = parsed else {
        sock.write_all(b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
        return Ok(());
    };
    let mut r = match resolve(source, id, false).await {
        Ok(r) => r,
        Err(e) => {
            let msg = e.to_string();
            let resp = format!("HTTP/1.1 502 Bad Gateway\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{msg}", msg.len());
            sock.write_all(resp.as_bytes()).await?;
            return Ok(());
        }
    };
    let mut pos = start;
    let mut end = want_end; // known after the first piece
    let mut head_sent = false;
    let mut fails = 0;

    if pos == 0 {
        if let Some((total, ctype, cached)) = chunk0_get(&format!("{source}:{id}")) {
            let last = want_end.unwrap_or(total - 1).min(total - 1);
            end = Some(last);
            let len = last + 1 - start;
            let head = if range.is_some() {
                format!("HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nContent-Range: bytes {start}-{last}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
            } else {
                format!("HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
            };
            sock.write_all(head.as_bytes()).await?;
            head_sent = true;
            let take_n = cached.len().min(len as usize);
            if sock.write_all(&cached[..take_n]).await.is_err() {
                return Ok(());
            }
            pos += take_n as u64;
            if let Some(t) = tee.as_mut() {
                t.write(&cached[..take_n]);
            }
        }
    }

    while end.is_none_or(|e| pos <= e) {
        if fails >= TRIES {
            break;
        }
        let to = end.map_or(pos + CHUNK - 1, |e| e.min(pos + CHUNK - 1));
        let mut req = HTTP.get(&r.url).header(reqwest::header::RANGE, format!("bytes={pos}-{to}"));
        if let Some(ua) = &r.user_agent {
            req = req.header(reqwest::header::USER_AGENT, ua);
        }
        let up = match req.send().await {
            Ok(up) => up,
            Err(_) => {
                fails += 1;
                continue;
            }
        };
        let code = up.status().as_u16();
        if code == 403 || code == 410 || up.status().is_server_error() {
            fails += 1;
            if let Ok(fresh) = resolve(source, id, true).await {
                r = fresh;
            }
            continue;
        }
        if !head_sent {
            let total = up
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .and_then(|v| v.rsplit_once('/'))
                .and_then(|(_, t)| t.trim().parse::<u64>().ok());
            let (Some(total), 206) = (total, code) else {
                // Range ignored (200), 416 past the end, other errors: hand it over as is.
                let mut headers = format!("HTTP/1.1 {} {}\r\n", code, up.status().canonical_reason().unwrap_or(""));
                for name in ["content-type", "content-length", "content-range"] {
                    if let Some(v) = up.headers().get(name).and_then(|v| v.to_str().ok()) {
                        headers.push_str(&format!("{name}: {v}\r\n"));
                    }
                }
                headers.push_str("Accept-Ranges: bytes\r\nConnection: close\r\n\r\n");
                sock.write_all(headers.as_bytes()).await?;
                let mut body = up.bytes_stream();
                while let Some(Ok(chunk)) = body.next().await {
                    if sock.write_all(&chunk).await.is_err() {
                        break;
                    }
                }
                return Ok(());
            };
            let last = want_end.unwrap_or(total - 1).min(total - 1);
            end = Some(last);
            let ctype = up.headers().get("content-type").and_then(|v| v.to_str().ok()).unwrap_or("audio/mp4").to_string();
            let len = last + 1 - start;
            let head = if range.is_some() {
                format!("HTTP/1.1 206 Partial Content\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nContent-Range: bytes {start}-{last}/{total}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
            } else {
                format!("HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
            };
            sock.write_all(head.as_bytes()).await?;
            head_sent = true;
        }
        let before = pos;
        let mut body = up.bytes_stream();
        while let Some(chunk) = body.next().await {
            let Ok(chunk) = chunk else { break }; // dropped mid-piece: re-request from `pos`
            if sock.write_all(&chunk).await.is_err() {
                return Ok(()); // the player hung up (seek / stop)
            }
            pos += chunk.len() as u64;
            if let Some(t) = tee.as_mut() {
                t.write(&chunk);
            }
        }
        if pos > to {
            fails = 0;
        } else if pos == before {
            fails += 1;
        }
    }
    if !head_sent {
        sock.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await?;
    }
    if let Some(t) = tee.take() {
        t.finish(start == 0 && head_sent && end.is_some_and(|e| pos == e + 1));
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
            if source == "youtube" {
                polyhrome_provider_youtube::artist_profile(&name).await
            } else {
                polyhrome_provider_soundcloud::artist_profile(seed_id.as_deref(), &name).await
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
    Ok(())
}

fn offline_path(source: &str, id: &str) -> Option<std::path::PathBuf> {
    Some(OFFLINE_DIR.get()?.join(format!("{}.audio", hex(&format!("{source}:{id}")))))
}

fn offline_file(source: &str, id: &str) -> Option<std::path::PathBuf> {
    offline_path(source, id).filter(|p| p.metadata().map(|m| m.len() > 0).unwrap_or(false))
}

pub fn is_downloaded(source: String, id: String) -> bool {
    offline_file(&source, &id).is_some()
}

/// Downloads the whole track for offline listening (through the proxy itself, so
/// HLS / YouTube are handled the same way playback does).
pub async fn download(source: String, id: String) -> anyhow::Result<()> {
    let path = offline_path(&source, &id).ok_or_else(|| anyhow::anyhow!("папка загрузок не задана"))?;
    if offline_file(&source, &id).is_some() {
        return Ok(());
    }
    if let Some(cached) = cache_file(&source, &id) {
        if std::fs::rename(&cached, &path).is_ok() {
            return Ok(());
        }
    }
    let url = proxy_url(&source, &id);
    let tmp = path.with_extension("part");
    RT.spawn(async move {
        let resp = HTTP.get(&url).header("X-Poly-NoCache", "1").send().await?;
        if !resp.status().is_success() {
            anyhow::bail!("HTTP {}", resp.status());
        }
        let mut f = tokio::fs::File::create(&tmp).await?;
        let mut body = resp.bytes_stream();
        while let Some(chunk) = body.next().await {
            f.write_all(&chunk?).await?;
        }
        f.flush().await?;
        drop(f);
        tokio::fs::rename(&tmp, &path).await?;
        Ok(())
    })
    .await?
}

pub fn remove_download(source: String, id: String) {
    if let Some(p) = offline_path(&source, &id) {
        let _ = std::fs::remove_file(p);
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

fn cache_path(source: &str, id: &str) -> Option<std::path::PathBuf> {
    Some(cache_dir()?.join(format!("{}.audio", hex(&format!("{source}:{id}")))))
}

fn cache_file(source: &str, id: &str) -> Option<std::path::PathBuf> {
    cache_path(source, id).filter(|p| p.metadata().map(|m| m.len() > 0).unwrap_or(false))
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
}

impl Tee {
    fn open(source: &str, id: &str) -> Option<Tee> {
        if !CACHE_ON.load(std::sync::atomic::Ordering::Relaxed) {
            return None;
        }
        let dst = cache_path(source, id)?;
        std::fs::create_dir_all(dst.parent()?).ok()?;
        let n = TEE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let tmp = dst.with_extension(format!("part{n}"));
        let file = std::fs::File::create(&tmp).ok()?;
        Some(Tee { file: Some(file), tmp, dst })
    }

    fn write(&mut self, b: &[u8]) {
        use std::io::Write;
        if let Some(f) = self.file.as_mut() {
            if f.write_all(b).is_err() {
                self.file = None; // disk full etc.: keep playing, just don't cache
            }
        }
    }

    fn finish(mut self, complete: bool) {
        if let Some(f) = self.file.take() {
            drop(f);
            if complete && std::fs::rename(&self.tmp, &self.dst).is_ok() {
                evict_cache();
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

fn evict_cache() {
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
            total -= len;
        }
    }
}

/// Cache size limit in megabytes (0 = no limit); trims the cache right away.
pub fn set_cache_limit_mb(mb: u64) {
    CACHE_LIMIT.store(mb * 1024 * 1024, std::sync::atomic::Ordering::Relaxed);
    std::thread::spawn(evict_cache); // walks the whole cache folder: not on the start path
}

/// (number of cached tracks, total megabytes)
pub fn cache_size() -> (u32, f64) {
    let files = cache_entries();
    (files.len() as u32, files.iter().map(|f| f.1).sum::<u64>() as f64 / 1_048_576.0)
}

pub fn clear_cache() {
    for (path, _, _) in cache_entries() {
        let _ = std::fs::remove_file(path);
    }
}

/// Stream quality cap in kbit/s (0 = best available). Applies to YouTube (the only
/// source offering several bitrates); already resolved URLs are dropped so the next
/// play picks the new quality.
pub fn set_stream_quality(max_kbps: u32) {
    polyhrome_provider_youtube::set_max_audio_kbps(max_kbps);
    RESOLVED.lock().unwrap().retain(|k, _| !k.starts_with("youtube:"));
}

async fn serve_file(mut sock: TcpStream, file: &std::path::Path, range: Option<&str>) -> anyhow::Result<()> {
    use tokio::io::AsyncSeekExt;
    let mut f = tokio::fs::File::open(file).await?;
    let len = f.metadata().await?.len();
    let (start, end) = range
        .and_then(|r| r.strip_prefix("bytes="))
        .and_then(|r| r.split_once('-'))
        .map(|(a, b)| (a.parse::<u64>().unwrap_or(0), b.parse::<u64>().ok().filter(|e| *e < len).unwrap_or(len.saturating_sub(1))))
        .unwrap_or((0, len.saturating_sub(1)));
    let start = start.min(len);
    let count = end.saturating_sub(start) + 1;
    let head = if range.is_some() {
        format!("HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mpeg\r\nContent-Length: {count}\r\nContent-Range: bytes {start}-{end}/{len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    } else {
        format!("HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: {len}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    };
    sock.write_all(head.as_bytes()).await?;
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
async fn on_local<T, F, Fut>(f: F) -> Option<T>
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

/// A playable track from a shared link (source + id + what the link showed).
/// The link comes from anyone, and SoundCloud/Bandcamp ids are URLs the core fetches,
/// so only real ids of the three services pass (no requests to arbitrary hosts or the
/// local network); the cover only from the services' image CDNs.
pub fn track_from_link(source: String, id: String, title: String, artist: String, artwork: Option<String>) -> anyhow::Result<Track> {
    let ok = match source.as_str() {
        "youtube" => (6..=20).contains(&id.len()) && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'),
        "soundcloud" => https_host(&id).is_some_and(|h| h == "soundcloud.com" || h == "m.soundcloud.com"),
        "bandcamp" => https_host(&id).is_some_and(|h| host_is(&h, "bandcamp.com")),
        _ => false,
    };
    anyhow::ensure!(ok, "bad track link");
    const ART_HOSTS: [&str; 7] = [
        "ytimg.com",
        "googleusercontent.com",
        "sndcdn.com",
        "bcbits.com",
        "ggpht.com",
        "mzstatic.com",
        "dzcdn.net",
    ];
    let artwork = artwork.filter(|a| https_host(a).is_some_and(|h| ART_HOSTS.iter().any(|d| host_is(&h, d))));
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
    url.to_string()
}

#[cfg(test)]
mod art_tests {
    use super::{byte_range, hires_art};

    #[test]
    fn upgrades_cdn_sizes() {
        assert_eq!(hires_art("https://i1.sndcdn.com/artworks-abc-large.jpg"), "https://i1.sndcdn.com/artworks-abc-t500x500.jpg");
        assert_eq!(byte_range(None, 100), Some((0, 99)));
        assert_eq!(byte_range(Some("bytes=0-"), 100), Some((0, 99)));
        assert_eq!(byte_range(Some("bytes=40-"), 100), Some((40, 99)));
        assert_eq!(byte_range(Some("bytes=40-59"), 100), Some((40, 59)));
        assert_eq!(byte_range(Some("bytes=90-500"), 100), Some((90, 99)));
        assert_eq!(byte_range(Some("bytes=-10"), 100), Some((90, 99)));
        assert_eq!(byte_range(Some("bytes=100-"), 100), None);
        assert_eq!(hires_art("https://lh3.googleusercontent.com/xyz=w120-h120-l90-rj"), "https://lh3.googleusercontent.com/xyz=w800-h800-l90-rj");
        assert_eq!(hires_art("https://i.ytimg.com/vi/abc/mqdefault.jpg"), "https://i.ytimg.com/vi/abc/hqdefault.jpg");
        assert_eq!(hires_art("https://f4.bcbits.com/img/a123_7.jpg"), "https://f4.bcbits.com/img/a123_16.jpg");
        assert_eq!(hires_art("https://example.com/a-large.jpg"), "https://example.com/a-large.jpg");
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

/// The shared HTTP client (for modules next to this one).
pub(crate) fn http() -> &'static reqwest::Client {
    &HTTP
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
