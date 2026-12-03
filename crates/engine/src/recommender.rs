//! Local recommendation engine (PROMPT.md §7 / Stage 5) — multi-signal behavioral
//! analysis, recency half-life decay, session co-occurrence collaborative filtering,
//! Markov sequence transitions, tag TF-IDF profiling, artist affinity, and tunable
//! bandit exploration/exploitation.
//!
//! Fully local, privacy-first, zero cloud dependence.

use std::collections::{HashMap, HashSet};

use chrono::{DateTime, Utc};
use polyhrome_db::rusqlite::Connection;
use rand::Rng;
use polyhrome_shared::{
    PlayEventType, Recommendation, RecommendationMode, RecommendationRequest, Track,
};

use crate::{library, tags, EngineError};

/// Half-life in days for recency decay. Recent listening habits have higher relevance
/// while all-time favorites maintain a solid base weight.
const RECENCY_HALF_LIFE_DAYS: f64 = 14.0;

/// Session recency half-life in days for co-occurrence and Markov sequence transitions.
const SESSION_HALF_LIFE_DAYS: f64 = 30.0;

pub fn log_event(
    db: &Connection,
    session_id: &str,
    device_id: &str,
    event_type: PlayEventType,
    track_id: &str,
    position_sec: Option<f64>,
) -> Result<(), EngineError> {
    db.execute(
        "INSERT INTO play_events (type, track_id, position_sec, at_iso, session_id, device_id)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        (
            event_type_str(event_type),
            track_id,
            position_sec,
            Utc::now().to_rfc3339(),
            session_id,
            device_id,
        ),
    )?;
    Ok(())
}

fn event_type_str(t: PlayEventType) -> &'static str {
    match t {
        PlayEventType::Play => "play",
        PlayEventType::Skip => "skip",
        PlayEventType::Repeat => "repeat",
        PlayEventType::Like => "like",
        PlayEventType::Download => "download",
        PlayEventType::Seek => "seek",
    }
}

#[derive(Debug, Clone, Default)]
pub struct TrackBehaviorStats {
    pub play_count: u32,
    pub full_play_count: u32,
    pub skip_count: u32,
    pub fast_skip_count: u32,
    pub like_count: u32,
    pub repeat_count: u32,
    pub download_count: u32,
    pub seek_count: u32,
    pub last_played_at: Option<DateTime<Utc>>,
    pub first_played_at: Option<DateTime<Utc>>,
    /// Aggregated behavioral affinity with time decay and penalty weighting.
    pub behavioral_affinity: f64,
}

#[derive(Debug, Clone)]
struct RawEvent {
    event_type: String,
    track_id: String,
    position_sec: Option<f64>,
    at: DateTime<Utc>,
    session_id: String,
}

fn load_raw_events(db: &Connection) -> Result<Vec<RawEvent>, EngineError> {
    let mut stmt = db.prepare(
        "SELECT type, track_id, position_sec, at_iso, session_id
         FROM play_events
         ORDER BY id DESC
         LIMIT 500",
    )?;

    let rows = stmt.query_map([], |row| {
        let event_type: String = row.get(0)?;
        let track_id: String = row.get(1)?;
        let position_sec: Option<f64> = row.get(2)?;
        let at_iso: String = row.get(3)?;
        let session_id: String = row.get(4)?;
        Ok((event_type, track_id, position_sec, at_iso, session_id))
    })?;

    let mut events = Vec::new();
    for r in rows {
        let (event_type, track_id, position_sec, at_iso, session_id) = r?;
        if let Ok(parsed) = DateTime::parse_from_rfc3339(&at_iso) {
            events.push(RawEvent {
                event_type,
                track_id,
                position_sec,
                at: parsed.with_timezone(&Utc),
                session_id,
            });
        }
    }
    events.reverse();
    Ok(events)
}

fn compute_behavior_stats(
    events: &[RawEvent],
    now: DateTime<Utc>,
) -> HashMap<String, TrackBehaviorStats> {
    let mut stats: HashMap<String, TrackBehaviorStats> = HashMap::new();
    let decay_lambda = std::f64::consts::LN_2 / RECENCY_HALF_LIFE_DAYS;

    for ev in events {
        let entry = stats.entry(ev.track_id.clone()).or_default();
        let age_days = (now - ev.at).num_seconds().max(0) as f64 / 86400.0;
        let decay = (-decay_lambda * age_days).exp();

        match ev.event_type.as_str() {
            "play" => {
                entry.play_count += 1;
                let is_full = ev.position_sec.map(|p| p >= 60.0).unwrap_or(false);
                if is_full {
                    entry.full_play_count += 1;
                    entry.behavioral_affinity += 2.2 * decay;
                } else {
                    entry.behavioral_affinity += 1.2 * decay;
                }
                entry.last_played_at = match (entry.last_played_at, Some(ev.at)) {
                    (Some(prev), Some(new)) => Some(prev.max(new)),
                    (None, Some(new)) => Some(new),
                    (prev, None) => prev,
                };
                if entry.first_played_at.is_none() {
                    entry.first_played_at = Some(ev.at);
                }
            }
            "like" => {
                entry.like_count += 1;
                entry.behavioral_affinity += 4.0 * decay;
            }
            "repeat" => {
                entry.repeat_count += 1;
                entry.behavioral_affinity += 3.5 * decay;
            }
            "download" => {
                entry.download_count += 1;
                entry.behavioral_affinity += 2.5 * decay;
            }
            "seek" => {
                entry.seek_count += 1;
                entry.behavioral_affinity += 0.5 * decay;
            }
            "skip" => {
                entry.skip_count += 1;
                let pos = ev.position_sec.unwrap_or(0.0);
                if pos <= 25.0 {
                    // Fast skip: strong negative signal
                    entry.fast_skip_count += 1;
                    entry.behavioral_affinity -= 3.0 * decay;
                } else if pos <= 60.0 {
                    // Mid skip: slight negative penalty
                    entry.behavioral_affinity -= 1.0 * decay;
                }
            }
            _ => {}
        }
    }
    stats
}

