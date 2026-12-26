//! Song lyrics from LRCLIB (https://lrclib.net — open, keyless, often time-synced),
//! with an on-disk `v2` cache so synced lyrics found once are available offline.
//!
//! Titles coming from YouTube / SoundCloud are messy ("Lil Peep - Buzzin' (Official Video)"
//! by a re-upload channel, "01 - Artist - Track", "Song (sped up)", etc.), so lookup
//! extracts speed/version modifiers first, cleans `(artist, track)` safely without eating
//! word endings ("Claudio", "Fahd") or bracket-only titles ("(sic)"), enforces real artist
//! matching so homonym titles ("Ночь", "Дым", "Intro", "Home") never pull another artist's
//! lyrics, and aligns or scales timestamps against the actual track duration.

use std::collections::{BTreeSet, HashSet};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::LazyLock;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const MAX_LRC_INPUT_BYTES: usize = 512 * 1024;
const MAX_LRC_LINES: usize = 4096;
const MAX_RAW_LINE_BYTES: usize = 8192;
const MAX_STAMPS_PER_LINE: usize = 16;
const MAX_LEADING_TAG_SCAN: usize = 64;
const MAX_LINE_TEXT_BYTES: usize = 1024;
const MAX_LRC_CUES: usize = 2048;
const MAX_EXPANDED_BYTES: usize = 256 * 1024;
const MAX_MERGED_LINES_PER_CUE: usize = 8;

fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LrcLine {
    pub time_sec: f64,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Lyrics {
    pub plain: String,
    /// Empty when the source only has unsynced text (or synced cut didn't match duration).
    pub synced: Vec<LrcLine>,
    pub instrumental: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum SpeedHint {
    #[default]
    None,
    SpedUp,
    Slowed,
}

impl SpeedHint {
    fn as_key_tag(self) -> &'static str {
        match self {
            Self::None => "normal",
            Self::SpedUp => "spedup",
            Self::Slowed => "slowed",
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct QueryModifiers {
    pub speed: SpeedHint,
    pub speed_mult_x100: Option<u16>,
    pub structural: BTreeSet<String>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct LookupOpts {
    pub refresh: bool,
    pub alt: usize,
}

/// One LRCLIB record (`/api/get` and `/api/search` share the shape).
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Record {
    #[serde(default)]
    track_name: String,
    #[serde(default)]
    artist_name: String,
    #[serde(default)]
    duration: Option<f64>,
    #[serde(default)]
    instrumental: bool,
    #[serde(default)]
    plain_lyrics: Option<String>,
    #[serde(default)]
    synced_lyrics: Option<String>,
}

impl Record {
    fn has_text(&self) -> bool {
        self.instrumental
            || self.plain_lyrics.as_deref().is_some_and(|s| !s.trim().is_empty())
            || self.synced_lyrics.as_deref().is_some_and(|s| !s.trim().is_empty())
    }
}

// ---------------------------------------------------------------------------
// Hardened LRC parser
// ---------------------------------------------------------------------------

/// Parses LRC lines supporting `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss:xx]` / `[mm:ss:xxx]`,
/// `[hh:mm:ss.xx]`, `[mm.ss.xx]`, `[mm:ss]`, multiple `[...]` stamps per line, and
/// `[offset:+/-ms]` (clamped to `±15000ms`). Strips inline `<00:12.34>` / mid-line `[00:12.34]`
/// karaoke tags, metadata tags (`[ar:]`, `[ti:]`, …), and early CJK credit lines (`作词:`, `作曲:`, …),
/// interpolates untimed interlude lines inside timed bodies (`>= 4` timed lines), and merges
/// consecutive non-empty cues within `<= 40ms` via `"\n"`.
pub fn parse_lrc(src: &str) -> Vec<LrcLine> {
    parse_lrc_with_hint(src, None)
}

fn parse_lrc_with_hint(src: &str, track_dur_hint: Option<f64>) -> Vec<LrcLine> {
    enum RawRow {
        Timed { stamps: Vec<f64>, text: String },
        Untimed(String),
    }

    let src = truncate_utf8(src, MAX_LRC_INPUT_BYTES);
    let mut offset_ms: i64 = 0;
    let mut rows: Vec<RawRow> = Vec::new();
    let mut timed_line_count = 0usize;
    let long_track = track_dur_hint.is_some_and(|d| d >= 3600.0);

    for (line_idx, raw) in src.lines().take(MAX_LRC_LINES).enumerate() {
        let raw = truncate_utf8(raw, MAX_RAW_LINE_BYTES);
        let trimmed = raw.trim().trim_start_matches('\u{feff}');
        if trimmed.is_empty() {
            continue;
        }
        let mut rest = trimmed;
        let mut stamps = Vec::new();
        let mut saw_meta_tag = false;
        let mut scanned_tags = 0usize;

        while let Some(stripped) = rest.strip_prefix('[') {
            if scanned_tags >= MAX_LEADING_TAG_SCAN {
                break;
            }
            scanned_tags += 1;
            let Some(end) = stripped
                .as_bytes()
                .iter()
                .take(256)
                .position(|&b| b == b']')
            else {
                break;
            };
            let inside = stripped[..end].trim();
            if let Some(off) = parse_offset_tag(inside) {
                offset_ms = off.clamp(-15_000, 15_000);
                saw_meta_tag = true;
                rest = stripped[end + 1..].trim_start();
                continue;
            }
            if is_lrc_meta_tag(inside) {
                saw_meta_tag = true;
                rest = stripped[end + 1..].trim_start();
                continue;
            }
            match parse_stamp(inside, long_track) {
                Some(t) => {
                    if stamps.len() < MAX_STAMPS_PER_LINE {
                        stamps.push(t);
                    }
                    rest = stripped[end + 1..].trim_start();
                }
                None => break,
            }
        }

        if stamps.is_empty() {
            if saw_meta_tag {
                continue;
            }
            // Ignore standalone section labels like `[Chorus]`, `[Verse 1]`, etc.
            if trimmed.starts_with('[') && trimmed.ends_with(']') {
                continue;
            }
            let cleaned = truncate_utf8(&strip_inline_karaoke_tags(trimmed), MAX_LINE_TEXT_BYTES)
                .to_string();
            if !cleaned.is_empty() && !is_cjk_credit_line(&cleaned, line_idx, 0.0) {
                rows.push(RawRow::Untimed(cleaned));
            }
            continue;
        }

        let cleaned =
            truncate_utf8(&strip_inline_karaoke_tags(rest), MAX_LINE_TEXT_BYTES).to_string();
        let min_t = stamps.iter().copied().fold(f64::INFINITY, f64::min);
        if is_cjk_credit_line(&cleaned, line_idx, min_t) {
            continue;
        }
        timed_line_count += 1;
        rows.push(RawRow::Timed { stamps, text: cleaned });
    }

    let offset_sec = (offset_ms as f64) / 1000.0;
    let apply_off = |t: f64| (((t + offset_sec).max(0.0)) * 1000.0).round() / 1000.0;

    let mut out: Vec<LrcLine> = Vec::new();
    let mut total_expanded_bytes = 0usize;
    let mut idx = 0usize;
    while idx < rows.len() && out.len() < MAX_LRC_CUES && total_expanded_bytes < MAX_EXPANDED_BYTES {
        match &rows[idx] {
            RawRow::Timed { stamps, text } => {
                for &t in stamps {
                    if out.len() >= MAX_LRC_CUES
                        || total_expanded_bytes.saturating_add(text.len()) > MAX_EXPANDED_BYTES
                    {
                        break;
                    }
                    total_expanded_bytes = total_expanded_bytes.saturating_add(text.len());
                    out.push(LrcLine {
                        time_sec: apply_off(t),
                        text: text.clone(),
                    });
                }
                idx += 1;
            }
            RawRow::Untimed(_) => {
                let start = idx;
                let mut untimed_texts = Vec::new();
                while idx < rows.len() {
                    if let RawRow::Untimed(s) = &rows[idx] {
                        untimed_texts.push(s.clone());
                        idx += 1;
                    } else {
                        break;
                    }
                }
                // Interpolate untimed interlude/chorus lines ONLY inside a real LRC body
                // (`>= 4` timed lines) when bounded by both a preceding and following timed cue.
                if timed_line_count >= 4 && start > 0 && idx < rows.len() {
                    let next_t = rows[idx..].iter().find_map(|r| match r {
                        RawRow::Timed { stamps, .. } => stamps.first().copied(),
                        RawRow::Untimed(_) => None,
                    });
                    let prev_t = next_t.and_then(|nt| {
                        rows[..start].iter().rev().find_map(|r| match r {
                            RawRow::Timed { stamps, .. } => stamps
                                .iter()
                                .copied()
                                .filter(|&t| t <= nt)
                                .max_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal))
                                .or_else(|| stamps.first().copied()),
                            RawRow::Untimed(_) => None,
                        })
                    });
                    if let (Some(t0), Some(t1)) = (prev_t, next_t) {
                        let k = untimed_texts.len();
                        let span = (t1 - t0).max(0.0);
                        for (j, txt) in untimed_texts.into_iter().enumerate() {
                            if out.len() >= MAX_LRC_CUES
                                || total_expanded_bytes.saturating_add(txt.len())
                                    > MAX_EXPANDED_BYTES
                            {
                                break;
                            }
                            let raw_t = if span > 0.05 {
                                t0 + span * ((j + 1) as f64) / ((k + 1) as f64)
                            } else {
                                t0 + 0.25 * ((j + 1) as f64)
                            };
                            let rounded = (apply_off(raw_t) * 100.0).round() / 100.0;
                            total_expanded_bytes = total_expanded_bytes.saturating_add(txt.len());
                            out.push(LrcLine {
                                time_sec: rounded,
                                text: txt,
                            });
                        }
                    }
                }
            }
        }
    }

    finalize_lrc_cues(out)
}

fn finalize_lrc_cues(mut cues: Vec<LrcLine>) -> Vec<LrcLine> {
    cues.sort_by(|a, b| a.time_sec.total_cmp(&b.time_sec));
    let mut merged: Vec<LrcLine> = Vec::with_capacity(cues.len().min(MAX_LRC_CUES));
    let mut cur_seen: HashSet<String> = HashSet::new();
    let mut cur_lines: usize = 0;

    for cue in cues {
        let text = cue.text.trim().to_string();
        if let Some(prev) = merged.last_mut() {
            if (cue.time_sec - prev.time_sec).abs() <= 0.04 + 1e-9 {
                match (prev.text.is_empty(), text.is_empty()) {
                    (true, true) => {}
                    (true, false) => {
                        cur_seen.clear();
                        cur_seen.insert(text.to_ascii_lowercase());
                        cur_lines = 1;
                        prev.text = text;
                    }
                    (false, true) => {}
                    (false, false) => {
                        if cur_lines < MAX_MERGED_LINES_PER_CUE {
                            let key = text.to_ascii_lowercase();
                            if cur_seen.insert(key) {
                                prev.text.push('\n');
                                prev.text.push_str(&text);
                                cur_lines += 1;
                            }
                        }
                    }
                }
                continue;
            }
        }
        cur_seen.clear();
        if text.is_empty() {
            cur_lines = 0;
        } else {
            cur_seen.insert(text.to_ascii_lowercase());
            cur_lines = 1;
        }
        merged.push(LrcLine {
            time_sec: cue.time_sec,
            text,
        });
    }
    merged
}

fn parse_offset_tag(s: &str) -> Option<i64> {
    let (k, v) = s.split_once(':')?;
    if !k.trim().eq_ignore_ascii_case("offset") {
        return None;
    }
    let cleaned = v.trim().trim_end_matches("ms").trim();
    cleaned
        .parse::<f64>()
        .ok()
        .filter(|f| f.is_finite())
        .map(|f| f.clamp(-600_000.0, 600_000.0).round() as i64)
}

fn is_lrc_meta_tag(s: &str) -> bool {
    let Some((k, _)) = s.split_once(':') else {
        return false;
    };
    let k = k.trim();
    matches!(
        k.to_ascii_lowercase().as_str(),
        "ar" | "ti" | "al" | "by" | "re" | "ve" | "length" | "tool" | "id" | "au" | "la" | "kana"
    )
}

#[inline]
fn finite_non_neg_stamp(v: f64) -> Option<f64> {
    (v.is_finite() && v >= 0.0).then_some(v)
}

fn parse_stamp(s: &str, long_track: bool) -> Option<f64> {
    let s = s.trim();
    if s.is_empty() || !s.chars().next()?.is_ascii_digit() {
        return None;
    }
    let parts: Vec<&str> = s.split(':').collect();
    match parts.as_slice() {
        [m_str, sec_str] => {
            let m: f64 = m_str.trim().parse().ok()?;
            let sec: f64 = sec_str.trim().replace(',', ".").parse().ok()?;
            if m < 0.0 || sec < 0.0 || !m.is_finite() || !sec.is_finite() {
                return None;
            }
            finite_non_neg_stamp(m * 60.0 + sec)
        }
        [a_str, b_str, c_str] => {
            let a: f64 = a_str.trim().parse().ok()?;
            let b: f64 = b_str.trim().parse().ok()?;
            let c_trim = c_str.trim();
            if a < 0.0 || b < 0.0 || !a.is_finite() || !b.is_finite() {
                return None;
            }
            // If the 3rd component already contains `.` or `,`, it is `[hh:mm:ss.xx]`.
            if c_trim.contains('.') || c_trim.contains(',') {
                let sec: f64 = c_trim.replace(',', ".").parse().ok()?;
                if sec < 0.0 || !sec.is_finite() {
                    return None;
                }
                return finite_non_neg_stamp(a * 3600.0 + b * 60.0 + sec);
            }
            // Integer 3rd component: `[mm:ss:xx]` / `[mm:ss:xxx]` when track < 3600s!
            if !c_trim.chars().all(|ch| ch.is_ascii_digit()) || c_trim.is_empty() || c_trim.len() > 9 {
                return None;
            }
            let c_val: f64 = c_trim.parse().ok()?;
            if !c_val.is_finite() || c_val < 0.0 {
                return None;
            }
            if long_track && c_trim.len() == 2 && b < 60.0 && c_val < 60.0 && a <= 12.0 {
                finite_non_neg_stamp(a * 3600.0 + b * 60.0 + c_val)
            } else {
                let denom = match c_trim.len() {
                    1 => 10.0,
                    2 => 100.0,
                    3 => 1000.0,
                    _ => 10f64.powi(c_trim.len() as i32),
                };
                if !denom.is_finite() || denom <= 0.0 {
                    return None;
                }
                finite_non_neg_stamp(a * 60.0 + b + c_val / denom)
            }
        }
        [only] => {
            // Dot-separated `[mm.ss.xx]` / `[mm.ss.xxx]`
            let dot_parts: Vec<&str> = only.split('.').collect();
            if dot_parts.len() == 3
                && dot_parts
                    .iter()
                    .all(|p| !p.is_empty() && p.chars().all(|ch| ch.is_ascii_digit()))
            {
                let frac_str = dot_parts[2];
                if frac_str.len() > 9 {
                    return None;
                }
                let m: f64 = dot_parts[0].parse().ok()?;
                let sec: f64 = dot_parts[1].parse().ok()?;
                let frac: f64 = frac_str.parse().ok()?;
                if !m.is_finite() || !sec.is_finite() || !frac.is_finite() || m < 0.0 || sec < 0.0 || frac < 0.0 {
                    return None;
                }
                let denom = match frac_str.len() {
                    1 => 10.0,
                    2 => 100.0,
                    3 => 1000.0,
                    _ => 10f64.powi(frac_str.len() as i32),
                };
                if !denom.is_finite() || denom <= 0.0 {
                    return None;
                }
                return finite_non_neg_stamp(m * 60.0 + sec + frac / denom);
            }
            None
        }
        _ => None,
    }
}

fn looks_like_inline_time_tag(inner: &str) -> bool {
    let t = inner.trim();
    t.len() >= 4
        && t.len() <= 14
        && t.chars().next().is_some_and(|c| c.is_ascii_digit())
        && (t.contains(':') || t.matches('.').count() == 2)
        && t.chars()
            .all(|c| c.is_ascii_digit() || matches!(c, ':' | '.' | ','))
        && parse_stamp(t, false).is_some()
}

fn strip_inline_karaoke_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len().min(MAX_RAW_LINE_BYTES));
    let mut rest = s;
    while !rest.is_empty() {
        // Bound closing-delimiter scan to 24 bytes (inline time tags are <= 14 chars)
        // so inputs containing thousands of unmatched `<` or `[` stay strictly O(N).
        if let Some(after_lt) = rest.strip_prefix('<') {
            if let Some(end) = after_lt
                .as_bytes()
                .iter()
                .take(24)
                .position(|&b| b == b'>')
            {
                if looks_like_inline_time_tag(&after_lt[..end]) {
                    rest = &after_lt[end + 1..];
                    continue;
                }
            }
        } else if let Some(after_br) = rest.strip_prefix('[') {
            if let Some(end) = after_br
                .as_bytes()
                .iter()
                .take(24)
                .position(|&b| b == b']')
            {
                if looks_like_inline_time_tag(&after_br[..end]) {
                    rest = &after_br[end + 1..];
                    continue;
                }
            }
        }
        let mut chars = rest.chars();
        if let Some(ch) = chars.next() {
            out.push(ch);
            rest = chars.as_str();
        }
    }
    let clean = out.split_whitespace().collect::<Vec<_>>().join(" ");
    if matches!(clean.as_str(), "♪" | "♫" | "♬" | "♩") {
        String::new()
    } else {
        clean
    }
}

fn is_cjk_credit_line(text: &str, line_idx: usize, time_sec: f64) -> bool {
    if line_idx > 14 && time_sec > 25.0 {
        return false;
    }
    if !text.contains(':') && !text.contains('：') {
        return false;
    }
    let head = text
        .split([':', '：'])
        .next()
        .unwrap_or("")
        .trim();
    const CREDIT_KEYS: &[&str] = &[
        "作词", "作曲", "编曲", "制作人", "录音", "混音", "母带", "监制", "演唱", "词", "曲", "和声",
    ];
    CREDIT_KEYS.iter().any(|k| head.contains(k))
}

fn synced_is_complete(plain: &str, synced: &[LrcLine]) -> bool {
    if synced.is_empty() {
        return true;
    }
    let plain_lines = plain
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !(l.starts_with('[') && l.ends_with(']')))
        .count();
    if plain_lines < 8 {
        return true;
    }
    let synced_lines = synced
        .iter()
        .flat_map(|c| c.text.lines())
        .filter(|l| !l.trim().is_empty())
        .count();
    (synced_lines as f64) >= (plain_lines as f64) * 0.45
}

