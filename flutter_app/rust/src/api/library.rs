//! The listener's own data, backed by the same engine/SQLite the old app uses:
//! favourites, «Моя волна» built from them, and song lyrics (LRCLIB, cached).

use crate::local_tags::{cover_path, read_tags, save_cover};
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard, OnceLock};

use polyhrome_engine::{Config, Engine};
use polyhrome_shared::SearchCandidate;
use rand::seq::SliceRandom;

use super::core::{related, to_track, trending, Track};

static ENGINE: OnceLock<Mutex<Engine>> = OnceLock::new();
static DATA_DIR: OnceLock<PathBuf> = OnceLock::new();

/// Opens (or creates) the library under the app's data dir. Call once at start-up.
pub fn init_library(data_dir: String) -> anyhow::Result<()> {
    if ENGINE.get().is_some() {
        return Ok(());
    }
    let dir = PathBuf::from(&data_dir);
    let engine = Engine::open(Config {
        repo_root: dir.clone(),
        data_dir: dir.clone(),
        library_dir: dir.join("library"),
    })?;
    let _ = DATA_DIR.set(dir);
    let _ = ENGINE.set(Mutex::new(engine));
    Ok(())
}

fn engine() -> anyhow::Result<MutexGuard<'static, Engine>> {
    let e = ENGINE.get().ok_or_else(|| anyhow::anyhow!("библиотека не открыта"))?;
    Ok(e.lock().unwrap_or_else(std::sync::PoisonError::into_inner))
}

fn candidate(t: &Track) -> SearchCandidate {
    SearchCandidate {
        external_id: t.id.clone(),
        provider_id: t.source.clone(),
        title: t.title.clone(),
        artist: Some(t.artist.clone()).filter(|a| !a.is_empty()),
        duration_sec: Some(t.duration_sec).filter(|d| *d > 0.0),
        channel_or_uploader: None,
        is_live: false,
        thumbnail_url: t.artwork.clone(),
        bitrate_kbps: None,
        codec: None,
        description: None,
    }
}

/// Liked tracks, in custom order (or newest first when no order is saved).
pub fn favorites() -> anyhow::Result<Vec<Track>> {
    let (list, order) = {
        let e = engine()?;
        (e.list_favorites()?, e.get_setting(FAV_ORDER_KEY)?.unwrap_or_default())
    };
    let pos: std::collections::HashMap<String, usize> = order
        .lines()
        .enumerate()
        .map(|(i, l)| (l.to_string(), i))
        .collect();
    let mut tracks: Vec<Track> = list
        .into_iter()
        .map(|f| {
            to_track(SearchCandidate {
                external_id: f.external_id,
                provider_id: f.provider_id,
                title: f.title,
                artist: f.artist,
                duration_sec: f.duration_sec,
                channel_or_uploader: None,
                is_live: false,
                thumbnail_url: f.thumbnail_url,
                bitrate_kbps: None,
                codec: None,
                description: None,
            })
        })
        .collect();
    // Likes newer than the saved order (not in it) stay on top, newest first — the
    // engine lists them that way and the sort is stable; then the arranged ones.
    tracks.sort_by_key(|t| match pos.get(&format!("{}:{}", t.source, t.id)) {
        Some(p) => (1, *p),
        None => (0, 0),
    });
    Ok(tracks)
}

pub fn is_favorite(source: String, id: String) -> anyhow::Result<bool> {
    Ok(engine()?.list_favorites()?.iter().any(|f| f.provider_id == source && f.external_id == id))
}

/// Likes or unlikes; returns the new state.
pub fn toggle_favorite(track: Track) -> anyhow::Result<bool> {
    let e = engine()?;
    let liked = e.list_favorites()?.iter().any(|f| f.provider_id == track.source && f.external_id == track.id);
    if liked {
        e.remove_favorite(&track.source, &track.id)?;
    } else {
        e.add_favorite(&candidate(&track))?;
    }
    Ok(!liked)
}

/// A liked or followed track that can seed the wave.
struct Seed {
    source: String,
    id: String,
}

/// «Моя волна»: what SoundCloud / YouTube Music play after up to four of your
/// liked tracks and up to two tracks by artists you follow (picked at random
/// each time), interleaved, without the seeds themselves. No likes or follows
/// yet → the trending chart.
pub async fn my_wave() -> anyhow::Result<Vec<Track>> {
    let likes = favorites().unwrap_or_default();
    let follows = followed().unwrap_or_default();
    let mut seeds: Vec<Seed> = likes
        .iter()
        .map(|t| Seed { source: t.source.clone(), id: t.id.clone() })
        .collect();
    if !follows.is_empty() && !likes.is_empty() {
        let mut fav_by_artist: HashMap<(&str, &str), &str> = HashMap::new();
        for t in &likes {
            if !t.artist.is_empty() {
                fav_by_artist
                    .entry((t.source.as_str(), t.artist.as_str()))
                    .or_insert(t.id.as_str());
            }
        }
        for a in &follows {
            if !a.name.is_empty() {
                if let Some(&track_id) = fav_by_artist.get(&(a.source.as_str(), a.name.as_str())) {
                    seeds.push(Seed { source: a.source.clone(), id: track_id.to_string() });
                }
            }
        }
    }
    if seeds.is_empty() {
        return trending().await;
    }
    seeds.shuffle(&mut rand::thread_rng());
    seeds.truncate(6);
    let liked: std::collections::HashSet<String> = likes.into_iter().map(|t| format!("{}:{}", t.source, t.id)).collect();
    // One slow source (YouTube behind a block) must not hold the whole home screen.
    let jobs = seeds.into_iter().map(|s| tokio::time::timeout(std::time::Duration::from_secs(6), related(s.source, s.id)));
    let lists: Vec<Vec<Track>> = futures_util::future::join_all(jobs).await.into_iter().filter_map(|r| r.ok()?.ok()).collect();
    let nopes = nope_set();
    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let longest = lists.iter().map(Vec::len).max().unwrap_or(0);
    for i in 0..longest {
        for l in &lists {
            if let Some(t) = l.get(i) {
                let key = format!("{}:{}", t.source, t.id);
                if !liked.contains(&key) && !nopes.contains(&key) && seen.insert(key) {
                    out.push(t.clone());
                }
            }
        }
    }
    if out.is_empty() {
        return trending().await;
    }
    save_wave(&out);
    Ok(out)
}