/// Normalized item-to-item session co-occurrence matrix:
/// CoOccur(A, B) = sessions(A, B) / sqrt(sessions(A) * sessions(B))
fn compute_session_co_occurrence(
    events: &[RawEvent],
    now: DateTime<Utc>,
) -> HashMap<(String, String), f64> {
    let mut sessions: HashMap<String, (DateTime<Utc>, HashSet<String>)> = HashMap::new();
    for ev in events {
        let entry = sessions
            .entry(ev.session_id.clone())
            .or_insert_with(|| (ev.at, HashSet::new()));
        if ev.at > entry.0 {
            entry.0 = ev.at;
        }
        entry.1.insert(ev.track_id.clone());
    }

    let decay_lambda = std::f64::consts::LN_2 / SESSION_HALF_LIFE_DAYS;
    let mut track_session_weight: HashMap<String, f64> = HashMap::new();
    let mut pair_weight: HashMap<(String, String), f64> = HashMap::new();

    for (_session_id, (session_time, tracks_in_session)) in sessions {
        let age_days = (now - session_time).num_seconds().max(0) as f64 / 86400.0;
        let weight = (-decay_lambda * age_days).exp();

        for t in &tracks_in_session {
            *track_session_weight.entry(t.clone()).or_insert(0.0) += weight;
        }

        let track_list: Vec<&String> = tracks_in_session.iter().collect();
        for i in 0..track_list.len() {
            for j in (i + 1)..track_list.len() {
                let t_a = track_list[i];
                let t_b = track_list[j];
                *pair_weight.entry((t_a.clone(), t_b.clone())).or_insert(0.0) += weight;
                *pair_weight.entry((t_b.clone(), t_a.clone())).or_insert(0.0) += weight;
            }
        }
    }

    let mut normalized = HashMap::new();
    for ((a, b), w) in pair_weight {
        let w_a = track_session_weight.get(&a).copied().unwrap_or(1.0);
        let w_b = track_session_weight.get(&b).copied().unwrap_or(1.0);
        let denom = (w_a * w_b).sqrt();
        if denom > 0.0 {
            normalized.insert((a, b), (w / denom).min(1.0));
        }
    }
    normalized
}

/// Directed Markov sequential transitions:
/// P(B | A) = transitions(A -> B) / total_transitions_from(A)
fn compute_markov_transitions(
    events: &[RawEvent],
    now: DateTime<Utc>,
) -> HashMap<(String, String), f64> {
    let mut sessions: HashMap<String, Vec<&RawEvent>> = HashMap::new();
    for ev in events {
        if ev.event_type == "play" {
            sessions.entry(ev.session_id.clone()).or_default().push(ev);
        }
    }

    let decay_lambda = std::f64::consts::LN_2 / SESSION_HALF_LIFE_DAYS;
    let mut transition_counts: HashMap<(String, String), f64> = HashMap::new();
    let mut outgoing_totals: HashMap<String, f64> = HashMap::new();

    for (_session_id, seq) in sessions {
        if seq.len() < 2 {
            continue;
        }
        for window in seq.windows(2) {
            let from = &window[0].track_id;
            let to = &window[1].track_id;
            if from == to {
                continue;
            }
            let age_days = (now - window[1].at).num_seconds().max(0) as f64 / 86400.0;
            let weight = (-decay_lambda * age_days).exp();

            *transition_counts
                .entry((from.clone(), to.clone()))
                .or_insert(0.0) += weight;
            *outgoing_totals.entry(from.clone()).or_insert(0.0) += weight;
        }
    }

    let mut probabilities = HashMap::new();
    for ((from, to), count) in transition_counts {
        let total = outgoing_totals.get(&from).copied().unwrap_or(1.0);
        if total > 0.0 {
            probabilities.insert((from, to), (count / total).min(1.0));
        }
    }
    probabilities
}

/// IDF (Inverse Document Frequency) across library tracks:
/// idf(tag) = ln(1 + total_tracks / (doc_freq(tag)))
fn compute_tag_idf(tracks: &[Track]) -> HashMap<String, f64> {
    let mut doc_freq: HashMap<String, usize> = HashMap::new();
    for t in tracks {
        let unique_tags: HashSet<&String> = t.tags.iter().collect();
        for tag in unique_tags {
            *doc_freq.entry(tag.clone()).or_insert(0) += 1;
        }
    }

    let n = tracks.len().max(1) as f64;
    let mut idf = HashMap::new();
    for (tag, count) in doc_freq {
        idf.insert(tag, (1.0 + n / count as f64).ln());
    }
    idf
}