/// Index of the line being sung at `pos` (the last one that already started).
pub fn current_line(lines: &[LrcLine], pos: f64) -> Option<usize> {
    let i = lines.partition_point(|l| l.time_sec <= pos);
    i.checked_sub(1)
}

// ---------------------------------------------------------------------------
// Query cleaning, modifier extraction & candidate scoring
// ---------------------------------------------------------------------------

const NOISE: &[&str] = &[
    "official music video",
    "official lyric video",
    "official video",
    "official audio",
    "lyrics video",
    "lyric video",
    "music video",
    "visualizer",
    "премьера клипа",
    "текст песни",
    "премьера",
    "official",
    "lyrics",
    "audio",
    "клип",
    "4k",
    "hd",
    "hq",
];

const CREDIT_MARKERS: &[&str] = &[
    " feat. ",
    " feat ",
    " ft. ",
    " ft ",
    " featuring ",
    " prod. by ",
    " prod by ",
    " produced by ",
    " prod. ",
    " prod ",
    " при участии ",
    " при уч. ",
    " при уч ",
    " уч. ",
];

const TRAILING_DASH_MODS: &[&str] = &[
    "slowed + reverb",
    "slowed & reverb",
    "slowed and reverb",
    "slowed reverb",
    "slowed",
    "sped up",
    "speed up",
    "nightcore",
    "daycore",
    "fast version",
    "chopped",
    "chopped and screwed",
    "remastered",
    "remaster",
    "radio edit",
    "extended mix",
    "original mix",
    "explicit",
    "clean version",
];

fn fold_yo_char(c: char) -> char {
    match c {
        'ё' | 'Ё' => 'е',
        _ => c,
    }
}

fn fold_yo_str(s: &str) -> String {
    s.chars().map(fold_yo_char).collect()
}

/// Maps lowercased byte offsets back to valid UTF-8 char boundaries in `s`, so Unicode
/// case-expansion (`'İ'` -> `"i\u{307}"`, `'ẞ'` -> `"ß"`, `'K'` -> `"k"`, `'ﬀ'` -> `"ff"`)
/// never slices mid-character.
fn lower_with_bounds(s: &str) -> (String, Vec<(usize, usize)>) {
    let mut low = String::with_capacity(s.len());
    let mut bounds = Vec::with_capacity(s.len() + 1);
    bounds.push((0, 0));
    for (orig_idx, ch) in s.char_indices() {
        for lc in ch.to_lowercase() {
            low.push(lc);
        }
        bounds.push((low.len(), orig_idx + ch.len_utf8()));
    }
    (low, bounds)
}

fn orig_pos_for_lower(bounds: &[(usize, usize)], low_pos: usize) -> Option<usize> {
    bounds
        .binary_search_by_key(&low_pos, |&(l, _)| l)
        .ok()
        .map(|idx| bounds[idx].1)
}

