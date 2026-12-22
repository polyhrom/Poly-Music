//! Extensive live benchmark & correctness suite for Spotify search + substitution.
//!
//! Run with:
//! `cargo run -p polyhrome-provider-spotify --example search_bench`

use std::time::{Duration, Instant};

use polyhrome_provider_soundcloud as soundcloud;
use polyhrome_provider_spotify as spotify;
use polyhrome_provider_youtube as youtube;

struct QueryCase {
    label: &'static str,
    query: &'static str,
    expect_any: &'static [&'static str],
}

const CASES: &[QueryCase] = &[
    QueryCase {
        label: "RU rock classic",
        query: "Кино Группа крови",
        expect_any: &["группа крови", "gruppa krovi", "кино", "kino"],
    },
    QueryCase {
        label: "RU letter ё",
        query: "Земфира Хочешь",
        expect_any: &["хочешь", "земфира", "zemfira"],
    },
    QueryCase {
        label: "RU hip-hop",
        query: "Miyagi & Эндшпиль I Got Love",
        expect_any: &["i got love", "miyagi"],
    },
    QueryCase {
        label: "RU indie/post-punk",
        query: "Молчат Дома Судно",
        expect_any: &["судно", "sudno", "молчат дома", "molchat doma"],
    },
    QueryCase {
        label: "RU pop/alt",
        query: "zhanulka тамагочи",
        expect_any: &["тамагочи", "zhanulka"],
    },
    QueryCase {
        label: "EN pop hit",
        query: "The Weeknd Blinding Lights",
        expect_any: &["blinding lights", "weeknd"],
    },
    QueryCase {
        label: "EN grunge rock",
        query: "Nirvana Smells Like Teen Spirit",
        expect_any: &["smells like teen spirit", "nirvana"],
    },
    QueryCase {
        label: "EN emo rap feat",
        query: "Lil Peep Lil Tracy Witchblades",
        expect_any: &["witchblades", "lil peep"],
    },
    QueryCase {
        label: "EN electronic",
        query: "Daft Punk Instant Crush",
        expect_any: &["instant crush", "daft punk"],
    },
    QueryCase {
        label: "EN special chars & '",
        query: "Guns N' Roses Sweet Child O' Mine",
        expect_any: &["sweet child", "guns n"],
    },
    QueryCase {
        label: "EN remix / slowed",
        query: "Kordhell Murder In My Mind",
        expect_any: &["murder in my mind", "kordhell"],
    },
    QueryCase {
        label: "EN classic 80s",
        query: "Rick Astley Never Gonna Give You Up",
        expect_any: &["never gonna give you up", "rick astley"],
    },
    QueryCase {
        label: "EN alt metal",
        query: "Deftones Be Quiet and Drive",
        expect_any: &["be quiet", "deftones"],
    },
    QueryCase {
        label: "JP anime OST",
        query: "YOASOBI Idol",
        expect_any: &["idol", "アイドル", "yoasobi"],
    },
    QueryCase {
        label: "Short 1-word query",
        query: "Radiohead Creep",
        expect_any: &["creep", "radiohead"],
    },
];