/// User's TF-IDF Tag preference profile learned from history:
fn compute_user_tag_profile(
    tracks: &[Track],
    stats: &HashMap<String, TrackBehaviorStats>,
    idf: &HashMap<String, f64>,
) -> HashMap<String, f64> {
    let mut profile: HashMap<String, f64> = HashMap::new();
    let tracks_by_id: HashMap<&str, &Track> = tracks.iter().map(|t| (t.id.as_str(), t)).collect();

    for (track_id, s) in stats {
        if s.behavioral_affinity <= 0.0 {
            continue;
        }
        if let Some(t) = tracks_by_id.get(track_id.as_str()) {
            for tag in &t.tags {
                let tag_idf = idf.get(tag).copied().unwrap_or(1.0);
                *profile.entry(tag.clone()).or_insert(0.0) += s.behavioral_affinity * tag_idf;
            }
        }
    }
    profile
}

/// Cosine similarity between track's TF-IDF vector and user/seed TF-IDF vector:
fn tag_tfidf_similarity(
    tags_a: &[String],
    tags_b: &[String],
    idf: &HashMap<String, f64>,
) -> f64 {
    if tags_a.is_empty() || tags_b.is_empty() {
        return 0.0;
    }
    let set_b: HashSet<&String> = tags_b.iter().collect();
    let mut dot = 0.0;
    let mut norm_a_sq = 0.0;
    let mut norm_b_sq = 0.0;

    for tag in tags_a {
        let w_a = idf.get(tag).copied().unwrap_or(1.0);
        norm_a_sq += w_a * w_a;
        if set_b.contains(tag) {
            let w_b = w_a;
            dot += w_a * w_b;
        }
    }
    for tag in tags_b {
        let w_b = idf.get(tag).copied().unwrap_or(1.0);
        norm_b_sq += w_b * w_b;
    }

    let denom = (norm_a_sq.sqrt() * norm_b_sq.sqrt()).max(1e-6);
    (dot / denom).clamp(0.0, 1.0)
}

fn tag_profile_overlap(
    track_tags: &[String],
    profile: &HashMap<String, f64>,
    idf: &HashMap<String, f64>,
) -> f64 {
    if track_tags.is_empty() || profile.is_empty() {
        return 0.0;
    }
    let mut score = 0.0;
    for t in track_tags {
        if let Some(prof_val) = profile.get(t) {
            let tag_idf = idf.get(t).copied().unwrap_or(1.0);
            score += prof_val * tag_idf;
        }
    }
    score
}

/// Total artist affinity score aggregated across tracks:
fn compute_artist_affinity(
    tracks: &[Track],
    stats: &HashMap<String, TrackBehaviorStats>,
) -> (HashMap<String, f64>, HashMap<String, u32>) {
    let mut affinity: HashMap<String, f64> = HashMap::new();
    let mut play_counts: HashMap<String, u32> = HashMap::new();

    for t in tracks {
        if let Some(s) = stats.get(&t.id) {
            *affinity.entry(t.artist.clone()).or_insert(0.0) += s.behavioral_affinity;
            *play_counts.entry(t.artist.clone()).or_insert(0) += s.play_count;
        }
    }
    (affinity, play_counts)
}

/// Duration pacing similarity between two tracks:
fn duration_similarity(dur_a: f64, dur_b: f64) -> f64 {
    if dur_a <= 0.0 || dur_b <= 0.0 {
        return 0.5;
    }
    let diff = (dur_a - dur_b).abs();
    let max_dur = dur_a.max(dur_b);
    (1.0 - (diff / max_dur)).clamp(0.0, 1.0)
}

/// Gain / Loudness proximity heuristic:
fn gain_similarity(gain_a: Option<f64>, gain_b: Option<f64>) -> f64 {
    match (gain_a, gain_b) {
        (Some(ga), Some(gb)) => {
            let diff = (ga - gb).abs();
            (1.0 - (diff / 12.0)).clamp(0.0, 1.0)
        }
        _ => 0.5,
    }
}

/// Weighted random order (Efraimidis-Spirakis: key = u^(1/weight), sorted descending)
/// with temperature scaling for exploration control.
fn weighted_shuffle(
    weighted: Vec<(Track, f64, String)>,
    temperature: f64,
) -> Vec<Recommendation> {
    let mut rng = rand::thread_rng();
    let temp = temperature.clamp(0.1, 3.0);

    let mut keyed: Vec<(f64, Recommendation)> = weighted
        .into_iter()
        .map(|(track, weight, reason)| {
            let u: f64 = rng.gen_range(1e-9..1.0);
            let adjusted_weight = (weight.max(0.01) / temp).clamp(0.01, 100.0);
            let key = u.powf(1.0 / adjusted_weight);
            (key, Recommendation { track, score: weight, reason })
        })
        .collect();

    keyed.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    keyed.into_iter().map(|(_, r)| r).collect()
}