fn word_tokens(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in s.to_lowercase().chars().map(fold_yo_char) {
        if ch.is_alphanumeric() {
            cur.push(ch);
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn contains_phrase_tokens(hay_tokens: &[String], phrase: &[&str]) -> bool {
    if phrase.is_empty() || hay_tokens.len() < phrase.len() {
        return false;
    }
    hay_tokens
        .windows(phrase.len())
        .any(|w| w.iter().zip(phrase.iter()).all(|(a, b)| a == b))
}

fn parse_decimal_speed_mult(raw: &str) -> Option<f64> {
    if !raw.contains('.') && !raw.contains(',') {
        return None;
    }
    let normalized = raw.replace(',', ".");
    let v = normalized.parse::<f64>().ok()?;
    if v.is_finite() && (0.45..=2.20).contains(&v) && (v - 1.0).abs() >= 0.03 {
        Some(v)
    } else {
        None
    }
}

/// Extracts an explicit decimal speed multiplier such as `1.25x`, `0,85x`, `x1.2`, or `×0.8`.
pub fn extract_explicit_speed_multiplier(s: &str) -> Option<f64> {
    let low = s.to_lowercase();
    let parts: Vec<&str> = low
        .split(|c: char| !c.is_alphanumeric() && c != '.' && c != ',' && c != '×')
        .filter(|p| !p.is_empty())
        .collect();
    for (idx, part) in parts.iter().enumerate() {
        for mark in ['x', 'х', '×'] {
            if let Some(num) = part.strip_suffix(mark) {
                if let Some(v) = parse_decimal_speed_mult(num) {
                    return Some(v);
                }
            }
            if let Some(num) = part.strip_prefix(mark) {
                if let Some(v) = parse_decimal_speed_mult(num) {
                    return Some(v);
                }
            }
        }
        if matches!(*part, "x" | "х" | "×") {
            if idx > 0 {
                if let Some(v) = parse_decimal_speed_mult(parts[idx - 1]) {
                    return Some(v);
                }
            }
            if idx + 1 < parts.len() {
                if let Some(v) = parse_decimal_speed_mult(parts[idx + 1]) {
                    return Some(v);
                }
            }
        }
    }
    None
}

fn detect_speed_in_text(s: &str) -> SpeedHint {
    let toks = word_tokens(s);
    if contains_phrase_tokens(&toks, &["sped", "up"])
        || contains_phrase_tokens(&toks, &["speed", "up"])
        || contains_phrase_tokens(&toks, &["fast", "version"])
        || contains_phrase_tokens(&toks, &["fast", "ver"])
        || contains_phrase_tokens(&toks, &["pitched", "up"])
        || contains_phrase_tokens(&toks, &["high", "pitch"])
        || contains_phrase_tokens(&toks, &["спид", "ап"])
        || contains_phrase_tokens(&toks, &["быстрая", "версия"])
        || toks.iter().any(|t| {
            t == "nightcore"
                || t == "spedup"
                || t == "speedup"
                || t == "chipmunk"
                || t == "спидап"
                || t == "найткор"
                || t.starts_with("ускор")
        })
    {
        return SpeedHint::SpedUp;
    }
    if contains_phrase_tokens(&toks, &["slow", "down"])
        || contains_phrase_tokens(&toks, &["slow", "version"])
        || contains_phrase_tokens(&toks, &["slow", "ver"])
        || contains_phrase_tokens(&toks, &["super", "slow"])
        || contains_phrase_tokens(&toks, &["ultra", "slow"])
        || contains_phrase_tokens(&toks, &["mega", "slow"])
        || contains_phrase_tokens(&toks, &["extra", "slow"])
        || contains_phrase_tokens(&toks, &["pitched", "down"])
        || contains_phrase_tokens(&toks, &["low", "pitch"])
        || contains_phrase_tokens(&toks, &["медленная", "версия"])
        || toks.iter().any(|t| {
            t == "slowed"
                || t == "daycore"
                || t == "chopped"
                || t == "screwed"
                || t == "слоу"
                || t == "слоуед"
                || t == "слоуд"
                || t == "реверб"
                || t.starts_with("замедл")
        })
    {
        return SpeedHint::Slowed;
    }
    if let Some(mult) = extract_explicit_speed_multiplier(s) {
        return if mult > 1.0 {
            SpeedHint::SpedUp
        } else {
            SpeedHint::Slowed
        };
    }
    SpeedHint::None
}

fn extract_structural_from_segment(seg: &str, in_bracket_or_suffix: bool, out: &mut BTreeSet<String>) {
    let toks = word_tokens(seg);
    for pair in toks.windows(2) {
        if matches!(pair[0].as_str(), "part" | "pt" | "часть" | "ч") {
            let n = match pair[1].as_str() {
                "1" | "i" | "one" => Some("1"),
                "2" | "ii" | "two" => Some("2"),
                "3" | "iii" | "three" => Some("3"),
                "4" | "iv" | "four" => Some("4"),
                _ => None,
            };
            if let Some(num) = n {
                out.insert(format!("part:{num}"));
            }
        }
    }
    for t in &toks {
        match t.as_str() {
            "ii" => {
                out.insert("part:2".into());
            }
            "iii" => {
                out.insert("part:3".into());
            }
            "remix" | "rmx" | "ремикс" => {
                out.insert("remix".into());
            }
            "vip" => {
                out.insert("vip".into());
            }
            "acoustic" | "unplugged" => {
                out.insert("acoustic".into());
            }
            t_ac if t_ac.starts_with("акустик") => {
                out.insert("acoustic".into());
            }
            "live" | "концерт" if in_bracket_or_suffix => {
                out.insert("live".into());
            }
            _ => {}
        }
    }
}

/// Extracts `SpeedHint` (`SpedUp` / `Slowed`) and structural disambiguators (`part:2`,
/// `remix`, `vip`, `acoustic`, `live`) BEFORE tags/brackets are stripped.
pub fn extract_modifiers(title: &str, artist: Option<&str>) -> QueryModifiers {
    let mut speed = detect_speed_in_text(title);
    if speed == SpeedHint::None {
        if let Some(a) = artist {
            speed = detect_speed_in_text(a);
        }
    }
    let explicit_mult = extract_explicit_speed_multiplier(title)
        .or_else(|| artist.and_then(extract_explicit_speed_multiplier));
    let speed_mult_x100 = explicit_mult.map(|v| (v * 100.0).round() as u16);
    let mut structural = BTreeSet::new();
    extract_structural_from_segment(title, false, &mut structural);

    // Inspect bracketed segments and dash suffixes so `(Live)` / `- Live` are captured
    // without mistaking a main title like `"Live Forever"` for a live cut.
    let mut cur_bracket = String::new();
    let mut depth = 0i32;
    for ch in title.chars() {
        match ch {
            '(' | '[' | '【' => {
                depth += 1;
                if depth == 1 {
                    cur_bracket.clear();
                } else {
                    cur_bracket.push(ch);
                }
            }
            ')' | ']' | '】' => {
                if depth == 1 {
                    extract_structural_from_segment(&cur_bracket, true, &mut structural);
                    cur_bracket.clear();
                } else if depth > 1 {
                    cur_bracket.push(ch);
                }
                depth = (depth - 1).max(0);
            }
            _ if depth > 0 => cur_bracket.push(ch),
            _ => {}
        }
    }
    for sep in [" - ", " – ", " — "] {
        if let Some((_, rhs)) = title.rsplit_once(sep) {
            extract_structural_from_segment(rhs, true, &mut structural);
        }
    }

    QueryModifiers {
        speed,
        speed_mult_x100,
        structural,
    }
}

fn is_structural_bracket(inner: &str) -> bool {
    let mut tags = BTreeSet::new();
    extract_structural_from_segment(inner, true, &mut tags);
    !tags.is_empty()
}

fn is_noise_or_modifier_bracket(inner: &str) -> bool {
    if detect_speed_in_text(inner) != SpeedHint::None {
        return true;
    }
    let low = inner.to_lowercase();
    let padded = format!(" {low} ");
    if [
        " feat.", " feat ", " ft.", " ft ", " featuring ", " prod.", " prod ", " при уч", " уч.",
        "official", "video", "audio", "lyric", "visualizer", "remaster", "deluxe", "edition",
        "explicit", "clean", "bonus", "клип", "премьер", "текст",
    ]
    .iter()
    .any(|m| padded.contains(m))
    {
        return true;
    }
    let toks = word_tokens(inner);
    matches!(toks.as_slice(), [one] if matches!(one.as_str(), "hd" | "hq" | "4k" | "ost" | "mv" | "pv"))
}

fn alnum_count(s: &str) -> usize {
    s.chars().filter(|c| c.is_alphanumeric()).count()
}

fn strip_brackets_smart(text: &str, keep_structural: bool) -> String {
    #[derive(Clone)]
    enum Piece {
        Outside(String),
        Bracket { raw: String, inner: String },
    }
    let mut pieces: Vec<Piece> = Vec::new();
    let mut outside = String::new();
    let mut raw_br = String::new();
    let mut inner_br = String::new();
    let mut depth = 0i32;

    for ch in text.chars() {
        match ch {
            '"' | '«' | '»' | '“' | '”' => {}
            '(' | '[' | '【' => {
                if depth == 0 && !outside.is_empty() {
                    pieces.push(Piece::Outside(std::mem::take(&mut outside)));
                }
                depth += 1;
                raw_br.push(ch);
                if depth > 1 {
                    inner_br.push(ch);
                }
            }
            ')' | ']' | '】' if depth > 0 => {
                raw_br.push(ch);
                depth -= 1;
                if depth == 0 {
                    pieces.push(Piece::Bracket {
                        raw: std::mem::take(&mut raw_br),
                        inner: std::mem::take(&mut inner_br),
                    });
                } else {
                    inner_br.push(ch);
                }
            }
            _ if depth > 0 => {
                raw_br.push(ch);
                inner_br.push(ch);
            }
            _ => outside.push(ch),
        }
    }
    if depth > 0 {
        outside.push_str(&raw_br);
    }
    if !outside.is_empty() {
        pieces.push(Piece::Outside(outside));
    }

    let mut stripped = String::with_capacity(text.len());
    for p in &pieces {
        match p {
            Piece::Outside(s) => stripped.push_str(s),
            Piece::Bracket { raw, inner } => {
                if keep_structural && is_structural_bracket(inner) && !is_noise_or_modifier_bracket(inner) {
                    stripped.push(' ');
                    stripped.push_str(raw);
                    stripped.push(' ');
                } else {
                    stripped.push(' ');
                }
            }
        }
    }

    if alnum_count(&stripped) >= 2 {
        return stripped;
    }

    // Never wipe bracket-only titles like `"(sic)"` to `""`: keep original inner text
    // of non-noise brackets (or all brackets if everything was inside brackets).
    let mut rescued = String::new();
    for p in &pieces {
        match p {
            Piece::Outside(s) => rescued.push_str(s),
            Piece::Bracket { inner, .. } => {
                if !is_noise_or_modifier_bracket(inner) {
                    rescued.push(' ');
                    rescued.push_str(inner);
                    rescued.push(' ');
                }
            }
        }
    }
    if alnum_count(&rescued) > 0 {
        return rescued;
    }
    for p in &pieces {
        if let Piece::Bracket { inner, .. } = p {
            rescued.push(' ');
            rescued.push_str(inner);
        }
    }
    rescued
}

fn is_pure_modifier_phrase(s: &str) -> bool {
    let trimmed = s.trim().trim_matches(['-', '–', '—', '|', '/', '(', ')', '[', ']']).trim();
    if trimmed.is_empty() {
        return true;
    }
    if detect_speed_in_text(trimmed) != SpeedHint::None {
        let toks = word_tokens(trimmed);
        if toks.len() <= 5 {
            return true;
        }
    }
    let low = trimmed.to_lowercase();
    if NOISE.contains(&low.as_str()) || TRAILING_DASH_MODS.contains(&low.as_str()) {
        return true;
    }
    let toks = word_tokens(trimmed);
    if toks.is_empty() {
        return true;
    }
    // e.g. `"Remastered 2021"`, `"2011 Remaster"`, `"Acoustic Version"`, `"Live at Wembley"`
    if toks.len() <= 4
        && toks.iter().any(|t| {
            matches!(
                t.as_str(),
                "remaster"
                    | "remastered"
                    | "slowed"
                    | "reverb"
                    | "nightcore"
                    | "daycore"
                    | "spedup"
                    | "speedup"
                    | "instrumental"
                    | "karaoke"
            ) || t.starts_with("ускор")
                || t.starts_with("замедл")
        })
    {
        return true;
    }
    false
}

/// Cleans bracketed upload noise, credits (`feat.`, `ft.`, `prod. by`, `при уч.`, `уч.`),
/// and trailing noise suffixes with strict word boundaries looped to convergence.
/// Preserves structural song disambiguators (`Part 2`, `Remix`, `VIP`, `Acoustic`, `(Live)`)
/// and never wipes bracket-only titles like `"(sic)"`.
pub fn clean_lyric_part(text: &str) -> String {
    clean_part_inner(text, true)
}

fn clean_core_title(text: &str) -> String {
    let mut s = clean_part_inner(text, false);
    // Also strip unbracketed trailing structural suffixes (`Song Pt. 2` -> `Song`) for core fallback.
    loop {
        let prev = s.clone();
        for sep in [" - ", " – ", " — "] {
            if let Some((lhs, rhs)) = s.rsplit_once(sep) {
                if is_structural_bracket(rhs) && alnum_count(lhs) >= 2 {
                    s = lhs.trim().to_string();
                }
            }
        }
        if s == prev {
            break;
        }
    }
    s
}

fn clean_part_inner(text: &str, keep_structural: bool) -> String {
    let unbracketed = strip_brackets_smart(text, keep_structural);
    let mut s = unbracketed.split_whitespace().collect::<Vec<_>>().join(" ");

    // Strip unbracketed credit tails (`feat.`, `ft.`, `prod. by`, `при уч.`, `уч.`, etc.).
    loop {
        let (lower, bounds) = lower_with_bounds(&s);
        let padded = format!("{lower} ");
        let mut earliest: Option<usize> = None;
        for marker in CREDIT_MARKERS {
            if let Some(low_pos) = padded.find(marker) {
                if low_pos > 0 {
                    if let Some(orig_pos) = orig_pos_for_lower(&bounds, low_pos.min(lower.len())) {
                        if alnum_count(&s[..orig_pos]) >= 1 {
                            earliest = Some(earliest.map_or(orig_pos, |e| e.min(orig_pos)));
                        }
                    }
                }
            }
        }
        if let Some(cut) = earliest {
            s.truncate(cut);
            s = s.trim().trim_end_matches(['-', '–', '—', '|', '/', ',', ';']).trim().to_string();
        } else {
            break;
        }
    }

    // Loop trailing dash-modifiers and word-bounded NOISE suffixes to convergence.
    loop {
        let before = s.clone();

        for sep in [" - ", " – ", " — ", " | "] {
            if let Some((lhs, rhs)) = s.rsplit_once(sep) {
                if alnum_count(lhs) >= 2
                    && (is_pure_modifier_phrase(rhs)
                        || (!keep_structural && is_structural_bracket(rhs)))
                {
                    s = lhs.trim().to_string();
                }
            }
        }

        let (lower, bounds) = lower_with_bounds(&s);
        for n in NOISE {
            if lower.ends_with(n) && lower.len() > n.len() {
                let low_cut = lower.len() - n.len();
                // Require a true non-alphanumeric word/separator boundary before suffix `n`
                // so `"Claudio"` (`'l'` before `"audio"`) and `"Fahd"` (`'a'` before `"hd"`) stay intact!
                let has_boundary = lower[..low_cut]
                    .chars()
                    .last()
                    .is_some_and(|ch| !ch.is_alphanumeric());
                if has_boundary {
                    if let Some(orig_cut) = orig_pos_for_lower(&bounds, low_cut) {
                        if alnum_count(&s[..orig_cut]) >= 1 {
                            s.truncate(orig_cut);
                            s = s
                                .trim_end_matches([' ', '-', '–', '—', '|', '/', '(', ')', '[', ']'])
                                .to_string();
                            break;
                        }
                    }
                }
            }
        }

        if s == before {
            break;
        }
    }

    s.trim().trim_matches(['-', '–', '—', '|', '/', ' ']).to_string()
}

fn clean_artist_raw(artist: &str) -> String {
    let mut s = artist.trim().to_string();
    loop {
        let prev = s.clone();
        for suf in [" - Topic", " - topic", "VEVO", "vevo"] {
            if let Some(rest) = s.strip_suffix(suf) {
                if !rest.trim().is_empty() {
                    s = rest.trim().to_string();
                }
            }
        }
        if s == prev {
            break;
        }
    }
    s
}

fn strip_leading_track_number(title: &str) -> &str {
    let t = title.trim_start();
    let rest = t.strip_prefix('#').unwrap_or(t);
    let digits_len = rest.bytes().take_while(|b| b.is_ascii_digit()).count();
    if !(1..=2).contains(&digits_len) {
        return title;
    }
    let after_digits = &rest[digits_len..];
    // Match `01 - ...`, `01 – ...`, `01 — ...`, `01. ...`, `01) ...`
    if let Some(after_dot) = after_digits.strip_prefix(['.', ')']) {
        let trimmed = after_dot.trim_start();
        if trimmed.len() < after_dot.len() && alnum_count(trimmed) >= 2 {
            return trimmed;
        }
    }
    let sp_trimmed = after_digits.trim_start();
    if sp_trimmed.len() < after_digits.len() {
        for dash in ['-', '–', '—'] {
            if let Some(after_dash) = sp_trimmed.strip_prefix(dash) {
                let rhs = after_dash.trim_start();
                if rhs.len() < after_dash.len() && alnum_count(rhs) >= 2 {
                    return rhs;
                }
            }
        }
    }
    title
}

fn looks_like_uploader(artist: &str) -> bool {
    let a = artist.trim();
    if a.is_empty() {
        return true;
    }
    let low = a.to_lowercase();
    if [
        "upload", "reupload", "channel", "archive", "records", "label", "lyrics", "audio",
        "vibes", "edits", "musik", "канал", "архив", "музыка", "релиз",
    ]
    .iter()
    .any(|h| low.contains(h))
    {
        return true;
    }
    // Single-word handle with no spaces that is all lowercase or has underscores/digits (`grausam`, `user_99`).
    if !a.contains(' ') {
        let all_lower = a.chars().any(|c| c.is_alphabetic()) && a.chars().all(|c| !c.is_uppercase());
        let has_handle_punct = a.contains('_') || a.chars().filter(|c| c.is_ascii_digit()).count() >= 3;
        if all_lower || has_handle_punct {
            return true;
        }
    }
    false
}

fn can_split_tight_hyphen(lhs: &str, rhs: &str) -> bool {
    let l = lhs.trim();
    let r = rhs.trim();
    if alnum_count(l) < 2 || alnum_count(r) < 2 {
        return false;
    }
    if l.chars().all(|c| c.is_ascii_digit()) || r.chars().all(|c| c.is_ascii_digit()) {
        return false;
    }
    let l_low = fold_yo_str(&l.to_lowercase());
    let r_low = fold_yo_str(&r.to_lowercase());
    let l_last = l_low.split_whitespace().last().unwrap_or("");
    let r_first = r_low.split_whitespace().next().unwrap_or("");
    const HYPHEN_PREFIXES: &[&str] = &[
        "lo", "hi", "sci", "non", "anti", "pre", "post", "re", "co", "ex", "de", "un", "self",
        "all", "one", "two", "sub", "mid", "hip", "k", "j", "g", "x", "e", "по", "из", "во", "ко",
        "не", "пол", "экс", "санкт", "ростов", "комсомольск",
    ];
    const HYPHEN_SUFFIXES: &[&str] = &[
        "то", "либо", "нибудь", "таки", "ка", "с", "де", "fi", "pop", "hop", "up", "in", "out",
        "on", "off", "by", "ray", "men", "man",
    ];
    !HYPHEN_PREFIXES.contains(&l_last) && !HYPHEN_SUFFIXES.contains(&r_first)
}

struct CleanedQuery {
    artist: String,
    track: String,
    /// True when `artist` was extracted from `"Artist - Track"` inside `title`.
    extracted_from_title: bool,
    /// Cleaned original `artist` parameter (preserved so `"Album - Song"` by `"Artist"` still matches).
    channel_artist: String,
    /// Raw artist source strings for multi-artist token extraction.
    artist_sources: Vec<String>,
    modifiers: QueryModifiers,
}

fn analyze_query(title: &str, artist: Option<&str>) -> CleanedQuery {
    let modifiers = extract_modifiers(title, artist);
    let raw_artist = clean_artist_raw(artist.unwrap_or_default());
    let cleaned_channel = clean_lyric_part(&raw_artist);
    let stripped_title = strip_leading_track_number(title);

    // 1. Spaced separators (` - `, ` – `, ` — `, ` | `)
    for sep in [" - ", " – ", " — ", " | "] {
        if let Some((lhs, rhs)) = stripped_title.split_once(sep) {
            if !is_pure_modifier_phrase(rhs) {
                let (a, t) = (clean_lyric_part(lhs), clean_lyric_part(rhs));
                if !a.is_empty() && !t.is_empty() {
                    let mut sources = vec![lhs.to_string(), a.clone()];
                    if !raw_artist.is_empty() && !looks_like_uploader(&raw_artist) {
                        sources.push(raw_artist.clone());
                    }
                    return CleanedQuery {
                        artist: a,
                        track: t,
                        extracted_from_title: true,
                        channel_artist: cleaned_channel,
                        artist_sources: sources,
                        modifiers,
                    };
                }
            }
        }
    }

    // 2. Unspaced em-dash / en-dash (`Artist—Track`, `Artist —Track`, `Artist–Track`)
    for sep in ['—', '–'] {
        if let Some((lhs, rhs)) = stripped_title.split_once(sep) {
            if !is_pure_modifier_phrase(rhs) && can_split_tight_hyphen(lhs, rhs) {
                let (a, t) = (clean_lyric_part(lhs), clean_lyric_part(rhs));
                if !a.is_empty() && !t.is_empty() {
                    let mut sources = vec![lhs.to_string(), a.clone()];
                    if !raw_artist.is_empty() && !looks_like_uploader(&raw_artist) {
                        sources.push(raw_artist.clone());
                    }
                    return CleanedQuery {
                        artist: a,
                        track: t,
                        extracted_from_title: true,
                        channel_artist: cleaned_channel,
                        artist_sources: sources,
                        modifiers,
                    };
                }
            }
        }
    }

    // 3. Tight ASCII hyphen (`Artist-Track`) ONLY when artist is empty or looks like an uploader
    if looks_like_uploader(&raw_artist) {
        if let Some((lhs, rhs)) = stripped_title.split_once('-') {
            if !is_pure_modifier_phrase(rhs) && can_split_tight_hyphen(lhs, rhs) {
                let (a, t) = (clean_lyric_part(lhs), clean_lyric_part(rhs));
                if !a.is_empty() && !t.is_empty() {
                    return CleanedQuery {
                        artist: a.clone(),
                        track: t,
                        extracted_from_title: true,
                        channel_artist: cleaned_channel,
                        artist_sources: vec![lhs.to_string(), a],
                        modifiers,
                    };
                }
            }
        }
    }

    let mut track = clean_lyric_part(stripped_title);
    let a = cleaned_channel.clone();

    // 4. `"Artist Title"` uploads without a dash: drop artist prefix ONLY on word/separator boundary!
    if !a.is_empty() {
        let (track_low, track_bounds) = lower_with_bounds(&track);
        let a_low = a.to_lowercase();
        if let Some(rest_low) = track_low.strip_prefix(&a_low) {
            let boundary_ok = rest_low
                .chars()
                .next()
                .is_some_and(|ch| !ch.is_alphanumeric());
            if boundary_ok && !rest_low.trim().is_empty() {
                if let Some(orig_start) = orig_pos_for_lower(&track_bounds, a_low.len()) {
                    let candidate = track[orig_start..]
                        .trim()
                        .trim_matches(['-', '–', '—', '|', '/', ':', ' '])
                        .to_string();
                    if !candidate.is_empty() {
                        track = candidate;
                    }
                }
            }
        }
    }

    let mut sources = Vec::new();
    if !raw_artist.is_empty() {
        sources.push(raw_artist);
    }
    if !a.is_empty() {
        sources.push(a.clone());
    }
    CleanedQuery {
        artist: a,
        track,
        extracted_from_title: false,
        channel_artist: cleaned_channel,
        artist_sources: sources,
        modifiers,
    }
}

/// `(artist, track)` to look up. `"Artist - Title"` uploads win over re-uploader channel names.
pub fn clean_query(title: &str, artist: Option<&str>) -> (String, String) {
    let q = analyze_query(title, artist);
    (q.artist, q.track)
}

fn norm(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .map(fold_yo_char)
        .filter(|c| c.is_alphanumeric())
        .collect()
}

fn split_artist_entities(raw: &str) -> Vec<String> {
    let mut s = clean_artist_raw(raw);
    for ch in ['(', ')', '[', ']', '【', '】'] {
        s = s.replace(ch, " , ");
    }
    let mut lowered = fold_yo_str(&s.to_lowercase());
    for sep in [
        " featuring ",
        " feat. ",
        " feat ",
        " ft. ",
        " ft ",
        " при участии ",
        " при уч. ",
        " при уч ",
        " уч. ",
        " prod. by ",
        " prod by ",
        " with ",
        " and ",
        " vs. ",
        " vs ",
        " x ",
        " × ",
        " и ",
        " + ",
    ] {
        if sep.contains("prod") {
            if let Some((head, _)) = lowered.split_once(sep) {
                lowered = head.to_string();
            }
        } else {
            lowered = lowered.replace(sep, ",");
        }
    }
    let mut out = Vec::new();
    for part in lowered.split([',', '&', ';', '/']) {
        let p = part.trim();
        if !p.is_empty() && norm(p).chars().count() >= 1 {
            out.push(p.to_string());
        }
    }
    out
}

/// Token-safe similarity between two single artist/title strings:
/// NEVER grants substring credit unless normalized length `>= 4` AND all word tokens of the
/// shorter string match full word tokens in the longer string!
fn token_safe_sim(a_raw: &str, b_raw: &str) -> f64 {
    let na = norm(a_raw);
    let nb = norm(b_raw);
    if na.is_empty() || nb.is_empty() {
        return 0.0;
    }
    if na == nb {
        return 1.0;
    }
    let lev = strsim::normalized_levenshtein(&na, &nb);
    let min_chars = na.chars().count().min(nb.chars().count());
    if min_chars >= 4 {
        let ta = word_tokens(a_raw);
        let tb = word_tokens(b_raw);
        if !ta.is_empty() && !tb.is_empty() {
            let (shorter, longer) = if ta.len() <= tb.len() { (&ta, &tb) } else { (&tb, &ta) };
            if shorter.iter().all(|tok| longer.iter().any(|lt| lt == tok)) {
                return lev.max(0.90);
            }
        }
    }
    lev
}

fn score_artist_match(q: &CleanedQuery, cand_artist_raw: &str) -> f64 {
    let cand_clean = clean_artist_raw(cand_artist_raw);
    if q.artist.is_empty() && q.artist_sources.is_empty() {
        return 0.5;
    }

    let cand_entities = split_artist_entities(&cand_clean);
    let mut best = token_safe_sim(&q.artist, &cand_clean);
    if !q.channel_artist.is_empty() {
        best = best.max(token_safe_sim(&q.channel_artist, &cand_clean));
    }

    let mut query_entities = Vec::new();
    for src in &q.artist_sources {
        for e in split_artist_entities(src) {
            if !query_entities.contains(&e) {
                query_entities.push(e);
            }
        }
    }

    for qe in &query_entities {
        for ce in &cand_entities {
            let sim = token_safe_sim(qe, ce);
            // Primary artist matching one of candidate's artist entities gets up to 0.96..1.0
            best = best.max(sim * 0.98);
        }
    }

    // Token-set overlap bonus when a multi-artist collaboration is listed in reverse order (`A & B` vs `B, A`)
    if query_entities.len() >= 2 && cand_entities.len() >= 2 {
        let matched = query_entities
            .iter()
            .filter(|qe| cand_entities.iter().any(|ce| token_safe_sim(qe, ce) >= 0.88))
            .count();
        if matched == query_entities.len() && matched == cand_entities.len() {
            best = 1.0;
        } else if matched >= 1 {
            best = best.max(0.85);
        }
    }

    best
}

fn artist_passes_gate(q: &CleanedQuery, ascore: f64, cand_artist_raw: &str) -> bool {
    if q.artist.is_empty() {
        return true;
    }
    if q.extracted_from_title {
        let extracted_sim = score_single_against_entities(&q.artist, cand_artist_raw);
        if extracted_sim >= 0.65 {
            return true;
        }
        if !q.channel_artist.is_empty() && !looks_like_uploader(&q.channel_artist) {
            let chan_sim = score_single_against_entities(&q.channel_artist, cand_artist_raw);
            return chan_sim >= 0.55;
        }
        return false;
    }
    ascore >= 0.55
}

fn score_single_against_entities(single: &str, cand_artist_raw: &str) -> f64 {
    let cand_clean = clean_artist_raw(cand_artist_raw);
    let mut best = token_safe_sim(single, &cand_clean);
    let se = split_artist_entities(single);
    let ce = split_artist_entities(&cand_clean);
    for a in &se {
        for b in &ce {
            best = best.max(token_safe_sim(a, b) * 0.98);
        }
    }
    best
}

fn structural_penalty(want: &BTreeSet<String>, cand_title: &str) -> Option<f64> {
    let cand_mods = extract_modifiers(cand_title, None).structural;
    let mut pen = 0.0;

    // Part N mismatch is a completely different song (`Part 1` vs `Part 2`).
    let want_parts: Vec<&String> = want.iter().filter(|s| s.starts_with("part:")).collect();
    let cand_parts: Vec<&String> = cand_mods.iter().filter(|s| s.starts_with("part:")).collect();
    if !want_parts.is_empty() && want_parts != cand_parts {
        return None;
    }
    if want_parts.is_empty() && !cand_parts.is_empty() {
        pen += 0.55;
    }

    for tag in ["remix", "vip", "acoustic", "live"] {
        let w = want.contains(tag);
        let c = cand_mods.contains(tag);
        if w && !c {
            pen += 0.30;
        } else if !w && c {
            pen += 0.45;
        }
    }
    Some(pen)
}

struct EvaluatedCandidate {
    score: f64,
    lyrics: Lyrics,
    dedup_sig: String,
}

fn evaluate_record(
    r: Record,
    q: &CleanedQuery,
    duration: Option<f64>,
) -> Option<EvaluatedCandidate> {
    if !r.has_text() {
        return None;
    }

    let struct_pen = structural_penalty(&q.modifiers.structural, &r.track_name)?;
    let cand_clean_t = clean_lyric_part(&r.track_name);
    let cand_core_t = clean_core_title(&r.track_name);
    let q_core_t = clean_core_title(&q.track);

    let ts_full = token_safe_sim(&cand_clean_t, &q.track);
    let ts_core = token_safe_sim(&cand_core_t, &q_core_t);
    let ts = ts_full.max(ts_core - struct_pen * 0.5);
    if ts < 0.65 {
        return None;
    }
    // When artist is completely unknown, require high title certainty to prevent homonym noise.
    if q.artist.is_empty() && ts < 0.90 {
        return None;
    }

    let ascore = score_artist_match(q, &r.artist_name);
    if !artist_passes_gate(q, ascore, &r.artist_name) {
        return None;
    }

    let td = duration.filter(|&d| d > 0.0);
    let mut synced = r
        .synced_lyrics
        .as_deref()
        .map(|s| parse_lrc_with_hint(s, td.or(r.duration)))
        .unwrap_or_default();
    let plain = match r.plain_lyrics.as_ref().filter(|s| !s.trim().is_empty()) {
        Some(p) => p.trim().to_string(),
        None => synced
            .iter()
            .map(|l| l.text.as_str())
            .filter(|t| !t.is_empty())
            .collect::<Vec<_>>()
            .join("\n"),
    };

    if !synced_is_complete(&plain, &synced) {
        synced.clear();
    }

    // Duration validation & speed scaling
    let mut dur_bonus = 0.0f64;
    if let Some(track_dur) = td {
        if !synced.is_empty() {
            if let Some(ld) = r.duration.filter(|&d| d > 0.0) {
                let diff = track_dur - ld;
                let ratio = track_dur / ld;
                if (q.modifiers.speed == SpeedHint::SpedUp && (0.48..=0.97).contains(&ratio))
                    || (q.modifiers.speed == SpeedHint::Slowed && (1.03..=2.10).contains(&ratio))
                {
                    for line in &mut synced {
                        line.time_sec = ((line.time_sec * ratio) * 100.0).round() / 100.0;
                    }
                    dur_bonus = 0.28;
                } else if diff.abs() <= 8.0 {
                    dur_bonus = 0.35 * (1.0 - diff.abs() / 8.0);
                } else if diff > 8.0 && diff <= 40.0 && q.modifiers.speed != SpeedHint::Slowed {
                    // MV outro / beat tail: cues 0..ld line up 1:1!
                    dur_bonus = 0.12 * (1.0 - (diff - 8.0) / 32.0);
                } else {
                    // Unexplained duration mismatch: NEVER return mismatched synced LRC!
                    synced.clear();
                    if ts < 0.90 || (!q.artist.is_empty() && ascore < 0.75) {
                        return None;
                    }
                }
            } else if let Some(mult_x100) = q.modifiers.speed_mult_x100 {
                let ratio = 100.0 / (mult_x100 as f64);
                if (q.modifiers.speed == SpeedHint::SpedUp && (0.48..=0.97).contains(&ratio))
                    || (q.modifiers.speed == SpeedHint::Slowed && (1.03..=2.10).contains(&ratio))
                {
                    for line in &mut synced {
                        line.time_sec = ((line.time_sec * ratio) * 100.0).round() / 100.0;
                    }
                    dur_bonus = 0.25;
                } else if let Some(last_cue) = synced.last().map(|l| l.time_sec) {
                    if last_cue > track_dur + 3.0 || track_dur > last_cue + 75.0 {
                        synced.clear();
                        if ts < 0.90 || (!q.artist.is_empty() && ascore < 0.75) {
                            return None;
                        }
                    }
                }
            } else if let Some(last_cue) = synced.last().map(|l| l.time_sec) {
                if last_cue > track_dur + 3.0 || track_dur > last_cue + 75.0 {
                    synced.clear();
                    if ts < 0.90 || (!q.artist.is_empty() && ascore < 0.75) {
                        return None;
                    }
                }
            }
        } else if let Some(ld) = r.duration.filter(|&d| d > 0.0) {
            let diff = (track_dur - ld).abs();
            if diff <= 8.0 {
                dur_bonus = 0.20 * (1.0 - diff / 8.0);
            } else if diff > 40.0 && q.modifiers.speed == SpeedHint::None {
                if ts < 0.90 || (!q.artist.is_empty() && ascore < 0.75) {
                    return None;
                }
            }
        }
    }

    if !r.instrumental && plain.trim().is_empty() && synced.is_empty() {
        return None;
    }

    let synced_bonus = if !synced.is_empty() { 1.1 } else { 0.0 };
    let score = ts + ascore + synced_bonus + dur_bonus - struct_pen;
    if score < 1.25 {
        return None;
    }

    let sig_sample: String = plain.chars().filter(|c| c.is_alphanumeric()).take(96).collect();
    let dedup_sig = format!(
        "{}:{}:{}",
        !synced.is_empty(),
        synced.len(),
        sig_sample.to_lowercase()
    );

    Some(EvaluatedCandidate {
        score,
        lyrics: Lyrics {
            plain,
            synced,
            instrumental: r.instrumental,
        },
        dedup_sig,
    })
}

fn rank_candidates(
    records: Vec<Record>,
    q: &CleanedQuery,
    duration: Option<f64>,
) -> Vec<EvaluatedCandidate> {
    let mut evals: Vec<EvaluatedCandidate> = records
        .into_iter()
        .filter_map(|r| evaluate_record(r, q, duration))
        .collect();
    evals.sort_by(|a, b| {
        b.score
            .partial_cmp(&a.score)
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    let mut seen = BTreeSet::new();
    evals.retain(|c| seen.insert(c.dedup_sig.clone()));
    evals
}

#[cfg(test)]
fn pick_best(records: Vec<Record>, artist: &str, track: &str, duration: Option<f64>) -> Option<Lyrics> {
    let q = analyze_query(track, (!artist.is_empty()).then_some(artist));
    rank_candidates(records, &q, duration)
        .into_iter()
        .next()
        .map(|c| c.lyrics)
}

// ---------------------------------------------------------------------------
// Network
// ---------------------------------------------------------------------------

const MAX_RESPONSE_BYTES: usize = 2 * 1024 * 1024;
static CACHE_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn is_safe_lyrics_redirect(url: &reqwest::Url) -> bool {
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
        return false;
    }
    if url.port().is_some_and(|p| p != 443) {
        return false;
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    let h = host.trim_end_matches('.').to_ascii_lowercase();
    h == "lrclib.net" || h.ends_with(".lrclib.net")
}

static CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .user_agent("PolyMusic/1.4 (https://music.polyhrome.online)")
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 3 {
                return attempt.error("too many redirects");
            }
            if !is_safe_lyrics_redirect(attempt.url()) {
                return attempt.error("blocked lyrics redirect target");
            }
            attempt.follow()
        }))
        .build()
        .unwrap_or_default()
});