const WAVE_CACHE_KEY: &str = "wave_cache_v1";

fn save_wave(list: &[Track]) {
    let rows: Vec<_> = list.iter().take(40).map(|t| (&t.source, &t.id, &t.title, &t.artist, &t.artwork, t.duration_sec)).collect();
    if let (Ok(json), Ok(e)) = (serde_json::to_string(&rows), engine()) {
        let _ = e.set_setting(WAVE_CACHE_KEY, &json);
    }
}

/// The last wave, shown at once on start while a fresh one is being collected.
pub fn cached_wave() -> Vec<Track> {
    let (json, nopes) = {
        let Ok(e) = engine() else {
            return Vec::new();
        };
        let Some(json) = e.get_setting(WAVE_CACHE_KEY).ok().flatten() else {
            return Vec::new();
        };
        let nopes: std::collections::HashSet<String> = e
            .get_setting(NOPE_KEY)
            .ok()
            .flatten()
            .map(|s| s.lines().map(str::to_string).collect())
            .unwrap_or_default();
        (json, nopes)
    };
    let rows: Vec<(String, String, String, String, Option<String>, f64)> = serde_json::from_str(&json).unwrap_or_default();
    rows.into_iter()
        .filter(|r| !r.0.is_empty() && !r.1.is_empty() && !nopes.contains(&format!("{}:{}", r.0, r.1)))
        .map(|(source, id, title, artist, artwork, dur)| {
            to_track(SearchCandidate {
                external_id: id,
                provider_id: source,
                title,
                artist: Some(artist).filter(|a| !a.is_empty()),
                duration_sec: Some(dur).filter(|d| *d > 0.0),
                channel_or_uploader: None,
                is_live: false,
                thumbnail_url: artwork,
                bitrate_kbps: None,
                codec: None,
                description: None,
            })
        })
        .collect()
}

#[derive(Debug, Clone)]
pub struct LyricLine {
    pub time_sec: f64,
    pub text: String,
}

#[derive(Debug, Clone)]
pub struct SongLyrics {
    pub plain: String,
    /// Empty when only unsynced text exists.
    pub synced: Vec<LyricLine>,
    pub instrumental: bool,
}

/// Lyrics from LRCLIB (synced when available), cached in the data dir.
pub async fn lyrics(title: String, artist: String, duration_sec: f64) -> anyhow::Result<Option<SongLyrics>> {
    let dir = DATA_DIR.get().cloned().unwrap_or_else(std::env::temp_dir);
    let artist = Some(artist).filter(|a| !a.is_empty());
    let dur = Some(duration_sec)
        .filter(|d| *d > 0.0)
        .or_else(|| lookup_known_duration(&title, artist.as_deref()));
    let found = polyhrome_lyrics::get(&dir, &title, artist.as_deref(), dur).await.map_err(|e| anyhow::anyhow!(e))?;
    Ok(found.map(|l| SongLyrics {
        plain: l.plain,
        synced: l.synced.into_iter().map(|x| LyricLine { time_sec: x.time_sec, text: x.text }).collect(),
        instrumental: l.instrumental,
    }))
}

fn lookup_known_duration(title: &str, artist: Option<&str>) -> Option<f64> {
    let norm = |s: &str| -> String {
        s.to_lowercase()
            .chars()
            .map(|c| if c == 'ё' { 'е' } else { c })
            .filter(|c| c.is_alphanumeric())
            .collect()
    };
    let (qa, qt) = polyhrome_lyrics::clean_query(title, artist);
    let (na, nt) = (norm(&qa), norm(&qt));
    if nt.is_empty() {
        return None;
    }
    let matches_meta = |cand_title: &str, cand_artist: Option<&str>| -> bool {
        let (ca, ct) = polyhrome_lyrics::clean_query(cand_title, cand_artist);
        norm(&ct) == nt && (na.is_empty() || norm(&ca) == na)
    };
    if let Ok(e) = engine() {
        if let Ok(favs) = e.list_favorites() {
            for f in favs {
                if let Some(d) = f.duration_sec.filter(|&d| d > 0.0) {
                    if matches_meta(&f.title, f.artist.as_deref()) {
                        return Some(d);
                    }
                }
            }
        }
    }
    if let Ok(lists) = load_playlists() {
        for p in lists {
            for t in p.tracks {
                let ta = (!t.artist.is_empty()).then_some(t.artist.as_str());
                if matches_meta(&t.title, ta) {
                    if t.duration_sec > 0.0 {
                        return Some(t.duration_sec);
                    }
                    if t.source == "local" {
                        let file = std::path::Path::new(&t.id);
                        if file.is_file() {
                            if let Some(d) = read_tags(file).duration_sec {
                                return Some(d);
                            }
                        }
                    }
                }
            }
        }
    }
    for t in cached_wave() {
        let ta = (!t.artist.is_empty()).then_some(t.artist.as_str());
        if t.duration_sec > 0.0 && matches_meta(&t.title, ta) {
            return Some(t.duration_sec);
        }
    }
    None
}

// ───────────────────────── playlists & stats (stored as JSON in the engine's settings)
// Streamed tracks aren't rows in the library table, so the Flutter app keeps its own
// playlists of tracks (source + id + display data) and its own listen counter.

use std::collections::HashMap;

const PLAYLISTS_KEY: &str = "flutter_playlists_v1";
const STATS_KEY: &str = "flutter_listens_v1";
const BANNER_KEY: &str = "profile_banner_v1";

#[derive(Debug, Clone)]
pub struct PlaylistInfo {
    pub id: String,
    pub name: String,
    pub tracks: Vec<Track>,
}

fn enc(t: &Track) -> String {
    [t.source.as_str(), t.id.as_str(), t.title.as_str(), t.artist.as_str(), t.artwork.as_deref().unwrap_or(""), &t.duration_sec.to_string()]
        .iter()
        // Strip every separator the storage format uses (fields, records, lines), so a
        // title containing one can't split or forge a record.
        .map(|f| f.replace(['\u{1f}', '\u{1e}', '\n', '\r'], " "))
        .collect::<Vec<_>>()
        .join("\u{1f}")
}

