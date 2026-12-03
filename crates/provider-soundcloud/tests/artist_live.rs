//! Live network check (ignored by default): `cargo test -p polyhrome-provider-soundcloud -- --ignored`.
#[tokio::test]
#[ignore]
async fn lil_peep_profile() {
    let p = polyhrome_provider_soundcloud::artist_profile(None, "Lil Peep").await.unwrap();
    println!("{} | {:?} | {:?} | {} tracks: {:?}", p.name, p.subtitle, p.avatar_url, p.tracks.len(),
        p.tracks.iter().take(3).map(|t| &t.title).collect::<Vec<_>>());
    assert!(!p.tracks.is_empty());
}