const API: &str = "https://lrclib.net/api";

async fn read_json_bounded<T: serde::de::DeserializeOwned>(
    mut resp: reqwest::Response,
    max_bytes: usize,
) -> Result<T, String> {
    if resp.content_length().is_some_and(|n| n > max_bytes as u64) {
        return Err("LRCLIB response too large".into());
    }
    let mut buf = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(|e| e.to_string())? {
        if buf.len().saturating_add(chunk.len()) > max_bytes {
            return Err("LRCLIB response too large".into());
        }
        buf.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&buf).map_err(|e| e.to_string())
}

async fn get_exact(track: &str, artist: &str, dur_sec: u64) -> Result<Option<Record>, String> {
    let dur_s = dur_sec.to_string();
    let resp = CLIENT
        .get(format!("{API}/get"))
        .query(&[
            ("track_name", track),
            ("artist_name", artist),
            ("duration", dur_s.as_str()),
        ])
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !resp.status().is_success() {
        return Err(format!("LRCLIB: HTTP {}", resp.status()));
    }
    read_json_bounded::<Record>(resp, MAX_RESPONSE_BYTES).await.map(Some)
}

async fn search(params: &[(&str, &str)]) -> Result<Vec<Record>, String> {
    let resp = CLIENT
        .get(format!("{API}/search"))
        .query(params)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("LRCLIB: HTTP {}", resp.status()));
    }
    read_json_bounded::<Vec<Record>>(resp, MAX_RESPONSE_BYTES).await
}