fn dec(s: &str) -> Option<Track> {
    let f: Vec<&str> = s.split('\u{1f}').collect();
    if f.len() < 6 {
        return None;
    }
    Some(to_track(SearchCandidate {
        provider_id: f[0].into(),
        external_id: f[1].into(),
        title: f[2].into(),
        artist: Some(f[3].to_string()).filter(|a| !a.is_empty()),
        thumbnail_url: Some(f[4].to_string()).filter(|a| !a.is_empty()),
        duration_sec: f[5].parse().ok().filter(|d: &f64| *d > 0.0),
        channel_or_uploader: None,
        is_live: false,
        bitrate_kbps: None,
        codec: None,
        description: None,
    }))
}

/// Stored as lines: `id\x1ename\x1etrack\x1etrack…`.
fn load_playlists() -> anyhow::Result<Vec<PlaylistInfo>> {
    let raw = engine()?.get_setting(PLAYLISTS_KEY)?.unwrap_or_default();
    Ok(raw
        .lines()
        .filter_map(|l| {
            let mut parts = l.split('\u{1e}');
            let id = parts.next()?.to_string();
            let name = parts.next()?.to_string();
            Some(PlaylistInfo { id, name, tracks: parts.filter_map(dec).collect() })
        })
        .collect())
}

fn save_playlists(list: &[PlaylistInfo]) -> anyhow::Result<()> {
    let raw = list
        .iter()
        .map(|p| {
            let mut v = vec![p.id.clone(), p.name.replace(['\u{1f}', '\u{1e}', '\n', '\r'], " ")];
            v.extend(p.tracks.iter().map(enc));
            v.join("\u{1e}")
        })
        .collect::<Vec<_>>()
        .join("\n");
    engine()?.set_setting(PLAYLISTS_KEY, &raw)?;
    Ok(())
}

pub fn playlists() -> anyhow::Result<Vec<PlaylistInfo>> {
    Ok(load_playlists()?.into_iter().filter(|p| p.id != IMPORTED_ID).collect())
}

pub fn create_playlist(name: String) -> anyhow::Result<PlaylistInfo> {
    let mut list = load_playlists()?;
    let p = PlaylistInfo {
        id: format!("p{}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0)),
        name: name.trim().to_string(),
        tracks: Vec::new(),
    };
    list.push(p.clone());
    save_playlists(&list)?;
    Ok(p)
}

pub fn delete_playlist(id: String) -> anyhow::Result<()> {
    let mut list = load_playlists()?;
    list.retain(|p| p.id != id);
    save_playlists(&list)
}

pub fn add_to_playlist(id: String, track: Track) -> anyhow::Result<()> {
    let mut list = load_playlists()?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        if !p.tracks.iter().any(|t| t.source == track.source && t.id == track.id) {
            p.tracks.push(track);
        }
    }
    save_playlists(&list)
}

pub fn remove_from_playlist(id: String, source: String, track_id: String) -> anyhow::Result<()> {
    let mut list = load_playlists()?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        p.tracks.retain(|t| !(t.source == source && t.id == track_id));
    }
    save_playlists(&list)
}

pub fn reorder_playlist_tracks(id: String, tracks: Vec<Track>) -> anyhow::Result<()> {
    let mut list = load_playlists()?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        p.tracks = tracks;
    }
    save_playlists(&list)
}

const FAV_ORDER_KEY: &str = "fav_order_v1";

pub fn favorites_order() -> anyhow::Result<Vec<String>> {
    let raw = engine()?.get_setting(FAV_ORDER_KEY)?.unwrap_or_default();
    Ok(raw.lines().filter(|l| !l.is_empty()).map(str::to_string).collect())
}

pub fn set_favorites_order(order: Vec<String>) -> anyhow::Result<()> {
    let raw = order.join("\n");
    engine()?.set_setting(FAV_ORDER_KEY, &raw)?;
    Ok(())
}

pub fn reorder_favorites(tracks: Vec<Track>) -> anyhow::Result<()> {
    set_favorites_order(tracks.iter().map(|t| format!("{}:{}", t.source, t.id)).collect())
}

#[derive(Debug, Clone)]
pub struct Stats {
    pub plays: u32,
    pub hours: f64,
    pub top_artist: Option<String>,
}

/// A real listen (≥30 s, or half of a shorter track): counts towards the stats.
pub fn record_listen(artist: String, seconds: f64) -> anyhow::Result<()> {
    let e = engine()?;
    let raw = e.get_setting(STATS_KEY)?.unwrap_or_default();
    let mut plays: u32 = 0;
    let mut secs: f64 = 0.0;
    let mut artists: HashMap<String, u32> = HashMap::new();
    for (i, l) in raw.lines().enumerate() {
        match i {
            0 => plays = l.parse().unwrap_or(0),
            1 => secs = l.parse().unwrap_or(0.0),
            _ => {
                if let Some((a, n)) = l.rsplit_once('\t') {
                    artists.insert(a.to_string(), n.parse().unwrap_or(0));
                }
            }
        }
    }
    plays += 1;
    secs += seconds.max(0.0);
    if !artist.trim().is_empty() {
        *artists.entry(artist.replace(['\t', '\n', '\r'], " ")).or_insert(0) += 1;
    }
    let mut out = format!("{plays}\n{secs}");
    for (a, n) in &artists {
        out.push_str(&format!("\n{a}\t{n}"));
    }
    e.set_setting(STATS_KEY, &out)?;
    Ok(())
}

pub fn stats() -> anyhow::Result<Stats> {
    let raw = engine()?.get_setting(STATS_KEY)?.unwrap_or_default();
    let mut lines = raw.lines();
    let plays = lines.next().and_then(|l| l.parse().ok()).unwrap_or(0);
    let secs: f64 = lines.next().and_then(|l| l.parse().ok()).unwrap_or(0.0);
    let top = lines
        .filter_map(|l| l.rsplit_once('\t').map(|(a, n)| (a.to_string(), n.parse::<u32>().unwrap_or(0))))
        .max_by_key(|(_, n)| *n)
        .map(|(a, _)| a);
    Ok(Stats { plays, hours: secs / 3600.0, top_artist: top })
}

/// A plain key/value app setting (shared engine settings table).
pub fn get_setting(key: String) -> Option<String> {
    engine().ok()?.get_setting(&key).ok().flatten()
}

