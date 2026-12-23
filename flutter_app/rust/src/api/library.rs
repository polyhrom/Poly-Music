//! The listener's own data, backed by the same engine/SQLite the old app uses:
//! favourites, «Моя волна» built from them, and song lyrics (LRCLIB, cached).

use crate::local_tags::{cover_path, path_to_file_uri, read_tags, save_cover};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard, OnceLock};

use polyhrome_engine::{Config, Engine};
use polyhrome_shared::SearchCandidate;
use rand::seq::SliceRandom;

use super::core::{is_unsafe_local_path, related, to_track, trending, Track};

static ENGINE: OnceLock<Mutex<Engine>> = OnceLock::new();
static DATA_DIR: OnceLock<PathBuf> = OnceLock::new();
static PLAYLIST_ID_SEQ: AtomicU64 = AtomicU64::new(0);

const MAX_NOPE_ENTRIES: usize = 5000;
const MAX_STATS_ARTISTS: usize = 2000;
const MAX_HISTORY_ENTRIES: usize = 15;
const MAX_FOLLOWED_ENTRIES: usize = 2000;
const MAX_BANNER_CHARS: usize = 4096;
const MAX_SYNC_FAVORITES: usize = 20_000;
const MAX_SYNC_PLAYLISTS: usize = 500;
const MAX_PLAYLIST_TRACKS: usize = 10_000;

/// Returns the canonical path of an imported local audio file ONLY when it is not a
/// UNC/device path and resolves strictly inside `<DATA_DIR>/imported`.
fn safe_imported_file(id: &str) -> Option<PathBuf> {
    if is_unsafe_local_path(id) {
        return None;
    }
    let root = DATA_DIR
        .get()
        .and_then(|d| std::fs::canonicalize(d.join("imported")).ok())?;
    let path = std::fs::canonicalize(id).ok()?;
    (path.starts_with(&root) && path.is_file()).then_some(path)
}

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