/// Looks the song up online. `Ok(None)` = LRCLIB answered but had no verified text for it.
pub async fn fetch(
    title: &str,
    artist: Option<&str>,
    duration: Option<f64>,
) -> Result<Option<Lyrics>, String> {
    fetch_with_opts(title, artist, duration, 0).await
}

pub async fn fetch_with_opts(
    title: &str,
    artist: Option<&str>,
    duration: Option<f64>,
    alt: usize,
) -> Result<Option<Lyrics>, String> {
    let cands = collect_online_candidates(title, artist, duration, alt).await?;
    if cands.is_empty() {
        return Ok(None);
    }
    Ok(Some(cands[alt % cands.len()].clone()))
}

async fn collect_online_candidates(
    title: &str,
    artist: Option<&str>,
    duration: Option<f64>,
    alt: usize,
) -> Result<Vec<Lyrics>, String> {
    let q = analyze_query(title, artist);
    if q.track.is_empty() {
        return Ok(Vec::new());
    }

    let mut all_records: Vec<Record> = Vec::new();
    let mut any_ok = false;
    let mut last_err: Option<String> = None;

    // 1. Exact `/api/get` lookup when artist, title, and studio duration are known.
    if !q.artist.is_empty() && q.modifiers.speed == SpeedHint::None {
        if let Some(d) = duration.filter(|&d| d > 0.0) {
            match get_exact(&q.track, &q.artist, d.round() as u64).await {
                Ok(Some(rec)) => {
                    any_ok = true;
                    all_records.push(rec);
                    let ranked = rank_candidates(all_records.clone(), &q, duration);
                    if alt == 0 && ranked.first().is_some_and(|c| !c.lyrics.synced.is_empty()) {
                        return Ok(ranked.into_iter().map(|c| c.lyrics).collect());
                    }
                }
                Ok(None) => any_ok = true,
                Err(e) => last_err = Some(e),
            }
        }
    }

    // 2. `/api/search` waterfall — NEVER exit early on plain-only results!
    let mut attempts: Vec<Vec<(&str, String)>> = Vec::new();
    if !q.artist.is_empty() {
        attempts.push(vec![
            ("track_name", q.track.clone()),
            ("artist_name", q.artist.clone()),
        ]);
    }
    let full_q = format!("{} {}", q.artist, q.track).trim().to_string();
    attempts.push(vec![("q", full_q.clone())]);

    let yo_q = fold_yo_str(&full_q);
    if yo_q != full_q {
        attempts.push(vec![("q", yo_q)]);
    }

    let core_t = clean_core_title(&q.track);
    if !core_t.is_empty() && core_t != q.track {
        attempts.push(vec![(
            "q",
            format!("{} {}", q.artist, core_t).trim().to_string(),
        )]);
    }

    attempts.push(vec![("track_name", q.track.clone())]);

    let mut seen_queries = BTreeSet::new();
    for params in attempts {
        let sig = params
            .iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("&");
        if !seen_queries.insert(sig) {
            continue;
        }
        let borrowed: Vec<(&str, &str)> = params.iter().map(|(k, v)| (*k, v.as_str())).collect();
        match search(&borrowed).await {
            Ok(records) => {
                any_ok = true;
                all_records.extend(records);
                let ranked = rank_candidates(all_records.clone(), &q, duration);
                let has_strong_synced = ranked
                    .first()
                    .is_some_and(|c| !c.lyrics.synced.is_empty() && c.score >= 2.8);
                if alt == 0 && has_strong_synced {
                    return Ok(ranked.into_iter().map(|c| c.lyrics).collect());
                }
            }
            Err(e) => last_err = Some(e),
        }
    }

    let ranked = rank_candidates(all_records, &q, duration);
    if !ranked.is_empty() || any_ok {
        Ok(ranked.into_iter().map(|c| c.lyrics).collect())
    } else {
        Err(last_err.unwrap_or_else(|| "LRCLIB lookup failed".into()))
    }
}