pub fn set_setting(key: String, value: String) -> anyhow::Result<()> {
    engine()?.set_setting(&key, &value)?;
    Ok(())
}

// ───────────────────────── search history, «не интересно», top artists
const HISTORY_KEY: &str = "flutter_search_history_v1";
const NOPE_KEY: &str = "flutter_not_interested_v1";

/// Recent searches, newest first (max 15).
pub fn search_history() -> Vec<String> {
    get_setting(HISTORY_KEY.into()).map(|s| s.lines().map(str::to_string).filter(|l| !l.is_empty()).collect()).unwrap_or_default()
}

pub fn remember_search(query: String) -> anyhow::Result<()> {
    let q = query.trim().replace(['\n', '\r'], " ");
    if q.is_empty() {
        return Ok(());
    }
    let mut h = search_history();
    h.retain(|x| !x.eq_ignore_ascii_case(&q));
    h.insert(0, q);
    h.truncate(15);
    set_setting(HISTORY_KEY.into(), h.join("\n"))
}

pub fn forget_search(query: String) -> anyhow::Result<()> {
    let mut h = search_history();
    h.retain(|x| x != &query);
    set_setting(HISTORY_KEY.into(), h.join("\n"))
}

fn nope_set() -> std::collections::HashSet<String> {
    get_setting(NOPE_KEY.into()).map(|s| s.lines().map(str::to_string).collect()).unwrap_or_default()
}

/// «Не интересно»: the track never shows up in «Моя волна» again.
pub fn not_interested(source: String, id: String) -> anyhow::Result<()> {
    let mut s = nope_set();
    s.insert(format!("{source}:{}", id.replace(['\n', '\r'], "")));
    set_setting(NOPE_KEY.into(), s.into_iter().collect::<Vec<_>>().join("\n"))
}

// ───────────────────────── artist follows
// Followed artists drive «Моя волна» and can be shared in the profile. The key
// is `source:name` — the same identity the app uses everywhere else.

#[derive(Debug, Clone)]
pub struct FollowedArtist {
    pub source: String,
    pub name: String,
    pub avatar: Option<String>,
}

const FOLLOWED_KEY: &str = "followed_artists_v1";

fn followed_raw() -> String {
    get_setting(FOLLOWED_KEY.into()).unwrap_or_default()
}

fn save_followed(list: &[FollowedArtist]) -> anyhow::Result<()> {
    let clean = |f: &str| f.replace(['\u{1f}', '\u{1e}', '\n', '\r'], " ");
    let mut raw = String::new();
    for a in list {
        let (s, n, av) = (clean(&a.source), clean(&a.name), clean(a.avatar.as_deref().unwrap_or("")));
        raw.push_str(&format!("{s}\u{1f}{n}\u{1f}{av}\n"));
    }
    set_setting(FOLLOWED_KEY.into(), raw)
}

pub fn followed() -> anyhow::Result<Vec<FollowedArtist>> {
    let mut out = Vec::new();
    for l in followed_raw().lines().filter(|l| !l.is_empty()) {
        let parts: Vec<&str> = l.splitn(3, '\u{1f}').collect();
        if parts.len() >= 2 {
            out.push(FollowedArtist {
                source: parts[0].to_string(),
                name: parts[1].to_string(),
                avatar: parts.get(2).filter(|a| !a.is_empty()).map(|a| a.to_string()),
            });
        }
    }
    Ok(out)
}

/// Follows (or already follows); returns the new state.
pub fn follow_artist(source: String, name: String, avatar: Option<String>) -> anyhow::Result<bool> {
    let mut list = followed()?;
    if list.iter().any(|a| a.source == source && a.name == name) {
        return Ok(true);
    }
    list.push(FollowedArtist { source, name, avatar });
    save_followed(&list)?;
    Ok(true)
}

pub fn unfollow_artist(source: String, name: String) -> anyhow::Result<bool> {
    let mut list = followed()?;
    let before = list.len();
    list.retain(|a| !(a.source == source && a.name == name));
    save_followed(&list)?;
    Ok(list.len() != before)
}

/// Most-listened artists: (name, listens), up to `limit`.
pub fn top_artists(limit: u32) -> Vec<(String, u32)> {
    let raw = get_setting(STATS_KEY.into()).unwrap_or_default();
    let mut v: Vec<(String, u32)> = raw
        .lines()
        .skip(2)
        .filter_map(|l| l.rsplit_once('\t').map(|(a, n)| (a.to_string(), n.parse().unwrap_or(0))))
        .collect();
    v.sort_by(|a, b| b.1.cmp(&a.1));
    v.truncate(limit as usize);
    v
}

// ───────────────────────── tracks imported from the phone
// The picked file is copied into `<support>/imported/`; the track (source "local",
// id = that path) is kept in a hidden playlist "imported".
const IMPORTED_ID: &str = "imported";

/// Copies `src_path` (a temp copy from the system picker) into the app and registers it.
pub fn import_file(src_path: String, title: String) -> anyhow::Result<Track> {
    let root = DATA_DIR.get().cloned().ok_or_else(|| anyhow::anyhow!("библиотека не открыта"))?;
    let dir = root.join("imported");
    std::fs::create_dir_all(&dir)?;
    let src = std::path::Path::new(&src_path);
    let name: String = src.file_name().and_then(|n| n.to_str()).unwrap_or("track").chars().filter(|c| !matches!(c, '/' | '\\' | '\n' | '\r')).collect();
    let mut dst = dir.join(&name);
    let mut i = 2;
    while dst.exists() {
        dst = dir.join(format!("{i}-{name}"));
        i += 1;
    }
    std::fs::copy(src, &dst)?;
    let clean = title.trim().trim_end_matches(|c: char| c != '.' && !c.is_whitespace()).trim_end_matches('.').to_string();
    // Title, artist, length and the embedded cover from the file's own tags.
    let tags = read_tags(&dst);
    let t = to_track(SearchCandidate {
        external_id: dst.to_string_lossy().into_owned(),
        provider_id: "local".into(),
        title: tags.title.clone().unwrap_or(if clean.is_empty() { name } else { clean }),
        artist: tags.artist.clone(),
        duration_sec: tags.duration_sec,
        channel_or_uploader: None,
        is_live: false,
        thumbnail_url: save_cover(&dst, &tags),
        bitrate_kbps: None,
        codec: None,
        description: None,
    });
    let mut list = load_playlists()?;
    if !list.iter().any(|p| p.id == IMPORTED_ID) {
        list.push(PlaylistInfo { id: IMPORTED_ID.into(), name: "Импорт".into(), tracks: Vec::new() });
    }
    if let Some(p) = list.iter_mut().find(|p| p.id == IMPORTED_ID) {
        p.tracks.insert(0, t.clone());
    }
    save_playlists(&list)?;
    Ok(t)
}

