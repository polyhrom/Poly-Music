//! `cargo run -p polyhrome-provider-soundcloud --example trending` — chart, search and
//! one stream: what SoundCloud serves right now, and whether the AAC → ADTS remux
//! knows its exact length from segment heads.
#[tokio::main(flavor = "current_thread")]
async fn main() {
    let t = std::time::Instant::now();
    let found = polyhrome_provider_soundcloud::search_tracks("hip hop").await;
    match &found {
        Ok(l) => println!("search: {} playable in {:?}", l.len(), t.elapsed()),
        Err(e) => println!("search error: {e}"),
    }
    match polyhrome_provider_soundcloud::trending().await {
        Ok(l) => println!("trending: {} playable", l.len()),
        Err(e) => println!("trending error: {e}"),
    }
    let Some(c) = found.ok().and_then(|l| l.into_iter().next()) else { return };
    let (url, hls) = match polyhrome_provider_soundcloud::stream_source(&c.external_id).await {
        Ok(s) => s,
        Err(e) => return println!("stream error: {e}"),
    };
    println!("stream ok, hls={hls}");
    if !hls {
        return;
    }
    let http = reqwest::Client::new();
    let m3u8 = http.get(&url).send().await.unwrap().text().await.unwrap();
    let (init, segs) = polyhrome_provider_soundcloud::adts::playlist(&m3u8, &url);
    let init = http.get(init.unwrap()).send().await.unwrap().bytes().await.unwrap();
    let remux = polyhrome_provider_soundcloud::adts::Remux::new(&init).expect("AAC config");
    let (mut out, mut predicted) = (Vec::new(), 0usize);
    let t = std::time::Instant::now();
    for u in &segs {
        let head = http.get(u).header("Range", "bytes=0-8191").send().await.unwrap().bytes().await.unwrap();
        predicted += remux.segment_len(&head).expect("moof in 8 KB");
    }
    println!("heads: {} in {:?}", segs.len(), t.elapsed());
    for u in &segs {
        let seg = http.get(u).send().await.unwrap().bytes().await.unwrap();
        out.extend(remux.segment(&seg));
    }
    let path = std::env::temp_dir().join("sc-test.aac");
    std::fs::write(&path, &out).unwrap();
    println!("remux: {} B, predicted {} B, equal={}", out.len(), predicted, out.len() == predicted);
}