pub fn recommend(
    db: &Connection,
    request: RecommendationRequest,
) -> Result<Vec<Recommendation>, EngineError> {
    let mut tracks = library::list_tracks(db)?;
    let tags_by_track = tags::tags_by_track(db)?;
    for t in &mut tracks {
        if let Some(track_tags) = tags_by_track.get(&t.id) {
            t.tags = track_tags.iter().map(|tag| tag.name.clone()).collect();
        }
    }
    let tracks_by_id: HashMap<String, &Track> = tracks.iter().map(|t| (t.id.clone(), t)).collect();

    let now = Utc::now();
    let raw_events = load_raw_events(db)?;
    let stats = compute_behavior_stats(&raw_events, now);
    let co_occurrence = compute_session_co_occurrence(&raw_events, now);
    let markov = compute_markov_transitions(&raw_events, now);
    let idf = compute_tag_idf(&tracks);
    let tag_profile = compute_user_tag_profile(&tracks, &stats, &idf);
    let (artist_affinity, artist_play_counts) = compute_artist_affinity(&tracks, &stats);

    let limit = request.limit.unwrap_or(20) as usize;
    // 0.0 = familiar favorites, 1.0 = heavy discovery of fresh tracks
    let discovery = request.discovery_slider.unwrap_or(0.35).clamp(0.0, 1.0) as f64;

    let mut scored: Vec<Recommendation> = match request.mode {
        RecommendationMode::MoreLikeThis => {
            let seed_id = request
                .seed_track_id
                .as_deref()
                .ok_or_else(|| EngineError::Recommend("нужен трек-пример для «Похоже на этот»".into()))?;
            let seed = tracks_by_id
                .get(seed_id)
                .ok_or_else(|| EngineError::Recommend("трек-пример не найден в библиотеке".into()))?;

            tracks
                .iter()
                .filter(|t| t.id != seed.id)
                .map(|t| {
                    let markov_prob = markov
                        .get(&(seed.id.clone(), t.id.clone()))
                        .copied()
                        .unwrap_or(0.0);
                    let co_occur = co_occurrence
                        .get(&(seed.id.clone(), t.id.clone()))
                        .copied()
                        .unwrap_or(0.0);
                    let tag_sim = tag_tfidf_similarity(&seed.tags, &t.tags, &idf);
                    let same_artist = t.artist.eq_ignore_ascii_case(&seed.artist);
                    let dur_sim = duration_similarity(seed.duration_sec, t.duration_sec);
                    let gain_sim = gain_similarity(seed.gain_db, t.gain_db);

                    let mut score = 0.0;
                    score += markov_prob * 3.5;
                    score += co_occur * 2.5;
                    score += tag_sim * 2.0;
                    if same_artist {
                        score += 1.8;
                    }
                    score += dur_sim * 0.4;
                    score += gain_sim * 0.3;

                    let t_stats = stats.get(&t.id);
                    if let Some(s) = t_stats {
                        if s.fast_skip_count > 0 {
                            score -= 1.5;
                        }
                        if s.like_count > 0 {
                            score += 0.8;
                        }
                    }

                    let reason = if markov_prob > 0.15 {
                        format!("часто слушаешь после «{}»", seed.title)
                    } else if co_occur > 0.2 {
                        format!("в одной сессии с «{}»", seed.title)
                    } else if same_artist {
                        format!("тот же исполнитель — {}", t.artist)
                    } else if tag_sim > 0.3 {
                        let shared_tag = t.tags.iter().find(|tag| seed.tags.contains(tag));
                        match shared_tag {
                            Some(tg) => format!("похожий стиль #{tg}"),
                            None => "похожие теги по звучанию".to_string(),
                        }
                    } else {
                        "похожий темп и длительность".to_string()
                    };

                    Recommendation {
                        track: t.clone(),
                        score,
                        reason,
                    }
                })
                .collect()
        }
        RecommendationMode::MyWave => {
            let max_profile_val = tag_profile.values().copied().fold(0.0, f64::max).max(1.0);
            let weighted: Vec<(Track, f64, String)> = tracks
                .iter()
                .map(|t| {
                    let t_stats = stats.get(&t.id);
                    let affinity = t_stats.map(|s| s.behavioral_affinity).unwrap_or(0.0);
                    let play_count = t_stats.map(|s| s.play_count).unwrap_or(0);
                    let heard = play_count > 0;

                    let raw_tag_score = tag_profile_overlap(&t.tags, &tag_profile, &idf);
                    let norm_tag_score = (raw_tag_score / max_profile_val).clamp(0.0, 3.0);
                    let artist_score = artist_affinity.get(&t.artist).copied().unwrap_or(0.0).max(0.0);
                    let norm_artist_score = (artist_score / 10.0).clamp(0.0, 2.0);

                    if !heard {
                        // Fresh track discovery
                        let tag_discovery_boost = if norm_tag_score > 0.0 { norm_tag_score } else { 0.2 };
                        let artist_discovery_boost = if norm_artist_score > 0.0 { 1.2 } else { 0.5 };
                        let disc_weight = (0.5 + 2.8 * discovery) * (tag_discovery_boost + artist_discovery_boost);
                        let reason = if norm_artist_score > 0.8 {
                            format!("открывай новое: любимый {}", t.artist)
                        } else if norm_tag_score > 0.5 {
                            let top_tag = t.tags.iter().max_by(|a, b| {
                                let wa = tag_profile.get(*a).copied().unwrap_or(0.0);
                                let wb = tag_profile.get(*b).copied().unwrap_or(0.0);
                                wa.partial_cmp(&wb).unwrap_or(std::cmp::Ordering::Equal)
                            });
                            match top_tag {
                                Some(tag) => format!("свежая находка #{tag}"),
                                None => "в твоём стиле для разнообразия".to_string(),
                            }
                        } else {
                            "для разнообразия в «Моей волне»".to_string()
                        };
                        (t.clone(), disc_weight.max(0.05), reason)
                    } else {
                        // Familiar favorite / known track
                        let mut familiar_weight = 1.0 + affinity.max(-0.8) + norm_tag_score * 1.5 + norm_artist_score * 0.8;
                        familiar_weight *= 1.0 - 0.5 * discovery;
                        let reason = if affinity > 4.0 {
                            format!("твой фаворит ({} просл.)", play_count)
                        } else if norm_tag_score > 0.5 {
                            "по любимым тегам из истории".to_string()
                        } else {
                            "проверенный трек из библиотеки".to_string()
                        };
                        (t.clone(), familiar_weight.max(0.05), reason)
                    }
                })
                .collect();
            weighted_shuffle(weighted, 1.0 + discovery * 0.5)
        }
        RecommendationMode::DailyMix => {
            let hour = now.format("%H").to_string().parse::<u32>().unwrap_or(12);
            let time_label = if (5..12).contains(&hour) {
                "утренний микс"
            } else if (12..18).contains(&hour) {
                "дневной микс"
            } else if (18..23).contains(&hour) {
                "вечерний микс"
            } else {
                "ночной чилл"
            };

            let weighted: Vec<(Track, f64, String)> = tracks
                .iter()
                .map(|t| {
                    let t_stats = stats.get(&t.id);
                    let affinity = t_stats.map(|s| s.behavioral_affinity).unwrap_or(0.0);
                    let heard = t_stats.map(|s| s.play_count > 0).unwrap_or(false);
                    let tag_score = tag_profile_overlap(&t.tags, &tag_profile, &idf);

                    let weight = if heard {
                        1.2 + affinity.max(0.0) + (tag_score * 0.5).min(2.0)
                    } else {
                        0.7 + (tag_score * 0.3).min(1.5)
                    };
                    (t.clone(), weight.max(0.05), time_label.to_string())
                })
                .collect();
            weighted_shuffle(weighted, 1.0)
        }
        RecommendationMode::MoodRadio => {
            let tag = request
                .tag
                .as_deref()
                .ok_or_else(|| EngineError::Recommend("нужен тег для радио по настроению".into()))?;

            tracks
                .iter()
                .filter(|t| t.tags.iter().any(|x| x.eq_ignore_ascii_case(tag)))
                .map(|t| {
                    let t_stats = stats.get(&t.id);
                    let plays = t_stats.map(|s| s.play_count).unwrap_or(0);
                    let affinity = t_stats.map(|s| s.behavioral_affinity).unwrap_or(0.0);
                    let score = affinity + (plays as f64 * 0.6) + 1.0;
                    Recommendation {
                        track: t.clone(),
                        score,
                        reason: if plays > 0 {
                            format!("тег #{tag} • {plays} прослушиваний")
                        } else {
                            format!("тег #{tag}")
                        },
                    }
                })
                .collect()
        }
        RecommendationMode::ForgottenGems => tracks
            .iter()
            .filter_map(|t| {
                let s = stats.get(&t.id)?;
                if s.play_count == 0 && s.like_count == 0 {
                    return None;
                }
                let last = s.last_played_at?;
                let days_since = (now - last).num_days().max(0) as f64;
                if days_since < 7.0 {
                    return None;
                }
                let engagement_base = s.play_count as f64 + (s.like_count as f64 * 3.0);
                let score = engagement_base * (1.0 + days_since / 7.0).ln();
                Some(Recommendation {
                    track: t.clone(),
                    score,
                    reason: format!("твой хит ({} просл.) — не звучал {:.0} дн.", s.play_count, days_since),
                })
            })
            .collect(),
        RecommendationMode::NewFromArtists => {
            let favored_artists: HashSet<&str> = artist_play_counts
                .iter()
                .filter_map(|(artist, &count)| if count >= 1 { Some(artist.as_str()) } else { None })
                .collect();

            tracks
                .iter()
                .filter(|t| {
                    let unplayed = stats.get(&t.id).map(|s| s.play_count == 0).unwrap_or(true);
                    favored_artists.contains(t.artist.as_str()) && unplayed
                })
                .map(|t| {
                    let affinity = artist_affinity.get(&t.artist).copied().unwrap_or(1.0);
                    let plays = artist_play_counts.get(&t.artist).copied().unwrap_or(0);
                    Recommendation {
                        track: t.clone(),
                        score: affinity + 1.0,
                        reason: format!("новое от любимого {} ({} просл.)", t.artist, plays),
                    }
                })
                .collect()
        }
    };

    let already_ordered = matches!(
        request.mode,
        RecommendationMode::MyWave | RecommendationMode::DailyMix
    );
    if !already_ordered {
        scored.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
    }
    scored.truncate(limit);
    Ok(scored)
}