pub fn imported_tracks() -> Vec<Track> {
    let Ok(mut list) = load_playlists() else { return Vec::new() };
    let Some(p) = list.iter_mut().find(|p| p.id == IMPORTED_ID) else { return Vec::new() };
    // Files imported before covers were read: fill cover/artist/length in once.
    let mut changed = false;
    for t in p.tracks.iter_mut() {
        let file = std::path::PathBuf::from(&t.id);
        if t.artwork.is_none() && !cover_path(&file).exists() && file.is_file() {
            let tags = read_tags(&file);
            if let Some(art) = save_cover(&file, &tags) {
                t.artwork = Some(art);
                changed = true;
            }
            if t.artist.is_empty() {
                if let Some(a) = tags.artist.clone() {
                    t.artist = a;
                    changed = true;
                }
            }
            if t.duration_sec <= 0.0 {
                if let Some(d) = tags.duration_sec {
                    t.duration_sec = d;
                    changed = true;
                }
            }
        }
    }
    let tracks = p.tracks.clone();
    if changed {
        let _ = save_playlists(&list);
    }
    tracks
}


pub fn delete_imported(id: String) -> anyhow::Result<()> {
    if let Some(root) = DATA_DIR.get().and_then(|d| std::fs::canonicalize(d.join("imported")).ok()) {
        if let Ok(path) = std::fs::canonicalize(&id) {
            if path.starts_with(&root) && path.is_file() {
                let _ = std::fs::remove_file(&path);
                let marker = cover_path(&path);
                let _ = std::fs::remove_file(&marker);
                for ext in ["jpg", "png", "bmp", "gif"] {
                    let mut p = marker.as_os_str().to_owned();
                    p.push(format!(".{ext}"));
                    let _ = std::fs::remove_file(std::path::PathBuf::from(p));
                }
            }
        }
    }
    remove_from_playlist(IMPORTED_ID.into(), "local".into(), id)
}

// ───────────────────────── account sync (documents for music.polyhrome.online)
// The app syncs a few documents; each is a string in the formats above. Files
// imported from this phone (the hidden "imported" playlist) never leave it.

/// This phone's current value of a sync document.
pub fn sync_export(key: String) -> anyhow::Result<String> {
    Ok(match key.as_str() {
        "favorites" => engine()?
            .list_favorites()?
            .into_iter()
            .map(|f| {
                enc(&to_track(SearchCandidate {
                    provider_id: f.provider_id,
                    external_id: f.external_id,
                    title: f.title,
                    artist: f.artist,
                    thumbnail_url: f.thumbnail_url,
                    duration_sec: f.duration_sec,
                    channel_or_uploader: None,
                    is_live: false,
                    bitrate_kbps: None,
                    codec: None,
                    description: None,
                }))
            })
            .collect::<Vec<_>>()
            .join("\n"),
        "playlists" => {
            let list: Vec<PlaylistInfo> = load_playlists()?.into_iter().filter(|p| p.id != IMPORTED_ID).collect();
            playlists_raw(&list)
        }
        "stats" => get_setting(STATS_KEY.into()).unwrap_or_default(),
        "history" => get_setting(HISTORY_KEY.into()).unwrap_or_default(),
        "nope" => get_setting(NOPE_KEY.into()).unwrap_or_default(),
        "followed" => followed_raw(),
        "banner" => get_setting(BANNER_KEY.into()).unwrap_or_default(),
        _ => anyhow::bail!("unknown sync key {key}"),
    })
}

/// Replaces this phone's document with `value` (from the account).
pub fn sync_import(key: String, value: String) -> anyhow::Result<()> {
    match key.as_str() {
        "favorites" => {
            let want: Vec<Track> = value.lines().filter_map(dec).collect();
            let want_keys: std::collections::HashSet<(&str, &str)> =
                want.iter().map(|t| (t.source.as_str(), t.id.as_str())).collect();
            let e = engine()?;
            let have = e.list_favorites()?;
            let have_keys: std::collections::HashSet<(&str, &str)> =
                have.iter().map(|f| (f.provider_id.as_str(), f.external_id.as_str())).collect();
            for f in &have {
                if !want_keys.contains(&(f.provider_id.as_str(), f.external_id.as_str())) {
                    e.remove_favorite(&f.provider_id, &f.external_id)?;
                }
            }
            let mut to_add: Vec<SearchCandidate> = Vec::new();
            let mut added_keys = have_keys;
            for t in &want {
                if added_keys.insert((t.source.as_str(), t.id.as_str())) {
                    to_add.push(candidate(t));
                }
            }
            if !to_add.is_empty() {
                e.add_favorites_ordered(&to_add)?;
            }
        }
        "playlists" => {
            let mut list: Vec<PlaylistInfo> = parse_playlists(&value).into_iter().filter(|p| p.id != IMPORTED_ID).collect();
            list.extend(load_playlists()?.into_iter().filter(|p| p.id == IMPORTED_ID));
            save_playlists(&list)?;
        }
        "stats" => set_setting(STATS_KEY.into(), value)?,
        "history" => set_setting(HISTORY_KEY.into(), value)?,
        "nope" => set_setting(NOPE_KEY.into(), value)?,
        "followed" => set_setting(FOLLOWED_KEY.into(), value)?,
        "banner" => set_setting(BANNER_KEY.into(), value)?,
        _ => anyhow::bail!("unknown sync key {key}"),
    }
    Ok(())
}

