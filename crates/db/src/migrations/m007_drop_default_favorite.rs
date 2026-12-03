use rusqlite::Connection;

pub const ID: &str = "007_drop_default_favorite";

/// Undoes m006's built-in favourite ("ghost boy" by Lil Peep). «Моя волна» is seeded
/// by favourites first, so every fresh install started out on the same Lil Peep radio
/// instead of the listener's own taste. Only that seeded row (its fixed id) goes — a
/// like the listener gave the same song themselves has a different id and stays.
pub fn up(db: &Connection) -> rusqlite::Result<()> {
    db.execute("DELETE FROM favorites WHERE id = 'default-fav-ghost-boy'", [])?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use rusqlite::Connection;

    #[test]
    fn fresh_install_has_no_seeded_favourite() {
        let db = Connection::open_in_memory().unwrap();
        for m in super::super::MIGRATIONS {
            (m.up)(&db).unwrap();
        }
        let n: i64 = db.query_row("SELECT COUNT(*) FROM favorites", [], |r| r.get(0)).unwrap();
        assert_eq!(n, 0);
    }
}