/// Generates a randomized "Wave" of tracks based on a set of seed tracks (e.g. from a playlist).
/// It blends tracks from the playlist itself with similar library tracks matching its genre,
/// tags, artists, and listening flow in a fresh randomized order.
pub fn recommend_for_tracks(
    db: &Connection,
    seed_tracks: &[Track],
    limit: usize,
) -> Result<Vec<Recommendation>, EngineError> {
    if seed_tracks.is_empty() {
        return recommend(
            db,
            RecommendationRequest {
                mode: RecommendationMode::MyWave,
                seed_track_id: None,
                tag: None,
                discovery_slider: Some(0.4),
                limit: Some(limit as u32),
            },
        );
    }

    let mut tracks = library::list_tracks(db)?;
    let tags_by_track = tags::tags_by_track(db)?;
    for t in &mut tracks {
        if let Some(track_tags) = tags_by_track.get(&t.id) {
            t.tags = track_tags.iter().map(|tag| tag.name.clone()).collect();
        }
    }

    let now = Utc::now();
    let raw_events = load_raw_events(db)?;
    let stats = compute_behavior_stats(&raw_events, now);
    let co_occurrence = compute_session_co_occurrence(&raw_events, now);
    let markov = compute_markov_transitions(&raw_events, now);
    let idf = compute_tag_idf(&tracks);

    // Extract seed profile
    let seed_ids: HashSet<&str> = seed_tracks.iter().map(|t| t.id.as_str()).collect();
    let seed_artists: HashSet<&str> = seed_tracks.iter().map(|t| t.artist.as_str()).collect();
    let mut seed_tags: HashSet<String> = HashSet::new();
    for st in seed_tracks {
        for tag in &st.tags {
            seed_tags.insert(tag.clone());
        }
    }
    let seed_tags_vec: Vec<String> = seed_tags.into_iter().collect();

    let avg_dur = if !seed_tracks.is_empty() {
        seed_tracks.iter().map(|t| t.duration_sec).sum::<f64>() / seed_tracks.len() as f64
    } else {
        200.0
    };

    // The wave is a *discovery* list: the playlist's own tracks are the seed,
    // never the payload, so they are filtered out entirely.
    let weighted: Vec<(Track, f64, String)> = tracks
        .into_iter()
        .filter(|t| !seed_ids.contains(t.id.as_str()))
        .map(|t| {
            let t_stats = stats.get(&t.id);
            let affinity = t_stats.map(|s| s.behavioral_affinity).unwrap_or(0.0);
            let fast_skips = t_stats.map(|s| s.fast_skip_count).unwrap_or(0);

            let tag_sim = tag_tfidf_similarity(&t.tags, &seed_tags_vec, &idf);
            let same_artist = seed_artists.contains(t.artist.as_str());
            let dur_sim = duration_similarity(t.duration_sec, avg_dur);

            // Calculate aggregated co-occurrence and markov transition from seed tracks
            let mut avg_co_occur: f64 = 0.0;
            let mut avg_markov: f64 = 0.0;
            for st in seed_tracks {
                if let Some(&co) = co_occurrence.get(&(st.id.clone(), t.id.clone())) {
                    avg_co_occur = avg_co_occur.max(co);
                }
                if let Some(&m) = markov.get(&(st.id.clone(), t.id.clone())) {
                    avg_markov = avg_markov.max(m);
                }
            }

            let mut w = 0.4;
            w += tag_sim * 2.8;
            if same_artist {
                w += 1.8;
            }
            w += avg_co_occur * 2.5;
            w += avg_markov * 3.0;
            w += dur_sim * 0.3;
            w += affinity.clamp(-1.0, 1.5) * 0.5;
            if fast_skips > 0 {
                w -= 1.0;
            }
            let reason = if avg_markov > 0.15 {
                "часто слушаешь после треков плейлиста".to_string()
            } else if avg_co_occur > 0.2 {
                "в одной сессии с треками плейлиста".to_string()
            } else if same_artist {
                format!("тот же исполнитель — {}", t.artist)
            } else if tag_sim > 0.25 {
                let shared = t.tags.iter().find(|tag| seed_tags_vec.contains(tag));
                match shared {
                    Some(tg) => format!("похожий вайб #{tg}"),
                    None => "похожий жанр и настроение".to_string(),
                }
            } else {
                "похожий ритм для волны".to_string()
            };

            (t, w.max(0.05), reason)
        })
        .collect();

    let mut result = weighted_shuffle(weighted, 1.1);
    result.truncate(limit);
    Ok(result)
}


