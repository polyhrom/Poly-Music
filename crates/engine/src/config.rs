use std::env;
use std::path::PathBuf;

/// Dev default: `<repo>/data` and `<repo>/library` — easy to find/inspect while
/// developing. A packaged build (Stage 9) defaults instead to real per-user Windows
/// directories (`%APPDATA%\Polyhrome`, `%USERPROFILE%\Music\Polyhrome`) since
/// `repo_root` there is just wherever the exe got installed (often
/// `Program Files`, not writable by a normal user). `PLAYER_DATA_DIR`/
/// `PLAYER_LIBRARY_DIR` override either default in both cases.
#[derive(Debug, Clone)]
pub struct Config {
    pub repo_root: PathBuf,
    pub data_dir: PathBuf,
    pub library_dir: PathBuf,
}

impl Config {
    pub fn from_env(repo_root: &std::path::Path) -> Self {
        let data_dir = env::var("PLAYER_DATA_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|_| default_data_dir(repo_root));
        let library_dir = env::var("PLAYER_LIBRARY_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|_| default_library_dir(repo_root));
        Self {
            repo_root: repo_root.to_path_buf(),
            data_dir,
            library_dir,
        }
    }

    pub fn db_file_path(&self) -> PathBuf {
        self.data_dir.join("player.db")
    }
}

fn default_data_dir(repo_root: &std::path::Path) -> PathBuf {
    #[cfg(target_os = "android")]
    {
        let candidates = [
            "/data/user/0/com.polyhrom.polyhrome/files",
            "/data/data/com.polyhrom.polyhrome/files",
        ];
        for c in candidates {
            let p = PathBuf::from(c);
            if std::fs::create_dir_all(&p).is_ok() {
                return p;
            }
        }
        return PathBuf::from("/data/data/com.polyhrom.polyhrome/files");
    }

    #[cfg(not(target_os = "android"))]
    {
        if cfg!(debug_assertions) {
            return repo_root.join("data");
        }
        env::var("APPDATA")
            .map(|p| PathBuf::from(p).join("Polyhrome"))
            .unwrap_or_else(|_| repo_root.join("data"))
    }
}

fn default_library_dir(repo_root: &std::path::Path) -> PathBuf {
    #[cfg(target_os = "android")]
    {
        let candidates = [
            "/data/user/0/com.polyhrom.polyhrome/files/library",
            "/data/data/com.polyhrom.polyhrome/files/library",
            "/sdcard/Music/Polyhrome",
        ];
        for c in candidates {
            let p = PathBuf::from(c);
            if std::fs::create_dir_all(&p).is_ok() {
                return p;
            }
        }
        return PathBuf::from("/data/data/com.polyhrom.polyhrome/files/library");
    }

    #[cfg(not(target_os = "android"))]
    {
        if cfg!(debug_assertions) {
            return repo_root.join("library");
        }
        env::var("USERPROFILE")
            .map(|p| PathBuf::from(p).join("Music").join("Polyhrome"))
            .unwrap_or_else(|_| repo_root.join("library"))
    }
}
