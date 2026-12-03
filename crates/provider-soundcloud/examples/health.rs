//! `cargo run -p polyhrome-provider-soundcloud --example health` — the hourly check on the
//! home server (ops/poly-health.sh): search, chart and one playable stream, the way the
//! app does it. Prints one line; exit code 1 means SoundCloud broke something.
use polyhrome_provider_soundcloud as sc;

async fn check() -> Result<String, String> {
    let found = sc::search_tracks("hip hop").await.map_err(|e| format!("поиск: {e}"))?;
    if found.len() < 5 {
        return Err(format!("поиск вернул {} треков", found.len()));
    }
    let chart = sc::trending().await.map_err(|e| format!("чарт: {e}"))?;
    if chart.len() < 10 {
        return Err(format!("чарт вернул {} треков", chart.len()));
    }
    // A few tracks: one may be region-locked or a snippet; all of them failing is the alarm.
    let mut last = String::new();
    for c in found.iter().take(3) {
        match stream(&c.external_id).await {
            Ok(kind) => return Ok(format!("ok: поиск {}, чарт {}, поток {kind}", found.len(), chart.len())),
            Err(e) => last = e,
        }
    }
    Err(format!("поток: {last}"))
}

async fn stream(id: &str) -> Result<&'static str, String> {
    let (url, hls) = sc::stream_source(id).await.map_err(|e| e.to_string())?;
    if !hls {
        return Ok("mp3");
    }
    let http = reqwest::Client::new();
    let get = |u: String, range: bool| {
        let r = http.get(u);
        let r = if range { r.header("Range", "bytes=0-16383") } else { r };
        async move { r.send().await?.error_for_status()?.bytes().await }
    };
    let m3u8 = get(url.clone(), false).await.map_err(|e| format!("плейлист: {e}"))?;
    let (init, segs) = sc::adts::playlist(&String::from_utf8_lossy(&m3u8), &url);
    let (init, first) = (init.ok_or("нет init-сегмента")?, segs.first().cloned().ok_or("нет сегментов")?);
    let init = get(init, false).await.map_err(|e| format!("init: {e}"))?;
    let remux = sc::adts::Remux::new(&init).ok_or("незнакомый AAC init")?;
    let head = get(first, true).await.map_err(|e| format!("сегмент: {e}"))?;
    remux.segment_len(&head).ok_or("не разобрал сегмент")?;
    Ok("aac")
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    match check().await {
        Ok(s) => println!("{s}"),
        Err(e) => {
            println!("{e}");
            std::process::exit(1);
        }
    }
}
