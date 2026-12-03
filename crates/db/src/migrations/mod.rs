pub mod m001_init;
pub mod m002_tracks_file_path_unique;
pub mod m003_favorites;
pub mod m004_track_gain;
pub mod m005_favorites_thumbnail;
pub mod m006_default_favorite;
pub mod m007_drop_default_favorite;

use rusqlite::Connection;

pub struct Migration {
    pub id: &'static str,
    pub up: fn(&Connection) -> rusqlite::Result<()>,
}

// New migrations append here in order; never edit an already-applied one.
pub const MIGRATIONS: &[Migration] = &[
    Migration {
        id: m001_init::ID,
        up: m001_init::up,
    },
    Migration {
        id: m002_tracks_file_path_unique::ID,
        up: m002_tracks_file_path_unique::up,
    },
    Migration {
        id: m003_favorites::ID,
        up: m003_favorites::up,
    },
    Migration {
        id: m004_track_gain::ID,
        up: m004_track_gain::up,
    },
    Migration {
        id: m005_favorites_thumbnail::ID,
        up: m005_favorites_thumbnail::up,
    },
    Migration {
        id: m006_default_favorite::ID,
        up: m006_default_favorite::up,
    },
    Migration {
        id: m007_drop_default_favorite::ID,
        up: m007_drop_default_favorite::up,
    },
];