/// «Моя волна» (local offline/signed-out fallback): picks up to 6 diverse unique-artist
/// seeds from followed artists & favorites (balanced across SoundCloud and YouTube),
/// fetches related tracks concurrently, and enforces artist spacing (min gap 5, max 2 per
/// artist per 25 tracks) plus canonical title deduplication so no artist dominates the queue.
pub async fn my_wave() -> anyhow::Result<Vec<Track>> {
    let likes = favorites().unwrap_or_default();
    let follows = followed().unwrap_or_default();
    let norm_a = |s: &str| -> String {
        let low = s.trim().to_lowercase().replace('ё', "е");
        let mut head = low.as_str();
        for sep in [",", ";", " & ", " feat.", " feat ", " ft.", " ft ", " x ", " × "] {
            if let Some(i) = head.find(sep) {
                if i > 0 {
                    head = head[..i].trim();
                }
            }
        }
        head.split_whitespace().collect::<Vec<_>>().join(" ")
    };
    let norm_t = |s: &str| -> String {
        let mut out = String::with_capacity(s.len());
        let mut depth = 0i32;
        for c in s.to_lowercase().chars() {
            match c {
                '(' | '[' | '{' => depth += 1,
                ')' | ']' | '}' => depth = (depth - 1).max(0),
                _ if depth == 0 => {
                    let c = if c == 'ё' { 'е' } else { c };
                    if c.is_alphanumeric() {
                        out.push(c);
                    } else {
                        out.push(' ');
                    }
                }
                _ => {}
            }
        }
        out.split_whitespace().collect::<Vec<_>>().join(" ")
    };

    let followed_norms: std::collections::HashSet<String> = follows
        .iter()
        .map(|a| norm_a(&a.name))
        .filter(|s| !s.is_empty())
        .collect();

    // Group likes by unique primary artist first so 1 artist with 30 likes doesn't hog all seeds!
    let mut by_artist: HashMap<String, Vec<&Track>> = HashMap::new();
    for t in &likes {
        if !matches!(t.source.as_str(), "soundcloud" | "youtube") || t.id.is_empty() {
            continue;
        }
        let na = norm_a(&t.artist);
        if !na.is_empty() {
            by_artist.entry(na).or_default().push(t);
        }
    }
    let mut seeds: Vec<Seed> = Vec::new();
    {
        let mut rng = rand::thread_rng();
        let mut flw_picks: Vec<Seed> = Vec::new();
        let mut yt_picks: Vec<Seed> = Vec::new();
        let mut sc_picks: Vec<Seed> = Vec::new();
        for (na, mut list) in by_artist {
            list.shuffle(&mut rng);
            let t = list[0];
            let s = Seed { source: t.source.clone(), id: t.id.clone() };
            if followed_norms.contains(&na) {
                flw_picks.push(s);
            } else if t.source == "youtube" {
                yt_picks.push(s);
            } else {
                sc_picks.push(s);
            }
        }
        flw_picks.shuffle(&mut rng);
        yt_picks.shuffle(&mut rng);
        sc_picks.shuffle(&mut rng);
        for s in flw_picks.into_iter().take(2) {
            seeds.push(s);
        }
        let max_len = yt_picks.len().max(sc_picks.len());
        for i in 0..max_len {
            if seeds.len() >= 6 {
                break;
            }
            if let Some(s) = yt_picks.get(i) {
                seeds.push(Seed { source: s.source.clone(), id: s.id.clone() });
            }
            if seeds.len() >= 6 {
                break;
            }
            if let Some(s) = sc_picks.get(i) {
                seeds.push(Seed { source: s.source.clone(), id: s.id.clone() });
            }
        }
    }
    if seeds.is_empty() {
        return trending().await;
    }
    let liked: std::collections::HashSet<String> = likes.into_iter().map(|t| format!("{}:{}", t.source, t.id)).collect();
    // One slow source (YouTube behind a block) must not hold the whole home screen.
    let jobs = seeds.into_iter().map(|s| tokio::time::timeout(std::time::Duration::from_secs(6), related(s.source, s.id)));
    let lists: Vec<Vec<Track>> = futures_util::future::join_all(jobs).await.into_iter().filter_map(|r| r.ok()?.ok()).collect();
    let nopes = nope_set();

    // Collect deduplicated candidate pool interleaved across seeds
    let mut pool = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut seen_canon = std::collections::HashSet::new();
    let longest = lists.iter().map(Vec::len).max().unwrap_or(0);
    for i in 0..longest {
        for l in &lists {
            if let Some(t) = l.get(i) {
                let key = format!("{}:{}", t.source, t.id);
                let canon = format!("{}|{}", norm_a(&t.artist), norm_t(&t.title));
                if !liked.contains(&key)
                    && !nopes.contains(&key)
                    && seen.insert(key)
                    && (canon == "|" || seen_canon.insert(canon))
                {
                    pool.push(t.clone());
                }
            }
        }
    }

    // Pace output with strict artist spacing (min gap 5, max 2 per artist per 30 tracks)
    let mut out = Vec::with_capacity(pool.len().min(35));
    let mut used = vec![false; pool.len()];
    let mut artist_cnt: HashMap<String, usize> = HashMap::new();
    let mut artist_last: HashMap<String, usize> = HashMap::new();
    while out.len() < 35 {
        let slot = out.len();
        let mut picked: Option<usize> = None;
        for (min_gap, cap) in [(5usize, 2usize), (2, 3), (1, 5), (0, usize::MAX)] {
            for (idx, t) in pool.iter().enumerate() {
                if used[idx] {
                    continue;
                }
                let na = norm_a(&t.artist);
                if !na.is_empty() {
                    if artist_cnt.get(&na).copied().unwrap_or(0) >= cap {
                        continue;
                    }
                    if min_gap > 0 {
                        if let Some(&prev) = artist_last.get(&na) {
                            if slot.saturating_sub(prev) <= min_gap {
                                continue;
                            }
                        }
                    }
                }
                picked = Some(idx);
                break;
            }
            if picked.is_some() {
                break;
            }
        }
        let Some(idx) = picked else { break };
        used[idx] = true;
        let t = pool[idx].clone();
        let na = norm_a(&t.artist);
        if !na.is_empty() {
            *artist_cnt.entry(na.clone()).or_default() += 1;
            artist_last.insert(na, slot);
        }
        out.push(t);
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
                        if let Some(file) = safe_imported_file(&t.id) {
                            if let Some(d) = read_tags(&file).duration_sec {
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
fn load_playlists_locked(e: &Engine) -> anyhow::Result<Vec<PlaylistInfo>> {
    let raw = e.get_setting(PLAYLISTS_KEY)?.unwrap_or_default();
    Ok(parse_playlists(&raw))
}

fn save_playlists_locked(e: &Engine, list: &[PlaylistInfo]) -> anyhow::Result<()> {
    let raw = playlists_raw(list);
    e.set_setting(PLAYLISTS_KEY, &raw)?;
    Ok(())
}

fn load_playlists() -> anyhow::Result<Vec<PlaylistInfo>> {
    let e = engine()?;
    load_playlists_locked(&e)
}

pub fn playlists() -> anyhow::Result<Vec<PlaylistInfo>> {
    Ok(load_playlists()?.into_iter().filter(|p| p.id != IMPORTED_ID).collect())
}

pub fn create_playlist(name: String) -> anyhow::Result<PlaylistInfo> {
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let seq = PLAYLIST_ID_SEQ.fetch_add(1, Ordering::Relaxed);
    let p = PlaylistInfo {
        id: format!("p{ms}_{seq}"),
        name: name.trim().to_string(),
        tracks: Vec::new(),
    };
    list.push(p.clone());
    save_playlists_locked(&e, &list)?;
    Ok(p)
}

pub fn delete_playlist(id: String) -> anyhow::Result<()> {
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
    list.retain(|p| p.id != id);
    save_playlists_locked(&e, &list)
}

pub fn add_to_playlist(id: String, track: Track) -> anyhow::Result<()> {
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        if !p.tracks.iter().any(|t| t.source == track.source && t.id == track.id) {
            p.tracks.push(track);
        }
    }
    save_playlists_locked(&e, &list)
}

pub fn remove_from_playlist(id: String, source: String, track_id: String) -> anyhow::Result<()> {
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        p.tracks.retain(|t| !(t.source == source && t.id == track_id));
    }
    save_playlists_locked(&e, &list)
}

pub fn reorder_playlist_tracks(id: String, tracks: Vec<Track>) -> anyhow::Result<()> {
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
    if let Some(p) = list.iter_mut().find(|p| p.id == id) {
        p.tracks = tracks;
    }
    save_playlists_locked(&e, &list)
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

fn sanitize_stats_doc(raw: &str) -> anyhow::Result<String> {
    if raw.trim().is_empty() {
        return Ok(String::new());
    }
    let mut lines = raw.lines();
    let plays: u32 = lines
        .next()
        .and_then(|l| l.trim().parse().ok())
        .unwrap_or(0);
    let secs_line = lines.next().unwrap_or("0").trim();
    let secs: f64 = secs_line
        .parse::<f64>()
        .ok()
        .filter(|v| v.is_finite() && *v >= 0.0)
        .ok_or_else(|| anyhow::anyhow!("invalid stats duration"))?;
    let mut artists: HashMap<String, u32> = HashMap::new();
    for l in lines {
        if let Some((a, n)) = l.rsplit_once('\t') {
            let clean_a = a.replace(['\t', '\n', '\r'], " ").trim().to_string();
            if !clean_a.is_empty() {
                if let Ok(cnt) = n.trim().parse::<u32>() {
                    if cnt > 0 {
                        let e = artists.entry(clean_a).or_insert(0);
                        *e = (*e).max(cnt);
                    }
                }
            }
        }
    }
    let mut pairs: Vec<(String, u32)> = artists.into_iter().collect();
    if pairs.len() > MAX_STATS_ARTISTS {
        pairs.sort_by(|a, b| b.1.cmp(&a.1));
        pairs.truncate(MAX_STATS_ARTISTS);
    }
    let mut out = format!("{plays}\n{secs}");
    for (a, n) in &pairs {
        out.push_str(&format!("\n{a}\t{n}"));
    }
    Ok(out)
}

/// A real listen (≥30 s, or half of a shorter track): counts towards the stats.
pub fn record_listen(artist: String, seconds: f64) -> anyhow::Result<()> {
    if !seconds.is_finite() || seconds < 0.0 {
        anyhow::bail!("invalid listen duration");
    }
    let e = engine()?;
    let raw = e.get_setting(STATS_KEY)?.unwrap_or_default();
    let mut plays: u32 = 0;
    let mut secs: f64 = 0.0;
    let mut artists: HashMap<String, u32> = HashMap::new();
    for (i, l) in raw.lines().enumerate() {
        match i {
            0 => plays = l.parse().unwrap_or(0),
            1 => {
                secs = l
                    .parse::<f64>()
                    .ok()
                    .filter(|v| v.is_finite() && *v >= 0.0)
                    .unwrap_or(0.0);
            }
            _ => {
                if let Some((a, n)) = l.rsplit_once('\t') {
                    artists.insert(a.to_string(), n.parse().unwrap_or(0));
                }
            }
        }
    }
    plays = plays.saturating_add(1);
    let added = seconds.min(86_400.0);
    if (secs + added).is_finite() {
        secs += added;
    }
    if !artist.trim().is_empty() {
        *artists.entry(artist.replace(['\t', '\n', '\r'], " ")).or_insert(0) += 1;
    }
    let mut pairs: Vec<(String, u32)> = artists.into_iter().collect();
    if pairs.len() > MAX_STATS_ARTISTS {
        pairs.sort_by(|a, b| b.1.cmp(&a.1));
        pairs.truncate(MAX_STATS_ARTISTS);
    }
    let mut out = format!("{plays}\n{secs}");
    for (a, n) in &pairs {
        out.push_str(&format!("\n{a}\t{n}"));
    }
    e.set_setting(STATS_KEY, &out)?;
    Ok(())
}

pub fn stats() -> anyhow::Result<Stats> {
    let raw = engine()?.get_setting(STATS_KEY)?.unwrap_or_default();
    let mut lines = raw.lines();
    let plays = lines.next().and_then(|l| l.parse().ok()).unwrap_or(0);
    let secs: f64 = lines
        .next()
        .and_then(|l| l.parse::<f64>().ok())
        .filter(|v| v.is_finite() && *v >= 0.0)
        .unwrap_or(0.0);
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

fn search_history_locked(e: &Engine) -> Vec<String> {
    e.get_setting(HISTORY_KEY)
        .ok()
        .flatten()
        .map(|s| s.lines().map(str::to_string).filter(|l| !l.is_empty()).collect())
        .unwrap_or_default()
}

/// Recent searches, newest first (max 15).
pub fn search_history() -> Vec<String> {
    engine().ok().map(|e| search_history_locked(&e)).unwrap_or_default()
}

pub fn remember_search(query: String) -> anyhow::Result<()> {
    let q = query.trim().replace(['\n', '\r'], " ");
    if q.is_empty() {
        return Ok(());
    }
    let e = engine()?;
    let mut h = search_history_locked(&e);
    h.retain(|x| !x.eq_ignore_ascii_case(&q));
    h.insert(0, q);
    h.truncate(15);
    e.set_setting(HISTORY_KEY, &h.join("\n"))?;
    Ok(())
}

pub fn forget_search(query: String) -> anyhow::Result<()> {
    let e = engine()?;
    let mut h = search_history_locked(&e);
    h.retain(|x| x != &query);
    e.set_setting(HISTORY_KEY, &h.join("\n"))?;
    Ok(())
}

fn nope_list_locked(e: &Engine) -> Vec<String> {
    e.get_setting(NOPE_KEY)
        .ok()
        .flatten()
        .map(|s| s.lines().filter(|l| !l.is_empty()).map(str::to_string).collect())
        .unwrap_or_default()
}

fn nope_set() -> std::collections::HashSet<String> {
    engine()
        .ok()
        .map(|e| nope_list_locked(&e).into_iter().collect())
        .unwrap_or_default()
}

/// «Не интересно»: the track never shows up in «Моя волна» again.
pub fn not_interested(source: String, id: String) -> anyhow::Result<()> {
    let src = source.replace(['\n', '\r', '\u{1f}', '\u{1e}'], "");
    let tid = id.replace(['\n', '\r', '\u{1f}', '\u{1e}'], "");
    if src.is_empty() || tid.is_empty() {
        return Ok(());
    }
    let entry = format!("{src}:{tid}");
    let e = engine()?;
    let mut list = nope_list_locked(&e);
    list.retain(|x| x != &entry);
    list.insert(0, entry);
    list.truncate(MAX_NOPE_ENTRIES);
    e.set_setting(NOPE_KEY, &list.join("\n"))?;
    Ok(())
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

fn parse_followed(raw: &str) -> Vec<FollowedArtist> {
    let mut out = Vec::new();
    for l in raw.lines().filter(|l| !l.is_empty()) {
        let parts: Vec<&str> = l.splitn(3, '\u{1f}').collect();
        if parts.len() >= 2 {
            out.push(FollowedArtist {
                source: parts[0].to_string(),
                name: parts[1].to_string(),
                avatar: parts.get(2).filter(|a| !a.is_empty()).map(|a| a.to_string()),
            });
        }
    }
    out
}

fn followed_raw_locked(e: &Engine) -> String {
    e.get_setting(FOLLOWED_KEY).ok().flatten().unwrap_or_default()
}

fn save_followed_locked(e: &Engine, list: &[FollowedArtist]) -> anyhow::Result<()> {
    let clean = |f: &str| f.replace(['\u{1f}', '\u{1e}', '\n', '\r'], " ");
    let mut raw = String::new();
    for a in list {
        let (s, n, av) = (clean(&a.source), clean(&a.name), clean(a.avatar.as_deref().unwrap_or("")));
        raw.push_str(&format!("{s}\u{1f}{n}\u{1f}{av}\n"));
    }
    e.set_setting(FOLLOWED_KEY, &raw)?;
    Ok(())
}

pub fn followed() -> anyhow::Result<Vec<FollowedArtist>> {
    let e = engine()?;
    Ok(parse_followed(&followed_raw_locked(&e)))
}

/// Follows (or already follows); returns the new state.
pub fn follow_artist(source: String, name: String, avatar: Option<String>) -> anyhow::Result<bool> {
    let e = engine()?;
    let mut list = parse_followed(&followed_raw_locked(&e));
    if list.iter().any(|a| a.source == source && a.name == name) {
        return Ok(true);
    }
    list.push(FollowedArtist { source, name, avatar });
    save_followed_locked(&e, &list)?;
    Ok(true)
}

pub fn unfollow_artist(source: String, name: String) -> anyhow::Result<bool> {
    let e = engine()?;
    let mut list = parse_followed(&followed_raw_locked(&e));
    let before = list.len();
    list.retain(|a| !(a.source == source && a.name == name));
    save_followed_locked(&e, &list)?;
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

fn clean_import_title(title: &str) -> String {
    let t = title.trim();
    if let Some((stem, ext)) = t.rsplit_once('.') {
        let ext_low = ext.to_ascii_lowercase();
        if !stem.trim().is_empty()
            && matches!(
                ext_low.as_str(),
                "mp3" | "m4a" | "aac" | "flac" | "ogg" | "opus" | "wav" | "wma"
                    | "webm" | "aiff" | "aif" | "alac" | "ape" | "wv" | "mp4" | "mka"
            )
        {
            return stem.trim().to_string();
        }
    }
    t.to_string()
}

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
    let clean = clean_import_title(&title);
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
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
    if !list.iter().any(|p| p.id == IMPORTED_ID) {
        list.push(PlaylistInfo { id: IMPORTED_ID.into(), name: "Импорт".into(), tracks: Vec::new() });
    }
    if let Some(p) = list.iter_mut().find(|p| p.id == IMPORTED_ID) {
        p.tracks.insert(0, t.clone());
    }
    save_playlists_locked(&e, &list)?;
    Ok(t)
}

/// Normalizes legacy pre-Pass-1 local cover URIs (`file://C:\...`, unencoded `#`/`%`/spaces)
/// strictly inside `<DATA_DIR>/imported` into RFC 8089 `file:///...` URIs via `path_to_file_uri`.
fn normalize_legacy_imported_cover(art: &str, audio_file: &std::path::Path) -> Option<String> {
    let trimmed = art.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if !lower.starts_with("file:") {
        return None;
    }
    // Check sibling `<audio_file>.cover.<ext>` first — canonical source of truth for imported covers.
    let marker = cover_path(audio_file);
    for ext in ["jpg", "png", "bmp", "gif"] {
        let mut p = marker.as_os_str().to_owned();
        p.push(format!(".{ext}"));
        let cand = PathBuf::from(p);
        if cand.is_file() {
            let normalized = path_to_file_uri(&cand);
            return (trimmed != normalized).then_some(normalized);
        }
    }
    // Fallback for custom legacy cover paths inside `<DATA_DIR>/imported`:
    // accept `file:///<path>` or legacy Windows `file://<drive>:\...` (never UNC `file://host/...`).
    let rest = if let Some(r) = trimmed
        .get(..8)
        .filter(|h| h.eq_ignore_ascii_case("file:///"))
        .map(|_| &trimmed[8..])
    {
        let b = r.as_bytes();
        if b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':' {
            r.to_string()
        } else {
            format!("/{}", r.trim_start_matches('/'))
        }
    } else if let Some(r) = trimmed
        .get(..7)
        .filter(|h| h.eq_ignore_ascii_case("file://"))
        .map(|_| &trimmed[7..])
    {
        let b = r.as_bytes();
        if b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':' {
            r.to_string()
        } else {
            return None;
        }
    } else {
        return None;
    };
    let canon = safe_imported_file(&rest)?;
    let normalized = path_to_file_uri(&canon);
    (trimmed != normalized).then_some(normalized)
}

pub fn imported_tracks() -> Vec<Track> {
    let mut tracks = {
        let Ok(list) = load_playlists() else { return Vec::new() };
        let Some(p) = list.into_iter().find(|p| p.id == IMPORTED_ID) else { return Vec::new() };
        p.tracks
    };
    // Files imported before covers were read (or with legacy `file://C:\...` / unencoded
    // `#`/`%` cover URIs): backfill or normalize once strictly inside `imported/` and merge
    // back under one lock.
    let mut updates: HashMap<String, (Option<String>, Option<String>, Option<f64>)> = HashMap::new();
    for t in tracks.iter_mut() {
        let Some(file) = safe_imported_file(&t.id) else {
            continue;
        };
        let mut art_upd = None;
        let mut artist_upd = None;
        let mut dur_upd = None;
        if let Some(ref cur_art) = t.artwork {
            if let Some(norm_art) = normalize_legacy_imported_cover(cur_art, &file) {
                t.artwork = Some(norm_art.clone());
                art_upd = Some(norm_art);
            }
        } else if !cover_path(&file).exists() {
            let tags = read_tags(&file);
            if let Some(art) = save_cover(&file, &tags) {
                t.artwork = Some(art.clone());
                art_upd = Some(art);
            }
            if t.artist.is_empty() {
                if let Some(a) = tags.artist.clone() {
                    t.artist = a.clone();
                    artist_upd = Some(a);
                }
            }
            if t.duration_sec <= 0.0 {
                if let Some(d) = tags.duration_sec {
                    t.duration_sec = d;
                    dur_upd = Some(d);
                }
            }
        }
        if art_upd.is_some() || artist_upd.is_some() || dur_upd.is_some() {
            updates.insert(t.id.clone(), (art_upd, artist_upd, dur_upd));
        }
    }
    if !updates.is_empty() {
        if let Ok(e) = engine() {
            if let Ok(mut list) = load_playlists_locked(&e) {
                if let Some(p) = list.iter_mut().find(|p| p.id == IMPORTED_ID) {
                    for t in p.tracks.iter_mut() {
                        if let Some((art, artist, dur)) = updates.get(&t.id) {
                            if let Some(a) = art {
                                t.artwork = Some(a.clone());
                            }
                            if t.artist.is_empty() {
                                if let Some(a) = artist {
                                    t.artist = a.clone();
                                }
                            }
                            if t.duration_sec <= 0.0 {
                                if let Some(d) = dur {
                                    t.duration_sec = *d;
                                }
                            }
                        }
                    }
                    let _ = save_playlists_locked(&e, &list);
                }
            }
        }
    }
    tracks
}


pub fn delete_imported(id: String) -> anyhow::Result<()> {
    if let Some(path) = safe_imported_file(&id) {
        let _ = std::fs::remove_file(&path);
        let marker = cover_path(&path);
        let _ = std::fs::remove_file(&marker);
        for ext in ["jpg", "png", "bmp", "gif"] {
            let mut p = marker.as_os_str().to_owned();
            p.push(format!(".{ext}"));
            let _ = std::fs::remove_file(std::path::PathBuf::from(p));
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
        // Never leak local filesystem paths (`source == "local"`) to the sync server.
        "favorites" => engine()?
            .list_favorites()?
            .into_iter()
            .filter(|f| f.provider_id != "local")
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
            let list: Vec<PlaylistInfo> = load_playlists()?
                .into_iter()
                .filter(|p| p.id != IMPORTED_ID)
                .map(|mut p| {
                    p.tracks.retain(|t| t.source != "local");
                    p
                })
                .collect();
            playlists_raw(&list)
        }
        "stats" => get_setting(STATS_KEY.into()).unwrap_or_default(),
        "history" => get_setting(HISTORY_KEY.into()).unwrap_or_default(),
        "nope" => get_setting(NOPE_KEY.into()).unwrap_or_default(),
        "followed" => {
            let e = engine()?;
            followed_raw_locked(&e)
        }
        "banner" => get_setting(BANNER_KEY.into()).unwrap_or_default(),
        _ => anyhow::bail!("unknown sync key {key}"),
    })
}

/// Replaces this phone's document with `value` (from the account).
pub fn sync_import(key: String, value: String) -> anyhow::Result<()> {
    match key.as_str() {
        "favorites" => {
            // Preserve existing `source == "local"` favorites on non-empty sync updates;
            // explicit sign-out passes `""` to wipe everything cleanly.
            let preserve_local = !value.is_empty();
            // Never accept `source == "local"` entries from remote sync documents.
            let want: Vec<Track> = value
                .lines()
                .filter_map(dec)
                .filter(|t| t.source != "local")
                .take(MAX_SYNC_FAVORITES)
                .collect();
            let want_keys: std::collections::HashSet<(&str, &str)> =
                want.iter().map(|t| (t.source.as_str(), t.id.as_str())).collect();
            let e = engine()?;
            e.with_transaction(|e| -> anyhow::Result<()> {
                let have = e.list_favorites()?;
                let have_keys: std::collections::HashSet<(&str, &str)> =
                    have.iter().map(|f| (f.provider_id.as_str(), f.external_id.as_str())).collect();
                for f in &have {
                    if preserve_local && f.provider_id == "local" {
                        continue;
                    }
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
                Ok(())
            })?;
        }
        "playlists" => {
            let preserve_local = !value.is_empty();
            let mut list: Vec<PlaylistInfo> = parse_playlists(&value)
                .into_iter()
                .filter(|p| p.id != IMPORTED_ID)
                .take(MAX_SYNC_PLAYLISTS)
                .map(|mut p| {
                    // Never import `source == "local"` file paths from account sync.
                    p.tracks.retain(|t| t.source != "local");
                    p.tracks.truncate(MAX_PLAYLIST_TRACKS);
                    p
                })
                .collect();
            let e = engine()?;
            let existing = load_playlists_locked(&e)?;
            if preserve_local {
                let mut local_by_pl: HashMap<String, Vec<(usize, Track)>> = HashMap::new();
                for ep in &existing {
                    if ep.id == IMPORTED_ID {
                        continue;
                    }
                    let locals: Vec<(usize, Track)> = ep
                        .tracks
                        .iter()
                        .enumerate()
                        .filter(|(_, t)| t.source == "local")
                        .map(|(idx, t)| (idx, t.clone()))
                        .collect();
                    if !locals.is_empty() {
                        local_by_pl.insert(ep.id.clone(), locals);
                    }
                }
                for p in &mut list {
                    if let Some(locals) = local_by_pl.remove(&p.id) {
                        let mut seen: std::collections::HashSet<(String, String)> = p
                            .tracks
                            .iter()
                            .map(|t| (t.source.clone(), t.id.clone()))
                            .collect();
                        for (idx, t) in locals {
                            if seen.insert((t.source.clone(), t.id.clone())) {
                                let pos = idx.min(p.tracks.len());
                                p.tracks.insert(pos, t);
                            }
                        }
                    }
                }
            }
            list.extend(existing.into_iter().filter(|p| p.id == IMPORTED_ID));
            save_playlists_locked(&e, &list)?;
        }
        "stats" => {
            let sanitized = sanitize_stats_doc(&value)?;
            set_setting(STATS_KEY.into(), sanitized)?;
        }
        "history" => {
            let mut out: Vec<String> = Vec::new();
            for q in value.lines() {
                let clean: String = q.trim().replace('\r', "").chars().take(200).collect();
                if clean.is_empty() {
                    continue;
                }
                if !out.iter().any(|x| x.eq_ignore_ascii_case(&clean)) {
                    out.push(clean);
                    if out.len() >= MAX_HISTORY_ENTRIES {
                        break;
                    }
                }
            }
            set_setting(HISTORY_KEY.into(), out.join("\n"))?;
        }
        "nope" => {
            let capped: String = value
                .lines()
                .map(str::trim)
                .filter(|l| !l.is_empty())
                .map(|l| l.chars().take(256).collect::<String>())
                .take(MAX_NOPE_ENTRIES)
                .collect::<Vec<_>>()
                .join("\n");
            set_setting(NOPE_KEY.into(), capped)?;
        }
        "followed" => {
            let mut seen = std::collections::HashSet::new();
            let capped: String = value
                .lines()
                .filter(|l| !l.is_empty())
                .filter(|l| {
                    let id = l.splitn(3, '\u{1f}').take(2).collect::<Vec<_>>().join("\u{1f}");
                    seen.insert(id)
                })
                .map(|l| l.chars().take(1024).collect::<String>())
                .take(MAX_FOLLOWED_ENTRIES)
                .collect::<Vec<_>>()
                .join("\n");
            set_setting(FOLLOWED_KEY.into(), capped)?;
        }
        "banner" => {
            let capped: String = value
                .chars()
                .filter(|c| *c != '\0')
                .take(MAX_BANNER_CHARS)
                .collect();
            set_setting(BANNER_KEY.into(), capped)?;
        }
        _ => anyhow::bail!("unknown sync key {key}"),
    }
    Ok(())
}

/// Both sides changed the document since the last sync: combine them.
/// Collections are unions (a removal on only one side may come back — rare, and
/// better than losing a like); stats take the larger count per artist.
pub fn sync_merge(key: String, local: String, remote: String) -> String {
    match key.as_str() {
        "favorites" => {
            let mut seen = std::collections::HashSet::new();
            remote
                .lines()
                .chain(local.lines())
                .filter(|l| !l.is_empty())
                .filter(|l| l.split('\u{1f}').next() != Some("local"))
                .filter(|l| {
                    let id = l.splitn(3, '\u{1f}').take(2).collect::<Vec<_>>().join(":");
                    seen.insert(id)
                })
                .take(MAX_SYNC_FAVORITES)
                .collect::<Vec<_>>()
                .join("\n")
        }
        "nope" => {
            let mut seen = std::collections::HashSet::new();
            remote
                .lines()
                .chain(local.lines())
                .map(str::trim)
                .filter(|l| !l.is_empty())
                .filter(|l| seen.insert((*l).to_string()))
                .take(MAX_NOPE_ENTRIES)
                .collect::<Vec<_>>()
                .join("\n")
        }
        "followed" => {
            let mut seen = std::collections::HashSet::new();
            remote
                .lines()
                .chain(local.lines())
                .filter(|l| !l.is_empty())
                .filter(|l| {
                    let id = l.splitn(3, '\u{1f}').take(2).collect::<Vec<_>>().join("\u{1f}");
                    seen.insert(id)
                })
                .take(MAX_FOLLOWED_ENTRIES)
                .collect::<Vec<_>>()
                .join("\n")
        }
        "playlists" => {
            let mut out: Vec<PlaylistInfo> = parse_playlists(&remote)
                .into_iter()
                .filter(|p| p.id != IMPORTED_ID)
                .take(MAX_SYNC_PLAYLISTS)
                .map(|mut p| {
                    p.tracks.retain(|t| t.source != "local");
                    p.tracks.truncate(MAX_PLAYLIST_TRACKS);
                    p
                })
                .collect();
            for mut p in parse_playlists(&local) {
                if p.id == IMPORTED_ID {
                    continue;
                }
                p.tracks.retain(|t| t.source != "local");
                match out.iter_mut().find(|o| o.id == p.id) {
                    Some(o) => {
                        let mut existing: std::collections::HashSet<(String, String)> = o
                            .tracks
                            .iter()
                            .map(|x| (x.source.clone(), x.id.clone()))
                            .collect();
                        for t in p.tracks {
                            if o.tracks.len() >= MAX_PLAYLIST_TRACKS {
                                break;
                            }
                            if existing.insert((t.source.clone(), t.id.clone())) {
                                o.tracks.push(t);
                            }
                        }
                    }
                    None => {
                        if out.len() < MAX_SYNC_PLAYLISTS {
                            p.tracks.truncate(MAX_PLAYLIST_TRACKS);
                            out.push(p);
                        }
                    }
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
            out.truncate(MAX_HISTORY_ENTRIES);
            out.join("\n")
        }
        "stats" => {
            let parse = |raw: &str| {
                let mut l = raw.lines();
                let plays: u32 = l.next().and_then(|v| v.trim().parse().ok()).unwrap_or(0);
                let secs: f64 = l
                    .next()
                    .and_then(|v| v.trim().parse::<f64>().ok())
                    .filter(|v| v.is_finite() && *v >= 0.0)
                    .unwrap_or(0.0);
                let mut artists: HashMap<String, u32> = HashMap::new();
                for x in l {
                    if let Some((a, n)) = x.rsplit_once('\t') {
                        let clean_a = a.replace(['\t', '\n', '\r'], " ").trim().to_string();
                        if !clean_a.is_empty() {
                            if let Ok(cnt) = n.trim().parse::<u32>() {
                                if cnt > 0 {
                                    let entry = artists.entry(clean_a).or_insert(0);
                                    *entry = (*entry).max(cnt);
                                }
                            }
                        }
                    }
                }
                (plays, secs, artists)
            };
            let (p1, s1, mut a1) = parse(&local);
            let (p2, s2, a2) = parse(&remote);
            for (a, n) in a2 {
                let e = a1.entry(a).or_insert(0);
                *e = (*e).max(n);
            }
            let mut pairs: Vec<(String, u32)> = a1.into_iter().collect();
            if pairs.len() > MAX_STATS_ARTISTS {
                pairs.sort_by(|a, b| b.1.cmp(&a.1));
                pairs.truncate(MAX_STATS_ARTISTS);
            }
            let mut out = format!("{}\n{}", p1.max(p2), s1.max(s2));
            for (a, n) in &pairs {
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
            let mut v = vec![
                p.id.replace(['\u{1f}', '\u{1e}', '\n', '\r'], " "),
                p.name.replace(['\u{1f}', '\u{1e}', '\n', '\r'], " "),
            ];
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
    let e = engine()?;
    let mut lines: Vec<String> = e
        .get_setting(DOWNLOADS_KEY)?
        .unwrap_or_default()
        .lines()
        .map(str::to_string)
        .collect();
    lines.retain(|l| dec(l).is_none_or(|t| !(t.source == track.source && t.id == track.id)));
    lines.insert(0, enc(&track));
    e.set_setting(DOWNLOADS_KEY, &lines.join("\n"))?;
    Ok(())
}

pub fn forget_download(source: String, id: String) -> anyhow::Result<()> {
    let e = engine()?;
    let lines: Vec<String> = e
        .get_setting(DOWNLOADS_KEY)?
        .unwrap_or_default()
        .lines()
        .filter(|l| dec(l).is_none_or(|t| !(t.source == source && t.id == id)))
        .map(str::to_string)
        .collect();
    e.set_setting(DOWNLOADS_KEY, &lines.join("\n"))?;
    Ok(())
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
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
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
    save_playlists_locked(&e, &list)
}

/// Appends tracks in source order for batched background imports (one read + one write).
pub(crate) fn append_tracks_to_playlist(id: &str, tracks: Vec<Track>) -> anyhow::Result<()> {
    if tracks.is_empty() {
        return Ok(());
    }
    let e = engine()?;
    let mut list = load_playlists_locked(&e)?;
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
            save_playlists_locked(&e, &list)?;
        }
    }
    Ok(())
}

/// Likes the tracks that aren't liked yet (never unlikes).
/// Unlikes several tracks at once (multi-select in the app).
pub fn unlike_tracks(tracks: Vec<Track>) -> anyhow::Result<()> {
    if tracks.is_empty() {
        return Ok(());
    }
    let e = engine()?;
    e.with_transaction(|e| -> anyhow::Result<()> {
        for t in &tracks {
            e.remove_favorite(&t.source, &t.id)?;
        }
        Ok(())
    })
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
    e.with_transaction(|e| -> anyhow::Result<()> {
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
    })
}

/// Likes the tracks that aren't liked yet (never unlikes), preserving their
/// input order (`tracks[0]` at the top of Favorites, `tracks[N-1]` below it).
pub fn like_tracks(tracks: Vec<Track>) -> anyhow::Result<()> {
    if tracks.is_empty() {
        return Ok(());
    }
    let e = engine()?;
    e.with_transaction(|e| -> anyhow::Result<()> {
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
    })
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

    static TEST_ENGINE_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn import_order_preserves_favorites_and_playlist_sequence() {
        let _guard = TEST_ENGINE_LOCK.lock().unwrap_or_else(|p| p.into_inner());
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

    #[test]
    fn clean_import_title_only_strips_known_audio_extensions() {
        assert_eq!(clean_import_title("Bohemian Rhapsody"), "Bohemian Rhapsody");
        assert_eq!(clean_import_title("Numb"), "Numb");
        assert_eq!(clean_import_title("Mr. Brightside"), "Mr. Brightside");
        assert_eq!(clean_import_title("Song v2.0"), "Song v2.0");
        assert_eq!(clean_import_title("01. Bohemian Rhapsody.mp3"), "01. Bohemian Rhapsody");
        assert_eq!(clean_import_title("Track Name.FLAC"), "Track Name");
        assert_eq!(clean_import_title("Live Set.m4a"), "Live Set");
        assert_eq!(clean_import_title(".mp3"), ".mp3");
    }

    #[test]
    fn sync_import_rejects_local_source_and_non_finite_stats_and_unique_playlist_ids() {
        let _guard = TEST_ENGINE_LOCK.lock().unwrap_or_else(|p| p.into_inner());
        let dir = std::env::temp_dir().join(format!(
            "poly-sec-lib-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        init_library(dir.to_string_lossy().into_owned()).unwrap();

        // 1. sync_import("favorites") drops `source == "local"` tracks (e.g. UNC paths).
        let local_unc = mk_track("local", r"\\attacker.test\share\secret.mp3", "Evil", "X", 100.0);
        let valid_yt = mk_track("youtube", "sec_valid_1", "Good", "Artist", 180.0);
        let fav_doc = format!("{}\n{}", enc(&local_unc), enc(&valid_yt));
        sync_import("favorites".into(), fav_doc).unwrap();
        let favs = favorites().unwrap();
        assert!(!favs.iter().any(|t| t.source == "local"));
        assert!(favs.iter().any(|t| t.source == "youtube" && t.id == "sec_valid_1"));

        // 2. sync_import("playlists") drops `source == "local"` tracks from remote playlists.
        let pl_doc = playlists_raw(&[PlaylistInfo {
            id: "remote_pl_sec".into(),
            name: "Synced".into(),
            tracks: vec![local_unc.clone(), valid_yt.clone()],
        }]);
        sync_import("playlists".into(), pl_doc).unwrap();
        let remote_pl = playlists()
            .unwrap()
            .into_iter()
            .find(|p| p.id == "remote_pl_sec")
            .expect("synced playlist exists");
        assert_eq!(remote_pl.tracks.len(), 1);
        assert_eq!(remote_pl.tracks[0].source, "youtube");
        let _ = delete_playlist("remote_pl_sec".into());

        // 3. Non-finite stats rejected in record_listen and sync_import("stats").
        assert!(record_listen("A".into(), f64::NAN).is_err());
        assert!(record_listen("A".into(), f64::INFINITY).is_err());
        assert!(record_listen("A".into(), -5.0).is_err());
        assert!(sync_import("stats".into(), "10\nNaN\nArtist\t1".into()).is_err());
        assert!(sync_import("stats".into(), "10\ninf\nArtist\t1".into()).is_err());

        // 4. Tight-loop create_playlist produces distinct IDs even within the same millisecond.
        let p1 = create_playlist("P1".into()).unwrap();
        let p2 = create_playlist("P2".into()).unwrap();
        assert_ne!(p1.id, p2.id);
        let _ = delete_playlist(p1.id);
        let _ = delete_playlist(p2.id);

        // 5. Playlist ID delimiter sanitization in playlists_raw.
        let dirty_pl = playlists_raw(&[PlaylistInfo {
            id: "bad\nid\u{1e}x".into(),
            name: "Name".into(),
            tracks: Vec::new(),
        }]);
        assert_eq!(dirty_pl.lines().count(), 1);

        let _ = unlike_tracks(vec![valid_yt]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn sync_excludes_local_on_export_merge_preserves_on_import_and_wipes_on_signout() {
        let _guard = TEST_ENGINE_LOCK.lock().unwrap_or_else(|p| p.into_inner());
        let dir = std::env::temp_dir().join(format!(
            "poly-sync-local-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        init_library(dir.to_string_lossy().into_owned()).unwrap();

        // Reset state cleanly before assertions.
        sync_import("favorites".into(), String::new()).unwrap();
        sync_import("playlists".into(), String::new()).unwrap();

        let local_fav = mk_track("local", r"C:\Users\Alice\imported\mine.mp3", "My Local", "Me", 123.0);
        let yt_fav = mk_track("youtube", "yt_sync_1", "YT Song", "Band", 200.0);
        let yt_remote = mk_track("youtube", "yt_sync_2", "Remote Song", "Other", 180.0);

        assert!(toggle_favorite(local_fav.clone()).unwrap());
        assert!(toggle_favorite(yt_fav.clone()).unwrap());

        // 1. sync_export("favorites") MUST NOT leak `source == "local"`.
        let exp_fav = sync_export("favorites".into()).unwrap();
        assert!(!exp_fav.contains("mine.mp3"), "local path leaked in sync_export: {exp_fav}");
        assert!(exp_fav.contains("yt_sync_1"));

        // 2. sync_merge("favorites") MUST NOT leak `source == "local"`.
        let merged_fav = sync_merge(
            "favorites".into(),
            format!("{}\n{}", enc(&local_fav), enc(&yt_fav)),
            enc(&yt_remote),
        );
        assert!(!merged_fav.contains("mine.mp3"));
        assert!(merged_fav.contains("yt_sync_1"));
        assert!(merged_fav.contains("yt_sync_2"));

        // 3. Non-empty sync_import("favorites") PRESERVES existing local favorites while updating remote ones.
        sync_import("favorites".into(), enc(&yt_remote)).unwrap();
        let favs_after = favorites().unwrap();
        assert!(
            favs_after.iter().any(|t| t.source == "local" && t.id == local_fav.id),
            "non-empty sync_import wiped existing local favorite"
        );
        assert!(favs_after.iter().any(|t| t.source == "youtube" && t.id == "yt_sync_2"));
        assert!(!favs_after.iter().any(|t| t.source == "youtube" && t.id == "yt_sync_1"));

        // 4. Playlists: sync_export & sync_merge exclude local tracks, while non-empty sync_import
        //    (including desktop rename round-trip) preserves local tracks in original order!
        let pl = create_playlist("Road Trip".into()).unwrap();
        add_to_playlist(pl.id.clone(), yt_fav.clone()).unwrap();
        add_to_playlist(pl.id.clone(), local_fav.clone()).unwrap();
        add_to_playlist(pl.id.clone(), yt_remote.clone()).unwrap();

        let exp_pl = sync_export("playlists".into()).unwrap();
        assert!(!exp_pl.contains("mine.mp3"), "local path leaked in playlist sync_export");
        assert!(exp_pl.contains("yt_sync_1"));

        let merged_pl = sync_merge("playlists".into(), playlists_raw(&[PlaylistInfo {
            id: pl.id.clone(),
            name: "Road Trip".into(),
            tracks: vec![local_fav.clone(), yt_fav.clone()],
        }]), exp_pl.clone());
        assert!(!merged_pl.contains("mine.mp3"));

        // Simulate desktop playlist rename: export -> change name -> import.
        let renamed_doc = exp_pl.replace("Road Trip", "Road Trip 2");
        sync_import("playlists".into(), renamed_doc).unwrap();
        let after_pl = playlists()
            .unwrap()
            .into_iter()
            .find(|p| p.id == pl.id)
            .expect("renamed playlist exists");
        assert_eq!(after_pl.name, "Road Trip 2");
        let track_keys: Vec<(&str, &str)> = after_pl
            .tracks
            .iter()
            .map(|t| (t.source.as_str(), t.id.as_str()))
            .collect();
        assert_eq!(
            track_keys,
            vec![
                ("youtube", "yt_sync_1"),
                ("local", local_fav.id.as_str()),
                ("youtube", "yt_sync_2"),
            ]
        );

        // 5. Explicit sign-out (`value == ""`) WIPES all favorites including local & user playlists.
        sync_import("favorites".into(), String::new()).unwrap();
        assert!(favorites().unwrap().is_empty(), "empty sync_import must clear all favorites on sign-out");
        sync_import("playlists".into(), String::new()).unwrap();
        assert!(playlists().unwrap().is_empty(), "empty sync_import must clear user playlists on sign-out");

        // 6. Caps enforced in sync_import & sync_merge (#636 #15).
        let big_hist = (1..=30).map(|i| format!("q{i}")).collect::<Vec<_>>().join("\n");
        sync_import("history".into(), big_hist).unwrap();
        assert_eq!(search_history().len(), MAX_HISTORY_ENTRIES);

        let big_nope = (1..=5100).map(|i| format!("youtube:id{i}")).collect::<Vec<_>>().join("\n");
        let merged_nope = sync_merge("nope".into(), big_nope, String::new());
        assert_eq!(merged_nope.lines().count(), MAX_NOPE_ENTRIES);

        let big_stats = format!(
            "10\n3600\n{}",
            (1..=2100).map(|i| format!("Artist{i}\t{i}")).collect::<Vec<_>>().join("\n")
        );
        let merged_stats = sync_merge("stats".into(), big_stats, "5\n100".into());
        assert_eq!(merged_stats.lines().count(), 2 + MAX_STATS_ARTISTS);

        let big_banner = "x".repeat(5000);
        sync_import("banner".into(), big_banner).unwrap();
        assert_eq!(get_setting(BANNER_KEY.into()).unwrap().chars().count(), MAX_BANNER_CHARS);

        // 7. Legacy Windows `file://C:\...` cover URI normalization in imported_tracks (#649 H3).
        if let Some(root) = DATA_DIR.get() {
            let imp_dir = root.join("imported");
            std::fs::create_dir_all(&imp_dir).unwrap();
            let audio_f = imp_dir.join("100% #1 song.mp3");
            let cover_f = imp_dir.join("100% #1 song.mp3.cover.jpg");
            std::fs::write(&audio_f, b"dummy").unwrap();
            std::fs::write(&cover_f, b"\xff\xd8\xff").unwrap();
            let legacy_uri = format!("file://{}", cover_f.to_string_lossy());
            let mut tr = mk_track("local", &audio_f.to_string_lossy(), "Legacy", "Art", 90.0);
            tr.artwork = Some(legacy_uri);
            {
                let e = engine().unwrap();
                let mut list = load_playlists_locked(&e).unwrap();
                list.retain(|p| p.id != IMPORTED_ID);
                list.push(PlaylistInfo {
                    id: IMPORTED_ID.into(),
                    name: "Импорт".into(),
                    tracks: vec![tr],
                });
                save_playlists_locked(&e, &list).unwrap();
            }
            let normalized = imported_tracks();
            let expected = path_to_file_uri(&std::fs::canonicalize(&cover_f).unwrap());
            assert_eq!(normalized.len(), 1);
            assert_eq!(normalized[0].artwork.as_deref(), Some(expected.as_str()));
            let _ = delete_imported(audio_f.to_string_lossy().into_owned());
        }

        let _ = std::fs::remove_dir_all(&dir);
    }
}
