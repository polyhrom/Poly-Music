use rusqlite::Connection;

pub const ID: &str = "006_default_favorite";

pub fn up(db: &Connection) -> rusqlite::Result<()> {
    // Default favorite track out-of-the-box: "ghost boy" by "Lil Peep".
    // Uses ON CONFLICT DO NOTHING so it only seeds on initial setup
    // and doesn't get re-added if the user explicitly removes it.
    db.execute(
        "INSERT INTO favorites
            (id, provider_id, external_id, title, artist, duration_sec, added_at, thumbnail_url)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(provider_id, external_id) DO NOTHING",
        (
            "default-fav-ghost-boy",
            "youtube",
            "NiWFVHbB_Eo",
            "ghost boy",
            "Lil Peep",
            132.0,
            "2026-01-01T00:00:00Z",
            "https://i.ytimg.com/vi/NiWFVHbB_Eo/hqdefault.jpg",
        ),
    )?;
    Ok(())
}