/// Both sides changed the document since the last sync: combine them.
/// Collections are unions (a removal on only one side may come back — rare, and
/// better than losing a like); stats take the larger count per artist.
pub fn sync_merge(key: String, local: String, remote: String) -> String {
    match key.as_str() {
        "favorites" | "nope" | "followed" => {
            let mut seen = std::collections::HashSet::new();
            remote
                .lines()
                .chain(local.lines())
                .filter(|l| !l.is_empty())
                .filter(|l| {
                    // Same track (favorites: source + id) / same artist (followed: source + name),
                    // whatever the title or avatar fields say.
                    let id = match key.as_str() {
                        "favorites" => l.splitn(3, '\u{1f}').take(2).collect::<Vec<_>>().join(":"),
                        "followed" => l.splitn(3, '\u{1f}').take(2).collect::<Vec<_>>().join("\u{1f}"),
                        _ => l.to_string(),
                    };
                    seen.insert(id)
                })
                .collect::<Vec<_>>()
                .join("\n")
        }
        "playlists" => {
            let mut out = parse_playlists(&remote);
            for p in parse_playlists(&local) {
                match out.iter_mut().find(|o| o.id == p.id) {
                    Some(o) => {
                        let mut existing: std::collections::HashSet<(String, String)> = o
                            .tracks
                            .iter()
                            .map(|x| (x.source.clone(), x.id.clone()))
                            .collect();
                        for t in p.tracks {
                            if existing.insert((t.source.clone(), t.id.clone())) {
                                o.tracks.push(t);
                            }
                        }
                    }
                    None => out.push(p),
                }
            }
            playlists_raw(&out)
        }
        "history" => {
            let mut out: Vec<&str> = Vec::new();
            for q in local.lines().chain(remote.lines()).filter(|q| !q.is_empty()) {
                if !out.iter().any(|x| x.eq_ignore_ascii_case(q)) {
                    out.push(q);
                }
            }
            out.truncate(15);
            out.join("\n")
        }
        "stats" => {
            let parse = |raw: &str| {
                let mut l = raw.lines();
                let plays: u32 = l.next().and_then(|v| v.parse().ok()).unwrap_or(0);
                let secs: f64 = l.next().and_then(|v| v.parse().ok()).unwrap_or(0.0);
                let artists: HashMap<String, u32> =
                    l.filter_map(|x| x.rsplit_once('\t').map(|(a, n)| (a.to_string(), n.parse().unwrap_or(0)))).collect();
                (plays, secs, artists)
            };
            let (p1, s1, mut a1) = parse(&local);
            let (p2, s2, a2) = parse(&remote);
            for (a, n) in a2 {
                let e = a1.entry(a).or_insert(0);
                *e = (*e).max(n);
            }
            let mut out = format!("{}\n{}", p1.max(p2), s1.max(s2));
            for (a, n) in &a1 {
                out.push_str(&format!("\n{a}\t{n}"));
            }
            out
        }
        _ => remote,
    }
}

fn parse_playlists(raw: &str) -> Vec<PlaylistInfo> {
    raw.lines()
        .filter_map(|l| {
            let mut parts = l.split('\u{1e}');
            let id = parts.next()?.to_string();
            let name = parts.next()?.to_string();
            Some(PlaylistInfo { id, name, tracks: parts.filter_map(dec).collect() })
        })
        .collect()
}

fn playlists_raw(list: &[PlaylistInfo]) -> String {
    list.iter()
        .map(|p| {
            let mut v = vec![p.id.clone(), p.name.replace(['\u{1f}', '\u{1e}', '\n', '\r'], " ")];
            v.extend(p.tracks.iter().map(enc));
            v.join("\u{1e}")
        })
        .collect::<Vec<_>>()
        .join("\n")
}

// ───────────────────────── downloaded tracks list (for the account)
// The offline files carry no metadata, so the app records what it downloaded; each
// phone uploads its own list (a per-device sync document) and the admin can see it.
const DOWNLOADS_KEY: &str = "flutter_downloads_v1";

pub fn remember_download(track: Track) -> anyhow::Result<()> {
    let mut lines: Vec<String> = get_setting(DOWNLOADS_KEY.into()).unwrap_or_default().lines().map(str::to_string).collect();
    lines.retain(|l| dec(l).is_none_or(|t| !(t.source == track.source && t.id == track.id)));
    lines.insert(0, enc(&track));
    set_setting(DOWNLOADS_KEY.into(), lines.join("\n"))
}

pub fn forget_download(source: String, id: String) -> anyhow::Result<()> {
    let lines: Vec<String> = get_setting(DOWNLOADS_KEY.into())
        .unwrap_or_default()
        .lines()
        .filter(|l| dec(l).is_none_or(|t| !(t.source == source && t.id == id)))
        .map(str::to_string)
        .collect();
    set_setting(DOWNLOADS_KEY.into(), lines.join("\n"))
}

/// This phone's downloads that are really on disk, in the sync format.
pub fn downloads_export() -> String {
    get_setting(DOWNLOADS_KEY.into())
        .unwrap_or_default()
        .lines()
        .filter(|l| dec(l).is_some_and(|t| super::core::is_downloaded(t.source.clone(), t.id.clone())))
        .collect::<Vec<_>>()
        .join("\n")
}

/// Adds many tracks at once (imports): one read and one write of the playlists.
pub fn add_tracks_to_playlist(id: String, tracks: Vec<Track>) -> anyhow::Result<()> {
    let mut list = load_playlists()?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        let mut seen: std::collections::HashSet<(String, String)> = p
            .tracks
            .iter()
            .map(|x| (x.source.clone(), x.id.clone()))
            .collect();
        let mut prepended: Vec<Track> = Vec::with_capacity(tracks.len());
        for t in tracks {
            if seen.insert((t.source.clone(), t.id.clone())) {
                prepended.push(t);
            }
        }
        if !prepended.is_empty() {
            prepended.append(&mut p.tracks);
            p.tracks = prepended;
        }
    }
    save_playlists(&list)
}

/// Appends tracks in source order for batched background imports (one read + one write).
pub(crate) fn append_tracks_to_playlist(id: &str, tracks: Vec<Track>) -> anyhow::Result<()> {
    if tracks.is_empty() {
        return Ok(());
    }
    let mut list = load_playlists()?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        let mut seen: std::collections::HashSet<(String, String)> = p
            .tracks
            .iter()
            .map(|x| (x.source.clone(), x.id.clone()))
            .collect();
        let mut added = false;
        for t in tracks {
            if seen.insert((t.source.clone(), t.id.clone())) {
                p.tracks.push(t);
                added = true;
            }
        }
        if added {
            save_playlists(&list)?;
        }
    }
    Ok(())
}