// ---------------------------------------------------------------------------
// Cache (`v2`): one JSON file per song+modifier+duration bucket under `<data_dir>/lyrics/`.
// ---------------------------------------------------------------------------

const NEGATIVE_TTL: Duration = Duration::from_secs(7 * 24 * 3600);
const PLAIN_TTL: Duration = Duration::from_secs(30 * 24 * 3600);

#[derive(Serialize, Deserialize)]
struct CacheEntry {
    lyrics: Option<Lyrics>,
    #[serde(default)]
    alternates: Vec<Lyrics>,
    fetched_at: u64,
}

pub fn cache_key(title: &str, artist: Option<&str>) -> String {
    cache_key_for(title, artist, None)
}

pub fn cache_key_for(title: &str, artist: Option<&str>, duration: Option<f64>) -> String {
    let q = analyze_query(title, artist);
    let mods = q.modifiers.structural.iter().cloned().collect::<Vec<_>>().join(",");
    let dur_bucket = duration
        .filter(|&d| d > 0.0)
        .map(|d| (d.round() as u64) / 5)
        .unwrap_or(0);
    let id = format!(
        "v2|{}|{}|{}|{}|{}",
        norm(&q.artist),
        norm(&q.track),
        q.modifiers.speed.as_key_tag(),
        mods,
        dur_bucket
    );
    format!("v2:{}", &blake3::hash(id.as_bytes()).to_hex()[..24])
}

fn is_windows_reserved_device_name(stem: &str) -> bool {
    let upper = stem.to_ascii_uppercase();
    matches!(
        upper.as_str(),
        "CON"
            | "PRN"
            | "AUX"
            | "NUL"
            | "COM1"
            | "COM2"
            | "COM3"
            | "COM4"
            | "COM5"
            | "COM6"
            | "COM7"
            | "COM8"
            | "COM9"
            | "LPT1"
            | "LPT2"
            | "LPT3"
            | "LPT4"
            | "LPT5"
            | "LPT6"
            | "LPT7"
            | "LPT8"
            | "LPT9"
    )
}

fn cache_path(dir: &Path, key: &str) -> PathBuf {
    // Restrict filename strictly to `[A-Za-z0-9_-]` (mapping `:` -> `_` for standard `v2:...`
    // keys so existing disk caches stay compatible while blocking path traversal and Windows
    // reserved DOS device names like `CON.json` / `NUL.json`).
    let is_clean_key = !key.is_empty()
        && key.len() <= 128
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b':'));
    let candidate = if is_clean_key {
        key.replace(':', "_")
    } else {
        String::new()
    };
    let safe_file = if !candidate.is_empty() && !is_windows_reserved_device_name(&candidate) {
        candidate
    } else {
        format!("k_{}", &blake3::hash(key.as_bytes()).to_hex()[..24])
    };
    dir.join("lyrics").join(format!("{safe_file}.json"))
}