#[cfg(test)]
mod tests {
    use super::*;
    use polyhrome_db::rusqlite::Connection;

    fn setup_test_db() -> Connection {
        let db = Connection::open_in_memory().unwrap();
        polyhrome_db::run_migrations(&db).unwrap();
        db
    }

    fn insert_track(db: &Connection, id: &str, title: &str, artist: &str, dur: f64) {
        db.execute(
            "INSERT INTO tracks (id, title, artist, duration_sec, added_at) VALUES (?1, ?2, ?3, ?4, ?5)",
            (id, title, artist, dur, Utc::now().to_rfc3339()),
        )
        .unwrap();
    }

    fn insert_tag(db: &Connection, tag_id: &str, name: &str, track_id: &str) {
        let _ = db.execute("INSERT OR IGNORE INTO tags (id, name) VALUES (?1, ?2)", (tag_id, name));
        db.execute(
            "INSERT OR IGNORE INTO track_tags (track_id, tag_id) VALUES (?1, ?2)",
            (track_id, tag_id),
        )
        .unwrap();
    }

    #[test]
    fn test_behavioral_affinity_scoring() {
        let db = setup_test_db();
        insert_track(&db, "t1", "Around the World", "Daft Punk", 240.0);
        insert_track(&db, "t2", "Harder Better", "Daft Punk", 220.0);

        // Log a like and a full play on t1
        log_event(&db, "s1", "d1", PlayEventType::Play, "t1", Some(120.0)).unwrap();
        log_event(&db, "s1", "d1", PlayEventType::Like, "t1", None).unwrap();

        // Log a fast skip on t2
        log_event(&db, "s1", "d1", PlayEventType::Play, "t2", Some(5.0)).unwrap();
        log_event(&db, "s1", "d1", PlayEventType::Skip, "t2", Some(5.0)).unwrap();

        let events = load_raw_events(&db).unwrap();
        let stats = compute_behavior_stats(&events, Utc::now());

        let s1 = stats.get("t1").unwrap();
        let s2 = stats.get("t2").unwrap();

        assert!(s1.behavioral_affinity > 5.0, "t1 affinity should be high");
        assert!(s2.behavioral_affinity < 0.0, "t2 fast skip should result in negative affinity");
    }