/// Likes the tracks that aren't liked yet (never unlikes).
/// Unlikes several tracks at once (multi-select in the app).
pub fn unlike_tracks(tracks: Vec<Track>) -> anyhow::Result<()> {
    let e = engine()?;
    for t in &tracks {
        e.remove_favorite(&t.source, &t.id)?;
    }
    Ok(())
}

/// Reserves a monotonic timestamp anchor for a streaming multi-batch import so
/// `index 0` stays newest (top of Favorites) and `index N-1` stays oldest within
/// the imported group, while still sitting above pre-existing favorites.
pub(crate) fn reserve_import_favorites_anchor(
    total_items: usize,
) -> anyhow::Result<polyhrome_engine::FavoriteBatchAnchor> {
    Ok(engine()?.reserve_favorite_batch(total_items)?)
}

/// Inserts one flushed batch of `(source_index, track)` pairs from a background
/// import using the pre-reserved `anchor` so display order matches source order
/// across all batches.
pub(crate) fn like_imported_tracks_batch(
    anchor: polyhrome_engine::FavoriteBatchAnchor,
    tracks: Vec<(usize, Track)>,
) -> anyhow::Result<()> {
    if tracks.is_empty() {
        return Ok(());
    }
    let e = engine()?;
    let have = e.list_favorites()?;
    let mut have_keys: std::collections::HashSet<(String, String)> = have
        .into_iter()
        .map(|f| (f.provider_id, f.external_id))
        .collect();
    for (idx, t) in &tracks {
        if have_keys.insert((t.source.clone(), t.id.clone())) {
            e.add_favorite_at_slot(&candidate(t), anchor, *idx)?;
        }
    }
    Ok(())
}

/// Likes the tracks that aren't liked yet (never unlikes), preserving their
/// input order (`tracks[0]` at the top of Favorites, `tracks[N-1]` below it).
pub fn like_tracks(tracks: Vec<Track>) -> anyhow::Result<()> {
    if tracks.is_empty() {
        return Ok(());
    }
    let e = engine()?;
    let have = e.list_favorites()?;
    let mut have_keys: std::collections::HashSet<(String, String)> = have
        .into_iter()
        .map(|f| (f.provider_id, f.external_id))
        .collect();
    let mut ordered: Vec<SearchCandidate> = Vec::with_capacity(tracks.len());
    for t in &tracks {
        if have_keys.insert((t.source.clone(), t.id.clone())) {
            ordered.push(candidate(t));
        }
    }
    if !ordered.is_empty() {
        e.add_favorites_ordered(&ordered)?;
    }
    Ok(())
}

#[cfg(test)]
mod local_tags_test {
    /// cargo test --lib local_tags_test -- --ignored --nocapture  (needs local MP3s)
    #[test]
    #[ignore]
    fn reads_embedded_cover() {
        let dir = std::env::var_os("POLY_TEST_MUSIC_DIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| std::env::temp_dir().join("poly-music-test"));
        for e in std::fs::read_dir(&dir).unwrap().flatten().take(3) {
            let tags = super::read_tags(&e.path());
            println!(
                "{:?} | title {:?} | artist {:?} | {:?}s | cover {:?}",
                e.file_name(),
                tags.title,
                tags.artist,
                tags.duration_sec.map(|d| d.round()),
                tags.cover.as_ref().map(|(b, ext)| (b.len(), *ext))
            );
        }
    }
}

#[cfg(test)]
mod sync_unit_tests {
    use super::*;

    fn mk_track(source: &str, id: &str, title: &str, artist: &str, dur: f64) -> Track {
        Track {
            source: source.into(),
            id: id.into(),
            title: title.into(),
            artist: artist.into(),
            artwork: Some("https://i.ytimg.com/vi/abc/hqdefault.jpg".into()),
            duration_sec: dur,
            url: String::new(),
        }
    }

    #[test]
    fn enc_dec_roundtrip_and_delimiter_injection_sanitization() {
        let dirty = mk_track(
            "youtube",
            "id1",
            "Bad\u{1f}Title\u{1e}Split\nLine",
            "Artist\rName",
            215.5,
        );
        let wire = enc(&dirty);
        assert_eq!(wire.split('\u{1f}').count(), 6);
        assert!(!wire.contains('\n') && !wire.contains('\r') && !wire.contains('\u{1e}'));
        let back = dec(&wire).unwrap();
        assert_eq!(back.source, "youtube");
        assert_eq!(back.id, "id1");
        assert_eq!(back.title, "Bad Title Split Line");
        assert_eq!(back.artist, "Artist Name");
        assert_eq!(back.artwork.as_deref(), Some("https://i.ytimg.com/vi/abc/hqdefault.jpg"));
        assert!((back.duration_sec - 215.5).abs() < 1e-6);
        assert!(dec("only\u{1f}three\u{1f}fields").is_none());
    }