#[cfg(windows)]
fn atomic_replace_file(src: &Path, dst: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
    const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
    extern "system" {
        fn MoveFileExW(
            lpExistingFileName: *const u16,
            lpNewFileName: *const u16,
            dwFlags: u32,
        ) -> i32;
    }
    let src_w: Vec<u16> = src.as_os_str().encode_wide().chain(Some(0)).collect();
    let dst_w: Vec<u16> = dst.as_os_str().encode_wide().chain(Some(0)).collect();
    let ok = unsafe {
        MoveFileExW(
            src_w.as_ptr(),
            dst_w.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    };
    if ok != 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

#[cfg(not(windows))]
fn atomic_replace_file(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::rename(src, dst)
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn load_cached_entry_raw(dir: &Path, key: &str) -> Option<CacheEntry> {
    let raw = std::fs::read_to_string(cache_path(dir, key)).ok()?;
    serde_json::from_str(&raw).ok()
}

fn load_cached_entry(dir: &Path, key: &str) -> Option<CacheEntry> {
    let entry = load_cached_entry_raw(dir, key)?;
    let age = now().saturating_sub(entry.fetched_at);
    match &entry.lyrics {
        None if age > NEGATIVE_TTL.as_secs() => return None,
        Some(l) if !l.instrumental && l.synced.is_empty() && age > PLAIN_TTL.as_secs() => {
            return None;
        }
        _ => {}
    }
    Some(entry)
}

/// `Some(Some(_))` = cached text, `Some(None)` = recently confirmed missing,
/// `None` = not cached (or TTL expired).
pub fn load_cached(dir: &Path, key: &str) -> Option<Option<Lyrics>> {
    load_cached_entry(dir, key).map(|e| e.lyrics)
}

pub fn save_cached(dir: &Path, key: &str, lyrics: Option<&Lyrics>) {
    let alts: Vec<Lyrics> = lyrics.cloned().into_iter().collect();
    save_cached_candidates(dir, key, &alts);
}

fn save_cached_candidates(dir: &Path, key: &str, cands: &[Lyrics]) {
    let path = cache_path(dir, key);
    let Some(parent) = path.parent() else {
        return;
    };
    if std::fs::create_dir_all(parent).is_err() {
        return;
    }
    let entry = CacheEntry {
        lyrics: cands.first().cloned(),
        alternates: cands.iter().take(4).cloned().collect(),
        fetched_at: now(),
    };
    let Ok(json) = serde_json::to_string(&entry) else {
        return;
    };
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("lyrics.json");
    let pid = std::process::id();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    for attempt in 0u32..8 {
        let seq = CACHE_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tag_src = format!("{pid}:{seq}:{nanos}:{attempt}:{key}");
        let nonce = &blake3::hash(tag_src.as_bytes()).to_hex()[..16];
        let tmp = parent.join(format!("{file_name}.tmp.{pid}.{nonce}"));
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        match opts.open(&tmp) {
            Ok(mut f) => {
                if f.write_all(json.as_bytes()).is_ok() {
                    drop(f);
                    if atomic_replace_file(&tmp, &path).is_err() {
                        let _ = std::fs::remove_file(&tmp);
                    }
                } else {
                    drop(f);
                    let _ = std::fs::remove_file(&tmp);
                }
                return;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(_) => return,
        }
    }
}

fn commit_or_preserve_cache(
    dir: &Path,
    key: &str,
    prior: Option<CacheEntry>,
    cands: &[Lyrics],
    alt: usize,
) -> Option<Lyrics> {
    if cands.is_empty() {
        if let Some(prev) = prior.filter(|e| e.lyrics.is_some()) {
            if alt == 0 || prev.alternates.is_empty() {
                return prev.lyrics;
            }
            return Some(prev.alternates[alt % prev.alternates.len()].clone());
        }
        save_cached_candidates(dir, key, cands);
        return None;
    }
    save_cached_candidates(dir, key, cands);
    Some(cands[alt % cands.len()].clone())
}

/// Cache first, then LRCLIB; a definitive answer is written back to the cache.
/// Network errors are not cached, so the next open retries.
pub async fn get(
    dir: &Path,
    title: &str,
    artist: Option<&str>,
    duration: Option<f64>,
) -> Result<Option<Lyrics>, String> {
    get_with_opts(dir, title, artist, duration, LookupOpts::default()).await
}

pub async fn get_with_opts(
    dir: &Path,
    title: &str,
    artist: Option<&str>,
    duration: Option<f64>,
    opts: LookupOpts,
) -> Result<Option<Lyrics>, String> {
    let key = cache_key_for(title, artist, duration);
    let prior = load_cached_entry_raw(dir, &key);
    if !opts.refresh {
        if let Some(entry) = load_cached_entry(dir, &key) {
            if opts.alt == 0 || entry.alternates.is_empty() {
                return Ok(entry.lyrics);
            }
            return Ok(Some(entry.alternates[opts.alt % entry.alternates.len()].clone()));
        }
    }
    let cands = collect_online_candidates(title, artist, duration, opts.alt).await?;
    Ok(commit_or_preserve_cache(dir, &key, prior, &cands, opts.alt))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lrc_parsing() {
        let l = parse_lrc("[ar:X]\n[00:12.50] Hello\n[01:02.00][00:05.00]Twice\n[00:20.00]\nbad line");
        assert_eq!(
            l.iter().map(|x| (x.time_sec, x.text.as_str())).collect::<Vec<_>>(),
            vec![(5.0, "Twice"), (12.5, "Hello"), (20.0, ""), (62.0, "Twice")]
        );
    }

    #[test]
    fn lrc_hardened_stamps_offset_karaoke_cjk_merge_and_interpolation() {
        // Colon centiseconds/ms (`[mm:ss:xx]` / `[mm:ss:xxx]`), `[hh:mm:ss.xx]`, `[mm.ss.xx]`, `[offset]`
        let src = "\
[offset:+500]
[00:00.000] 作词 : 张三
[00:00.500] 作曲：李四
[00:01:20] <00:01.20>First <00:01.60>line
[00:01:22] (Backing vocal)
[00.05.50] Dot format[00:05.80] clean
Untimed interlude line
[00:11.500] Line three
[01:00:02.00] Hour mark";
        let l = parse_lrc(src);
        assert_eq!(l.len(), 5);
        // `1.20 + 0.50 = 1.70`, and `1.22 + 0.50 = 1.72` (within 40ms -> merged via `\n`!)
        assert!((l[0].time_sec - 1.70).abs() < 1e-6);
        assert_eq!(l[0].text, "First line\n(Backing vocal)");
        // `5.50 + 0.50 = 6.00`
        assert!((l[1].time_sec - 6.00).abs() < 1e-6);
        assert_eq!(l[1].text, "Dot format clean");
        // Untimed interlude interpolated halfway between `5.50` and `11.50` -> `8.50 + 0.50 = 9.00`
        assert!((l[2].time_sec - 9.00).abs() < 1e-6);
        assert_eq!(l[2].text, "Untimed interlude line");
        assert!((l[3].time_sec - 12.00).abs() < 1e-6);
        assert!((l[4].time_sec - 3602.50).abs() < 1e-6);

        // Negative offset clamps at 0.0 and deduplicates identical lines at same timestamp
        let l2 = parse_lrc("[offset:-2000]\n[00:01.00]Same\n[00:01.00]Same\n[00:05:500]Ms");
        assert_eq!(l2.len(), 2);
        assert_eq!(l2[0].time_sec, 0.0);
        assert_eq!(l2[0].text, "Same");
        assert!((l2[1].time_sec - 3.5).abs() < 1e-6);
    }

    #[test]
    fn current_line_lookup() {
        let l = parse_lrc("[00:05.00]a\n[00:10.00]b");
        assert_eq!(current_line(&l, 1.0), None);
        assert_eq!(current_line(&l, 5.0), Some(0));
        assert_eq!(current_line(&l, 99.0), Some(1));
    }

    #[test]
    fn query_cleaning() {
        assert_eq!(
            clean_query("Lil Peep - Buzzin' (Official Video)", Some("grausam")),
            ("Lil Peep".into(), "Buzzin'".into())
        );
        assert_eq!(
            clean_query("FACE - Рэйман", Some("FACE")),
            ("FACE".into(), "Рэйман".into())
        );
        assert_eq!(
            clean_query("Benz Truck", Some("Lil Peep - Topic")),
            ("Lil Peep".into(), "Benz Truck".into())
        );
        assert_eq!(
            clean_query("right here (feat. Horse Head)", Some("Lil Peep")),
            ("Lil Peep".into(), "right here".into())
        );
        assert_eq!(
            clean_query("Song ft. Someone Official Audio", Some("A")),
            ("A".into(), "Song".into())
        );
        assert_eq!(
            clean_query("Lil Peep Benz Truck", Some("Lil Peep")),
            ("Lil Peep".into(), "Benz Truck".into())
        );
    }

    #[test]
    fn noise_word_boundaries_convergence_brackets_and_dash_splitting() {
        // Word boundaries: NEVER truncate "Claudio" or "Fahd" or artist prefix inside "Apple"
        assert_eq!(clean_lyric_part("Claudio"), "Claudio");
        assert_eq!(clean_lyric_part("Fahd"), "Fahd");
        assert_eq!(clean_query("Apple", Some("A")), ("A".into(), "Apple".into()));

        // Convergence loop on stacked brackets & suffixes
        assert_eq!(clean_lyric_part("Song (Official Video) [HD]"), "Song");
        assert_eq!(clean_lyric_part("Song Official Video HD"), "Song");
        assert_eq!(clean_lyric_part("Трек (при уч. Друг) prod. by Beatmaker"), "Трек");

        // Bracket-only title `(sic)` NEVER wiped to `""`
        let (a_sic, t_sic) = clean_query("(sic) [Official Video]", Some("Slipknot"));
        assert_eq!(a_sic, "Slipknot");
        assert_eq!(t_sic, "sic");

        // Track numbers, tight uploader hyphen, and trailing `- Slowed`
        assert_eq!(
            clean_query("01 - Radiohead - Everything In Its Right Place", Some("uploader")),
            ("Radiohead".into(), "Everything In Its Right Place".into())
        );
        assert_eq!(
            clean_query("Kordhell-Murder In My Mind (Sped Up)", Some("phonk_archive")),
            ("Kordhell".into(), "Murder In My Mind".into())
        );
        assert_eq!(
            clean_query("After Dark - Slowed", Some("Mr.Kitty")),
            ("Mr.Kitty".into(), "After Dark".into())
        );
        // Real non-uploader artist with hyphenated title must NOT split `"Anti-Hero"`
        assert_eq!(
            clean_query("Anti-Hero", Some("Taylor Swift")),
            ("Taylor Swift".into(), "Anti-Hero".into())
        );

        // SpeedHint extraction BEFORE stripping
        assert_eq!(extract_modifiers("Murder In My Mind (sped up)", None).speed, SpeedHint::SpedUp);
        assert_eq!(extract_modifiers("After Dark (slowed + reverb)", None).speed, SpeedHint::Slowed);
        assert_eq!(extract_modifiers("Песня (ускоренная)", None).speed, SpeedHint::SpedUp);
        assert_eq!(extract_modifiers("SLOW DANCING IN THE DARK", Some("Joji")).speed, SpeedHint::None);
    }

    #[test]
    fn query_cleaning_unicode_case_expansion_never_panics() {
        assert_eq!(
            clean_query("İслам Рэйман feat. Кто-то Official Video", Some("İслам")),
            ("İслам".into(), "Рэйман".into())
        );
        assert_eq!(
            clean_query("STRAẞE Песня КЛИП", Some("STRAẞE")),
            ("STRAẞE".into(), "Песня".into())
        );
        assert_eq!(
            clean_query("Артист Песня İẞK", Some("Артист")),
            ("Артист".into(), "Песня İẞK".into())
        );
        assert_eq!(
            clean_query("İİİ - Песня ft. Тест Премьера Клипа", None),
            ("İİİ".into(), "Песня".into())
        );
    }

    fn rec(track: &str, artist: &str, dur: f64, synced: bool) -> Record {
        Record {
            track_name: track.into(),
            artist_name: artist.into(),
            duration: Some(dur),
            instrumental: false,
            plain_lyrics: Some("la la".into()),
            synced_lyrics: synced.then(|| "[00:01.00]la la".into()),
        }
    }

    #[test]
    fn picks_matching_duration_and_prefers_synced() {
        let best = pick_best(
            vec![
                rec("Buzzin", "Lil Peep", 200.0, true),
                rec("Buzzin'", "Lil Peep", 150.0, false),
                rec("Buzzin'", "Lil Peep", 151.0, true),
            ],
            "Lil Peep",
            "Buzzin'",
            Some(150.0),
        )
        .unwrap();
        assert!(!best.synced.is_empty());
        assert!(pick_best(
            vec![rec("Other song", "Nobody", 150.0, true)],
            "Lil Peep",
            "Buzzin'",
            Some(150.0)
        )
        .is_none());

        // Synced `"Song (Remastered)"` ALWAYS beats plain `"Song"`!
        let rem = pick_best(
            vec![
                rec("Song", "Artist", 180.0, false),
                rec("Song (Remastered 2011)", "Artist", 181.0, true),
            ],
            "Artist",
            "Song",
            Some(180.0),
        )
        .unwrap();
        assert!(!rem.synced.is_empty());
    }

    #[test]
    fn rejects_homonyms_short_substrings_and_aligns_mv_or_speed() {
        // Homonym title ("Ночь") with unrelated artist MUST NOT match!
        assert!(pick_best(
            vec![rec("Ночь", "Кино", 328.0, true)],
            "Underground Kid",
            "Ночь",
            None,
        )
        .is_none());

        // Short artist `"X"` MUST NEVER substring-match `"Oxxxymiron"`!
        assert!(pick_best(
            vec![rec("Город под подошвой", "Oxxxymiron", 246.0, true)],
            "X",
            "Город под подошвой",
            Some(246.0),
        )
        .is_none());

        // Multi-artist collaboration order (`"9mice & Kai Angel"` vs `"Kai Angel, 9mice"`) matches!
        assert!(pick_best(
            vec![rec("Lipstick", "9mice & Kai Angel", 142.0, true)],
            "Kai Angel, 9mice",
            "Lipstick",
            Some(142.0),
        )
        .is_some());

        // `ё -> е` normalization matches `"Тёмная ночь"` <-> `"Темная ночь"`
        assert!(pick_best(
            vec![rec("Темная ночь", "Марк Бернес", 180.0, true)],
            "Марк Бернес",
            "Тёмная ночь",
            Some(180.0),
        )
        .is_some());

        // MV +18s outro (`td=218, ld=200`) keeps 1:1 synced timestamps!
        let mv = pick_best(
            vec![rec("Hit Song", "Star", 200.0, true)],
            "Star",
            "Hit Song (Official Video)",
            Some(218.0),
        )
        .unwrap();
        assert_eq!(mv.synced.len(), 1);
        assert!((mv.synced[0].time_sec - 1.0).abs() < 1e-6);

        // `sped up` (`td=120, ld=160`, ratio `0.75`) scales synced timestamps by `0.75`!
        let mut sped_rec = rec("After Dark", "Mr.Kitty", 160.0, true);
        sped_rec.synced_lyrics = Some("[00:40.00]As the hours pass".into());
        let sped = pick_best(
            vec![sped_rec],
            "Mr.Kitty",
            "After Dark (sped up)",
            Some(120.0),
        )
        .unwrap();
        assert_eq!(sped.synced.len(), 1);
        assert!((sped.synced[0].time_sec - 30.0).abs() < 1e-6);

        // Unexplained duration mismatch (`td=120, ld=240`, no speed hint) drops `synced` to `[]`!
        let mismatch = pick_best(
            vec![rec("After Dark", "Mr.Kitty", 240.0, true)],
            "Mr.Kitty",
            "After Dark",
            Some(120.0),
        )
        .unwrap();
        assert!(mismatch.synced.is_empty());
        assert_eq!(mismatch.plain, "la la");

        // Part 2 disambiguator rejects Part 1!
        assert!(pick_best(
            vec![rec("Airplane", "BTS", 200.0, true)],
            "BTS",
            "Airplane Pt. 2",
            Some(200.0),
        )
        .is_none());

        // Short-track 7% slowed (`td=107, ld=100`, diff=7s <= 8s) STILL scales by 1.07x!
        let mut short_rec = rec("Even", "Fixupboy", 100.0, true);
        short_rec.synced_lyrics = Some("[00:50.00]la la".into());
        let short_slow = pick_best(
            vec![short_rec.clone()],
            "Fixupboy",
            "Even (замедленная)",
            Some(107.0),
        )
        .unwrap();
        assert!((short_slow.synced[0].time_sec - 53.5).abs() < 0.02);

        // Super slowed (`td=350, ld=200`, ratio 1.75) scales instead of dropping synced!
        let mut ultra_rec = rec("After Dark", "Mr.Kitty", 200.0, true);
        ultra_rec.synced_lyrics = Some("[00:40.00]la la".into());
        let ultra = pick_best(
            vec![ultra_rec],
            "Mr.Kitty",
            "After Dark (Ultra Slow)",
            Some(350.0),
        )
        .unwrap();
        assert!((ultra.synced[0].time_sec - 70.0).abs() < 0.02);

        // Explicit multiplier when record duration is missing (`1.25x` -> `0.80` ratio)
        let no_dur = Record {
            track_name: "Even".into(),
            artist_name: "Fixupboy".into(),
            duration: None,
            instrumental: false,
            plain_lyrics: Some("la la".into()),
            synced_lyrics: Some("[00:50.00]la la".into()),
        };
        let mult_res = pick_best(vec![no_dur], "Fixupboy", "Even (1.25x)", Some(80.0)).unwrap();
        assert!((mult_res.synced[0].time_sec - 40.0).abs() < 0.02);
    }

    #[test]
    fn completeness_check_clears_truncated_synced() {
        let full_plain = (1..=12).map(|i| format!("Line {i}")).collect::<Vec<_>>().join("\n");
        let truncated_rec = Record {
            track_name: "Full Song".into(),
            artist_name: "Artist".into(),
            duration: Some(180.0),
            instrumental: false,
            plain_lyrics: Some(full_plain.clone()),
            synced_lyrics: Some("[00:05.00]Line 1\n[00:10.00]Line 2".into()), // 2/12 = 16.7% < 45%
        };
        let got = pick_best(vec![truncated_rec], "Artist", "Full Song", Some(180.0)).unwrap();
        assert!(got.synced.is_empty());
        assert_eq!(got.plain, full_plain);
    }

    #[test]
    fn cache_v2_roundtrip_key_separation_and_ttl() {
        let dir = tempfile::tempdir().unwrap();
        let k_norm = cache_key_for("After Dark", Some("Mr.Kitty"), Some(257.0));
        let k_sped = cache_key_for("After Dark (sped up)", Some("Mr.Kitty"), Some(195.0));
        assert!(k_norm.starts_with("v2:"));
        assert_ne!(k_norm, k_sped);

        let l = Lyrics {
            plain: "x".into(),
            synced: vec![],
            instrumental: false,
        };
        assert!(load_cached(dir.path(), &k_norm).is_none());
        save_cached(dir.path(), &k_norm, Some(&l));
        assert_eq!(load_cached(dir.path(), &k_norm), Some(Some(l)));
        // Verify single `lyrics` subdir (not `lyrics/lyrics`)
        assert!(dir.path().join("lyrics").is_dir());
        assert!(!dir.path().join("lyrics").join("lyrics").exists());

        save_cached(dir.path(), "v2:neg", None);
        assert_eq!(load_cached(dir.path(), "v2:neg"), Some(None));
    }

    #[test]
    fn parse_stamp_rejects_nan_inf_overflow_and_handles_kana_meta() {
        assert!(parse_stamp("1e309:00:00", false).is_none());
        assert!(parse_stamp("1e308:00", false).is_none());
        assert!(parse_stamp("00:1e309:00", false).is_none());
        assert!(parse_stamp("NaN:00", false).is_none());
        assert!(parse_stamp("inf:00", false).is_none());
        let huge_frac = format!("00.00.{}", "1".repeat(400));
        assert!(parse_stamp(&huge_frac, false).is_none());
        let huge_colon_frac = format!("00:01:{}", "9".repeat(400));
        assert!(parse_stamp(&huge_colon_frac, false).is_none());

        // Valid stamps still parse cleanly.
        assert!((parse_stamp("01:02.50", false).unwrap() - 62.5).abs() < 1e-6);
        assert!((parse_stamp("00.05.50", false).unwrap() - 5.5).abs() < 1e-6);

        // `[kana:...]` meta tag is stripped cleanly (previously typo `" kana"` never matched).
        assert!(is_lrc_meta_tag("kana:テスト"));
        let parsed = parse_lrc("[kana:テスト]\n[1e309:00:00]Bad\n[00:02.00]Good");
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].text, "Good");
        assert!(parsed[0].time_sec.is_finite());
    }

    #[test]
    fn cache_path_blocks_traversal_and_empty_refresh_preserves_prior_cache() {
        let dir = tempfile::tempdir().unwrap();
        let lyrics_dir = dir.path().join("lyrics");

        for evil in ["../evil", "../../etc/passwd", r"..\win", "a/b", "", "bad\0key"] {
            let p = cache_path(dir.path(), evil);
            assert_eq!(p.parent(), Some(lyrics_dir.as_path()), "path escaped for {evil:?}: {p:?}");
            let fname = p.file_name().unwrap().to_str().unwrap();
            let stem = fname.strip_suffix(".json").unwrap();
            assert!(
                stem.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-'),
                "unsafe cache filename {fname:?}"
            );
        }

        // Standard v2 key preserves disk format.
        let std_p = cache_path(dir.path(), "v2:abcdef012345");
        assert_eq!(std_p.file_name().unwrap(), "v2_abcdef012345.json");

        // Empty refresh must preserve prior non-empty cached lyrics instead of overwriting with None.
        let key = "v2:keep_me_1234";
        let prev_lyrics = Lyrics {
            plain: "Keep this text".into(),
            synced: vec![LrcLine { time_sec: 1.0, text: "Keep this text".into() }],
            instrumental: false,
        };
        save_cached(dir.path(), key, Some(&prev_lyrics));
        let prior = load_cached_entry_raw(dir.path(), key);
        let kept = commit_or_preserve_cache(dir.path(), key, prior, &[], 0);
        assert_eq!(kept, Some(prev_lyrics.clone()));
        assert_eq!(load_cached(dir.path(), key), Some(Some(prev_lyrics)));

        // Redirect safety checks.
        assert!(is_safe_lyrics_redirect(&reqwest::Url::parse("https://lrclib.net/api/get").unwrap()));
        assert!(!is_safe_lyrics_redirect(&reqwest::Url::parse("http://lrclib.net/api/get").unwrap()));
        assert!(!is_safe_lyrics_redirect(&reqwest::Url::parse("https://lrclib.net:8443/api/get").unwrap()));
        assert!(!is_safe_lyrics_redirect(&reqwest::Url::parse("https://evil.example/api/get").unwrap()));
        assert!(!is_safe_lyrics_redirect(&reqwest::Url::parse("https://user@lrclib.net/api/get").unwrap()));

        // Windows reserved device names must be hashed instead of used literally.
        for dev in ["CON", "nul", "PRN", "AUX", "COM1", "LPT9"] {
            let p = cache_path(dir.path(), dev);
            let stem = p.file_stem().unwrap().to_str().unwrap();
            assert!(stem.starts_with("k_"), "expected hashed key for {dev}, got {stem}");
        }
    }

    #[test]
    fn lrc_parser_caps_oom_bomb_and_quadratic_cpu_inputs() {
        // 1. Multi-stamp amplification bomb: 20,000 timestamps + 64 KiB text on one line.
        let mut bomb = String::with_capacity(200_000);
        for i in 0..20_000 {
            bomb.push_str(&format!("[00:{:02}.{:02}]", (i / 100) % 60, i % 100));
        }
        bomb.push_str(&"A".repeat(65_536));
        let cues = parse_lrc(&bomb);
        assert!(cues.len() <= MAX_STAMPS_PER_LINE, "expected <= 16 cues, got {}", cues.len());
        let total_bytes: usize = cues.iter().map(|c| c.text.len()).sum();
        assert!(total_bytes <= MAX_EXPANDED_BYTES);

        // 2. Unclosed `<` and `[` quadratic scan bomb in `strip_inline_karaoke_tags`.
        let brackets = format!("[00:01.00] {}", "<".repeat(50_000));
        let start = std::time::Instant::now();
        let res = parse_lrc(&brackets);
        assert!(start.elapsed() < Duration::from_secs(2));
        assert!(res.len() <= 1);
        if let Some(c) = res.first() {
            assert!(c.text.len() <= MAX_LINE_TEXT_BYTES);
        }

        // 3. Same-timestamp quadratic merge bomb: 3,000 distinct cues at [00:01.00].
        let mut same_ts = String::new();
        for i in 0..3_000 {
            same_ts.push_str(&format!("[00:01.00] distinct line {i}\n"));
        }
        let start = std::time::Instant::now();
        let merged = parse_lrc(&same_ts);
        assert!(start.elapsed() < Duration::from_secs(2));
        assert_eq!(merged.len(), 1);
        assert!(merged[0].text.lines().count() <= MAX_MERGED_LINES_PER_CUE);

        // 4. Oversized input (> 512 KiB) & > MAX_LRC_CUES lines are capped cleanly.
        let mut huge = String::new();
        for i in 0..6_000 {
            huge.push_str(&format!("[{:02}:{:02}.00] line {i} {}\n", i / 60, i % 60, "x".repeat(120)));
        }
        assert!(huge.len() > MAX_LRC_INPUT_BYTES);
        let parsed_huge = parse_lrc(&huge);
        assert!(parsed_huge.len() <= MAX_LRC_CUES);
        let huge_bytes: usize = parsed_huge.iter().map(|c| c.text.len()).sum();
        assert!(huge_bytes <= MAX_EXPANDED_BYTES);
    }
}

#[cfg(test)]
mod live {
    /// `cargo test -p polyhrome-lyrics -- --ignored --nocapture` — hits lrclib.net.
    #[test]
    #[ignore]
    fn real_lookups() {
        let rt = tokio_rt();
        for (t, a, d) in [
            ("Lil Peep - Buzzin' (Official Video)", Some("grausam"), Some(149.0)),
            ("FACE - Рэйман", Some("FACE"), Some(151.0)),
            ("ghost girl", Some("Lil Peep"), None),
            ("...And To Those I Love, Thanks For Sticking Around", Some("$uicideboy$"), Some(174.0)),
            ("SLOW DANCING IN THE DARK", Some("Joji"), None),
        ] {
            let r = rt.block_on(super::fetch(t, a, d));
            println!(
                "{t} => {:?}",
                r.map(|o| o.map(|l| (l.synced.len(), l.plain.chars().take(40).collect::<String>())))
            );
        }
    }

    fn tokio_rt() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    }
}