    #[test]
    fn test_markov_sequence_and_co_occurrence() {
        let db = setup_test_db();
        insert_track(&db, "t1", "Track 1", "Artist", 180.0);
        insert_track(&db, "t2", "Track 2", "Artist", 180.0);
        insert_track(&db, "t3", "Track 3", "Artist", 180.0);

        // Session 1: t1 -> t2
        log_event(&db, "session_A", "d1", PlayEventType::Play, "t1", Some(180.0)).unwrap();
        log_event(&db, "session_A", "d1", PlayEventType::Play, "t2", Some(180.0)).unwrap();

        // Session 2: t1 -> t2
        log_event(&db, "session_B", "d1", PlayEventType::Play, "t1", Some(180.0)).unwrap();
        log_event(&db, "session_B", "d1", PlayEventType::Play, "t2", Some(180.0)).unwrap();

        let events = load_raw_events(&db).unwrap();
        let now = Utc::now();
        let markov = compute_markov_transitions(&events, now);
        let co_occur = compute_session_co_occurrence(&events, now);

        let prob = markov.get(&("t1".to_string(), "t2".to_string())).copied().unwrap_or(0.0);
        assert!(prob > 0.8, "P(t2|t1) should be very high, got {prob}");

        let co = co_occur.get(&("t1".to_string(), "t2".to_string())).copied().unwrap_or(0.0);
        assert!(co > 0.8, "Co-occurrence between t1 and t2 should be near 1.0, got {co}");
    }

    #[test]
    fn test_recommendation_modes() {
        let db = setup_test_db();
        insert_track(&db, "t1", "One More Time", "Daft Punk", 320.0);
        insert_track(&db, "t2", "Aerodynamic", "Daft Punk", 210.0);
        insert_track(&db, "t3", "Get Lucky", "Daft Punk", 240.0);
        insert_track(&db, "t4", "Resonance", "HOME", 212.0);

        insert_tag(&db, "tag1", "synthwave", "t1");
        insert_tag(&db, "tag1", "synthwave", "t2");
        insert_tag(&db, "tag2", "chill", "t4");

        log_event(&db, "s1", "d1", PlayEventType::Play, "t1", Some(200.0)).unwrap();
        log_event(&db, "s1", "d1", PlayEventType::Play, "t2", Some(210.0)).unwrap();
        log_event(&db, "s1", "d1", PlayEventType::Like, "t1", None).unwrap();

        // More Like This
        let recs = recommend(
            &db,
            RecommendationRequest {
                mode: RecommendationMode::MoreLikeThis,
                seed_track_id: Some("t1".to_string()),
                tag: None,
                discovery_slider: None,
                limit: Some(5),
            },
        )
        .unwrap();

        assert!(!recs.is_empty(), "MoreLikeThis should return candidates");
        assert_eq!(recs[0].track.id, "t2", "t2 should be top similar track");

        // My Wave
        let my_wave = recommend(
            &db,
            RecommendationRequest {
                mode: RecommendationMode::MyWave,
                seed_track_id: None,
                tag: None,
                discovery_slider: Some(0.5),
                limit: Some(10),
            },
        )
        .unwrap();
        assert_eq!(my_wave.len(), 4, "MyWave should mix all library tracks");

        // New From Artists (t3 is unplayed Daft Punk)
        let new_artists = recommend(
            &db,
            RecommendationRequest {
                mode: RecommendationMode::NewFromArtists,
                seed_track_id: None,
                tag: None,
                discovery_slider: None,
                limit: Some(5),
            },
        )
        .unwrap();
        assert!(new_artists.iter().any(|r| r.track.id == "t3"), "t3 should appear in NewFromArtists");
    }