    #[test]
    fn playlists_raw_and_parse_playlists_match_desktop_format() {
        let t1 = mk_track("youtube", "v1", "Song 1", "A1", 180.0);
        let list = vec![PlaylistInfo {
            id: "pl_1".into(),
            name: "Night\u{1e}Drive\nMix".into(),
            tracks: vec![t1.clone()],
        }];
        let raw = playlists_raw(&list);
        assert_eq!(raw.lines().count(), 1);
        let parsed = parse_playlists(&raw);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].id, "pl_1");
        assert_eq!(parsed[0].name, "Night Drive Mix");
        assert_eq!(parsed[0].tracks.len(), 1);
        assert_eq!(parsed[0].tracks[0].id, "v1");
    }

    #[test]
    fn sync_merge_favorites_playlists_stats_history_and_followed() {
        // favorites: union by source:id even if titles differ across devices.
        let t_remote = enc(&mk_track("youtube", "same", "Remote Title", "A", 100.0));
        let t_local_same = enc(&mk_track("youtube", "same", "Local Edited Title", "A", 100.0));
        let t_local_new = enc(&mk_track("soundcloud", "sc9", "Only Local", "B", 90.0));
        let merged_fav = sync_merge(
            "favorites".into(),
            format!("{t_local_same}\n{t_local_new}"),
            t_remote,
        );
        let fav_tracks: Vec<Track> = merged_fav.lines().filter_map(dec).collect();
        assert_eq!(fav_tracks.len(), 2);
        assert_eq!(fav_tracks[0].id, "same");
        assert_eq!(fav_tracks[1].id, "sc9");

        // playlists: merges tracks inside matching playlist ID + preserves exclusive playlists.
        let p_remote = playlists_raw(&[PlaylistInfo {
            id: "shared".into(),
            name: "Shared".into(),
            tracks: vec![mk_track("youtube", "t1", "T1", "A", 60.0)],
        }]);
        let p_local = playlists_raw(&[
            PlaylistInfo {
                id: "shared".into(),
                name: "Shared".into(),
                tracks: vec![
                    mk_track("youtube", "t1", "T1", "A", 60.0),
                    mk_track("youtube", "t2", "T2", "A", 70.0),
                ],
            },
            PlaylistInfo {
                id: "local_only".into(),
                name: "Mine".into(),
                tracks: vec![mk_track("bandcamp", "bc1", "BC", "C", 120.0)],
            },
        ]);
        let merged_pl = parse_playlists(&sync_merge("playlists".into(), p_local, p_remote));
        assert_eq!(merged_pl.len(), 2);
        assert_eq!(merged_pl[0].tracks.len(), 2);
        assert_eq!(merged_pl[1].id, "local_only");

        // stats: takes max plays, secs, and per-artist count.
        let merged_stats = sync_merge(
            "stats".into(),
            "12\n3600\nLil Peep\t8\nLocalOnly\t2".into(),
            "10\n4200\nLil Peep\t5\nRemoteOnly\t4".into(),
        );
        let lines: Vec<&str> = merged_stats.lines().collect();
        assert_eq!(lines[0], "12");
        assert_eq!(lines[1], "4200");
        assert!(lines.contains(&"Lil Peep\t8"));
        assert!(lines.contains(&"LocalOnly\t2"));
        assert!(lines.contains(&"RemoteOnly\t4"));

        // history: case-insensitive deduplication capped at 15.
        let local_hist = (1..=10).map(|i| format!("query {i}")).collect::<Vec<_>>().join("\n");
        let remote_hist = std::iter::once("QUERY 1".to_string())
            .chain((11..=20).map(|i| format!("query {i}")))
            .collect::<Vec<_>>()
            .join("\n");
        let merged_hist = sync_merge("history".into(), local_hist, remote_hist);
        let h_items: Vec<&str> = merged_hist.lines().collect();
        assert_eq!(h_items.len(), 15);
        assert_eq!(h_items.iter().filter(|x| x.eq_ignore_ascii_case("query 1")).count(), 1);

        // followed: union by source\x1fname.
        let merged_fol = sync_merge(
            "followed".into(),
            "soundcloud\u{1f}Artist A\u{1f}\nyoutube\u{1f}Artist B\u{1f}".into(),
            "soundcloud\u{1f}Artist A\u{1f}https://a.jpg".into(),
        );
        assert_eq!(merged_fol.lines().count(), 2);
    }

    #[test]
    fn import_order_preserves_favorites_and_playlist_sequence() {
        let dir = std::env::temp_dir().join(format!(
            "poly-import-order-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        init_library(dir.to_string_lossy().into_owned()).unwrap();

        // Clean slate in case another test initialized the static ENGINE first.
        if let Ok(existing) = favorites() {
            let _ = unlike_tracks(existing);
        }
        let _ = set_favorites_order(Vec::new());

        let pre = mk_track("youtube", "pre_0", "Pre Existing", "Old Artist", 200.0);
        assert!(toggle_favorite(pre.clone()).unwrap());

        let newest = mk_track("youtube", "ym_newest", "Newest Liked", "Artist A", 180.0);
        let middle = mk_track("youtube", "ym_middle", "Middle Liked", "Artist B", 190.0);
        let oldest = mk_track("youtube", "ym_oldest", "Oldest Liked", "Artist C", 210.0);

        // 1. Multi-batch import into BOTH playlist and Favorites:
        let pl = create_playlist("Мне нравится".into()).unwrap();
        let anchor = reserve_import_favorites_anchor(3).unwrap();

        // Batch 1 (newest)
        append_tracks_to_playlist(&pl.id, vec![newest.clone()]).unwrap();
        like_imported_tracks_batch(anchor, vec![(0, newest.clone())]).unwrap();

        // Batch 2 (middle + oldest flushed later)
        append_tracks_to_playlist(&pl.id, vec![middle.clone(), oldest.clone()]).unwrap();
        like_imported_tracks_batch(anchor, vec![(1, middle.clone()), (2, oldest.clone())]).unwrap();

        let fav_ids: Vec<String> = favorites().unwrap().into_iter().map(|t| t.id).collect();
        assert_eq!(fav_ids, vec!["ym_newest", "ym_middle", "ym_oldest", "pre_0"]);

        let saved_pl = playlists().unwrap().into_iter().find(|p| p.id == pl.id).unwrap();
        let pl_ids: Vec<String> = saved_pl.tracks.into_iter().map(|t| t.id).collect();
        assert_eq!(pl_ids, vec!["ym_newest", "ym_middle", "ym_oldest"]);

        // 2. Direct like_tracks preserves input order above existing favorites.
        let batch_top = mk_track("soundcloud", "sc_1", "Top 1", "A", 150.0);
        let batch_second = mk_track("soundcloud", "sc_2", "Top 2", "B", 160.0);
        like_tracks(vec![batch_top, batch_second]).unwrap();
        let fav_ids_after: Vec<String> = favorites().unwrap().into_iter().map(|t| t.id).collect();
        assert_eq!(
            fav_ids_after,
            vec!["sc_1", "sc_2", "ym_newest", "ym_middle", "ym_oldest", "pre_0"]
        );

        // 3. sync_import("favorites") preserves newest-first order on fresh import.
        let exported = sync_export("favorites".into()).unwrap();
        let all_now = favorites().unwrap();
        unlike_tracks(all_now).unwrap();
        sync_import("favorites".into(), exported).unwrap();
        let synced_ids: Vec<String> = favorites().unwrap().into_iter().map(|t| t.id).collect();
        assert_eq!(
            synced_ids,
            vec!["sc_1", "sc_2", "ym_newest", "ym_middle", "ym_oldest", "pre_0"]
        );

        let _ = delete_playlist(pl.id);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
