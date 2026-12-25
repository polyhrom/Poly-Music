//! cargo run -p polyhrome-provider-youtube --example ytdiag -- "query" ...
//! Searches each query, resolves the stream like the app does, then reads it at
//! the start, the middle, and in full.
#[tokio::main(flavor = "current_thread")]
async fn main() {
    let http = reqwest::Client::new();
    for q in std::env::args().skip(1) {
        let hits = polyhrome_provider_youtube::search_music(&q).await.unwrap_or_default();
        let Some(h) = hits.first() else { println!("{q}: no hits"); continue };
        println!("== {q} → {} [{}]", h.title, h.external_id);
        let (url, ua, ext) = match polyhrome_provider_youtube::stream_source(&h.external_id).await {
            Ok(s) => s,
            Err(e) => { println!("   resolve: {e}"); continue }
        };
        let clen: u64 = url.split("clen=").nth(1).and_then(|s| s.split('&').next()).and_then(|s| s.parse().ok()).unwrap_or(0);
        println!("   ext {ext}, clen {clen}, c={}", url.split("&c=").nth(1).and_then(|s| s.split('&').next()).unwrap_or("?"));
        for (name, range) in [("1MiB@0", "bytes=0-1048575".to_string()), ("1MiB@1M", format!("bytes=1048576-{}", (2097151).min(clen.saturating_sub(1))))] {
            let t = std::time::Instant::now();
            let mut rq = http.get(&url).header("User-Agent", &ua);
            if !range.is_empty() { rq = rq.header("Range", &range); }
            match rq.send().await {
                Ok(r) => {
                    let st = r.status();
                    let n = r.bytes().await.map(|b| b.len()).unwrap_or(0);
                    println!("   {name}: HTTP {st}, {n} bytes, {:?}", t.elapsed());
                }
                Err(e) => println!("   {name}: {e}"),
            }
        }
    }
}