    #[test]
    fn test_skip_penalty_vs_full_play() {
        let db = setup_test_db();
        insert_track(&db, "t_good", "Good Track", "Band", 200.0);
        insert_track(&db, "t_bad", "Bad Track", "Band", 200.0);

        // Good track: 3 full plays
        for _ in 0..3 {
            log_event(&db, "s_good", "d1", PlayEventType::Play, "t_good", Some(190.0)).unwrap();
        }

        // Bad track: 3 fast skips at 5s
        for _ in 0..3 {
            log_event(&db, "s_bad", "d1", PlayEventType::Play, "t_bad", Some(5.0)).unwrap();
            log_event(&db, "s_bad", "d1", PlayEventType::Skip, "t_bad", Some(5.0)).unwrap();
        }

        let events = load_raw_events(&db).unwrap();
        let stats = compute_behavior_stats(&events, Utc::now());

        let s_good = stats.get("t_good").unwrap();
        let s_bad = stats.get("t_bad").unwrap();

        assert!(s_good.behavioral_affinity > 5.0, "Good track affinity should be strong");
        assert!(s_bad.behavioral_affinity < -3.0, "Fast skips must penalize heavily");
    }

    #[test]
    fn test_tfidf_rare_vs_common_tag() {
        let db = setup_test_db();
        insert_track(&db, "t1", "Track 1", "Artist 1", 180.0);
        insert_track(&db, "t2", "Track 2", "Artist 2", 180.0);
        insert_track(&db, "t3", "Track 3", "Artist 3", 180.0);
        insert_track(&db, "t4", "Track 4", "Artist 4", 180.0);

        // "pop" is common (on 4 tracks), "vaporwave" is rare (on only 1 track)
        insert_tag(&db, "tag_pop", "pop", "t1");
        insert_tag(&db, "tag_pop", "pop", "t2");
        insert_tag(&db, "tag_pop", "pop", "t3");
        insert_tag(&db, "tag_pop", "pop", "t4");
        insert_tag(&db, "tag_rare", "vaporwave", "t1");

        let mut tracks = library::list_tracks(&db).unwrap();
        let tags_map = tags::tags_by_track(&db).unwrap();
        for t in &mut tracks {
            if let Some(list) = tags_map.get(&t.id) {
                t.tags = list.iter().map(|tag| tag.name.clone()).collect();
            }
        }
        let idf = compute_tag_idf(&tracks);
        let idf_pop = idf.get("pop").copied().unwrap_or(0.0);
        let idf_rare = idf.get("vaporwave").copied().unwrap_or(0.0);

        assert!(
            idf_rare > idf_pop,
            "Rare tag vaporwave ({idf_rare}) must have higher IDF than common tag pop ({idf_pop})"
        );
    }

    #[test]
    fn test_forgotten_gems_recency() {
        let db = setup_test_db();
        insert_track(&db, "t_old", "Old Classic", "Legends", 300.0);
        insert_track(&db, "t_recent", "Recent Hit", "Newbies", 180.0);

        // Insert an event 30 days ago for t_old
        let old_time = Utc::now() - chrono::Duration::days(30);
        db.execute(
            "INSERT INTO play_events (type, track_id, position_sec, at_iso, session_id, device_id)
             VALUES ('play', 't_old', 250.0, ?1, 's_old', 'd1')",
            [old_time.to_rfc3339()],
        )
        .unwrap();

        // Insert an event today for t_recent
        log_event(&db, "s_now", "d1", PlayEventType::Play, "t_recent", Some(180.0)).unwrap();

        let gems = recommend(
            &db,
            RecommendationRequest {
                mode: RecommendationMode::ForgottenGems,
                seed_track_id: None,
                tag: None,
                discovery_slider: None,
                limit: Some(10),
            },
        )
        .unwrap();

        assert!(
            gems.iter().any(|r| r.track.id == "t_old"),
            "Old track not played for 30 days must be in Forgotten Gems"
        );
        assert!(
            !gems.iter().any(|r| r.track.id == "t_recent"),
            "Freshly played track must NOT appear in Forgotten Gems"
        );
    }

    #[test]
    fn test_recommend_for_tracks() {
        let db = setup_test_db();
        insert_track(&db, "p1", "Song 1", "Artist A", 180.0);
        insert_track(&db, "p2", "Song 2", "Artist B", 200.0);
        insert_track(&db, "other1", "Similar Song", "Artist A", 190.0);
        insert_track(&db, "other2", "Unrelated Song", "Artist C", 400.0);

        insert_tag(&db, "tag_rock", "rock", "p1");
        insert_tag(&db, "tag_rock", "rock", "other1");

        let mut tracks = library::list_tracks(&db).unwrap();
        let tags_map = tags::tags_by_track(&db).unwrap();
        for t in &mut tracks {
            if let Some(list) = tags_map.get(&t.id) {
                t.tags = list.iter().map(|tag| tag.name.clone()).collect();
            }
        }
        let seed: Vec<Track> = tracks
            .iter()
            .filter(|t| t.id == "p1" || t.id == "p2")
            .cloned()
            .collect();
        assert_eq!(seed.len(), 2);
        let wave = recommend_for_tracks(&db, &seed, 10).unwrap();

        assert!(!wave.is_empty(), "Wave should not be empty");
        assert!(
            wave.iter().any(|r| r.track.id == "other1"),
            "similar track should be included in playlist wave"
        );
        assert!(
            !wave.iter().any(|r| r.track.id == "p1" || r.track.id == "p2"),
            "wave must recommend other tracks, never the playlist's own"
        );
    }
}