#[tokio::main]
async fn main() {
    println!("=== 1. Prewarm anonymous Spotify token ===");
    let t0 = Instant::now();
    spotify::prewarm().await;
    println!("prewarm completed in {} ms\n", t0.elapsed().as_millis());

    println!("=== 2. Live Search Suite ({} diverse songs) ===", CASES.len());
    let mut passed = 0usize;
    let mut total_ms = 0u128;
    let mut first_sample_id: Option<(String, String, String)> = None;
    let mut subst_samples: Vec<(String, String, f64)> = Vec::new();

    for (idx, case) in CASES.iter().enumerate() {
        let t = Instant::now();
        let res = spotify::search_tracks(case.query).await;
        let ms = t.elapsed().as_millis();
        total_ms += ms;
        match res {
            Ok(list) if !list.is_empty() => {
                let top = &list[0];
                let artist = top.artist.as_deref().unwrap_or("");
                let hay = format!("{} {}", top.title, artist).to_lowercase();
                let matched = case.expect_any.iter().any(|needle| hay.contains(needle));
                let has_cdn = top
                    .thumbnail_url
                    .as_deref()
                    .is_some_and(|u| u.starts_with("https://image-cdn-ak.spotifycdn.com/image/"));
                let cover_ok = if let Some(u) = top.thumbnail_url.as_deref() {
                    probe_cover(u).await
                } else {
                    false
                };
                let valid_id = spotify::id_ok(&top.external_id);
                let ok = matched && has_cdn && cover_ok && valid_id && list.len() >= 40;
                if ok {
                    passed += 1;
                }
                if first_sample_id.is_none() {
                    first_sample_id = Some((
                        top.external_id.clone(),
                        top.title.clone(),
                        artist.to_string(),
                    ));
                }
                if matches!(idx, 0 | 5 | 6) {
                    subst_samples.push((
                        top.title.clone(),
                        artist.to_string(),
                        top.duration_sec.unwrap_or(0.0),
                    ));
                }
                println!(
                    "[{:02}] {:<4} {:>4} ms | {:>3} hits | {:<20} | {} — {} ({:.0}s) | cdn={} img200={}",
                    idx + 1,
                    if ok { "PASS" } else { "WARN" },
                    ms,
                    list.len(),
                    case.label,
                    top.title,
                    artist,
                    top.duration_sec.unwrap_or(0.0),
                    has_cdn,
                    cover_ok
                );
            }
            Ok(_) => {
                println!("[{:02}] FAIL {:>4} ms |  0 hits | {}", idx + 1, ms, case.label);
            }
            Err(e) => {
                println!("[{:02}] ERR  {:>4} ms | {} | {e}", idx + 1, ms, case.label);
            }
        }
    }

    println!(
        "\nSearch summary: {}/{} passed, avg latency = {} ms",
        passed,
        CASES.len(),
        total_ms / (CASES.len() as u128).max(1)
    );

    println!("\n=== 3. Repeat Cache Latency Check ===");
    let t_cache = Instant::now();
    let cached = spotify::search_tracks_fast("Nirvana Smells Like Teen Spirit", Duration::from_millis(500)).await;
    let cache_us = t_cache.elapsed().as_micros();
    println!(
        "Cached repeat hit: {} hits in {} us ({:.3} ms)",
        cached.map(|v| v.len()).unwrap_or(0),
        cache_us,
        cache_us as f64 / 1000.0
    );

    println!("\n=== 4. Cold Embed track_meta(id) Check ===");
    if let Some((id, expected_title, _)) = first_sample_id {
        let tm = Instant::now();
        match spotify::track_meta(&id).await {
            Some((t, a, d)) => {
                println!(
                    "PASS track_meta({}) in {} ms -> {} — {} ({:.0}s) [expected ~{}]",
                    id,
                    tm.elapsed().as_millis(),
                    t,
                    a,
                    d,
                    expected_title
                );
            }
            None => println!("FAIL track_meta({id}): None"),
        }
    }

    println!("\n=== 4b. Full Artist Search & Profile Checks (Cyrillic + Latin) ===");
    for (q, expected_artist, min_exact) in [
        ("лил пип", "lil peep", 250usize),
        ("Lil Peep", "lil peep", 250usize),
        ("Нирвана", "nirvana", 500usize),
        ("Скриптонит", "скриптонит", 350usize),
    ] {
        let ts = Instant::now();
        match spotify::search_tracks(q).await {
            Ok(list) => {
                let exact_cnt = list
                    .iter()
                    .filter(|t| {
                        t.artist.as_deref().is_some_and(|a| {
                            a.split(", ")
                                .any(|p| p.trim().to_lowercase() == expected_artist)
                        })
                    })
                    .count();
                let ok = exact_cnt >= min_exact;
                println!(
                    "{:<4} search_tracks({:?}) in {:>4} ms -> {:>4} total ({:>3} exact '{}')",
                    if ok { "PASS" } else { "WARN" },
                    q,
                    ts.elapsed().as_millis(),
                    list.len(),
                    exact_cnt,
                    expected_artist
                );
            }
            Err(e) => println!("FAIL search_tracks({q:?}): {e}"),
        }
    }

    for q in ["лил пип", "Lil Peep", "Нирвана"] {
        let ta = Instant::now();
        match spotify::artist_profile(q).await {
            Ok(p) => println!(
                "PASS artist_profile({:?}) in {:>4} ms -> name={:?}, {} tracks, avatar={:?}",
                q,
                ta.elapsed().as_millis(),
                p.name,
                p.tracks.len(),
                p.avatar_url
            ),
            Err(e) => println!("FAIL artist_profile({q:?}): {e}"),
        }
    }

    println!("\n=== 5. Full-Copy Substitution Playback Check (Spotify -> YT/SC full stream) ===");
    for (title, artist, dur) in subst_samples {
        let q = format!("{artist} {title}");
        let ts = Instant::now();
        let (yt, sc) = tokio::join!(youtube::search_music(&q), soundcloud::search_tracks(&q));
        let mut played = None;
        for c in yt.unwrap_or_default().into_iter().take(3) {
            if let Ok((url, ua, _)) = youtube::stream_source(&c.external_id).await {
                if probe_stream(&url, Some(&ua)).await {
                    played = Some(("youtube", c.title, c.duration_sec.unwrap_or(0.0)));
                    break;
                }
            }
        }
        if played.is_none() {
            for c in sc.unwrap_or_default().into_iter().take(3) {
                if let Ok((url, _)) = soundcloud::stream_source(&c.external_id).await {
                    if probe_stream(&url, None).await {
                        played = Some(("soundcloud", c.title, c.duration_sec.unwrap_or(0.0)));
                        break;
                    }
                }
            }
        }
        match played {
            Some((src, matched_title, matched_dur)) => println!(
                "PASS {:>4} ms | Spotify '{} — {}' ({:.0}s) -> {} '{}' ({:.0}s)",
                ts.elapsed().as_millis(),
                artist,
                title,
                dur,
                src,
                matched_title,
                matched_dur
            ),
            None => println!(
                "FAIL {:>4} ms | Spotify '{} — {}' could not resolve playable stream",
                ts.elapsed().as_millis(),
                artist,
                title
            ),
        }
    }
}

async fn probe_cover(url: &str) -> bool {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(6))
        .build()
        .unwrap_or_default();
    match client.get(url).send().await {
        Ok(r) if r.status().is_success() => r
            .bytes()
            .await
            .map(|b| b.len() > 1000)
            .unwrap_or(false),
        _ => false,
    }
}

async fn probe_stream(url: &str, ua: Option<&str>) -> bool {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(6))
        .build()
        .unwrap_or_default();
    let mut req = client.get(url).header("Range", "bytes=0-1023");
    if let Some(u) = ua {
        req = req.header("User-Agent", u);
    }
    req.send()
        .await
        .map(|r| r.status().is_success())
        .unwrap_or(false)
}
