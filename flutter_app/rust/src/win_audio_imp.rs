//! Platform implementation for `crate::api::win_audio` (kept outside `src/api/`
//! so `flutter_rust_bridge_codegen` does not generate bindings for internal helpers).

pub(crate) use imp::{
    download_progress, list_devices, load, pause, play, poll, seek, set_device, set_eq, set_speed,
    set_volume, stop,
};

#[cfg(any(windows, target_os = "linux"))]
mod imp {
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::{mpsc, Arc, LazyLock, Mutex, OnceLock};
    use std::time::{Duration, Instant};

    use futures_util::StreamExt;
    use polyhrome_audio::{RodioAudioEngine, BASS_HZ, MID_HZ, TREBLE_HZ};
    use polyhrome_shared::{AudioEngine, EqBand};
    use tokio::io::{AsyncSeekExt, AsyncWriteExt};

    use crate::api::win_audio::WinDeckState;

    const TICK_INTERVAL: Duration = Duration::from_millis(50);
    const DEFAULT_DEVICE_CHECK_INTERVAL: Duration = Duration::from_millis(500);
    const MAX_TEMP_DOWNLOAD_BYTES: u64 = 256 * 1024 * 1024;

    struct DeckDownloadProgress {
        downloaded_bytes: AtomicU64,
        total_bytes: AtomicU64,
        active: AtomicBool,
    }

    impl DeckDownloadProgress {
        const fn new() -> Self {
            Self {
                downloaded_bytes: AtomicU64::new(0),
                total_bytes: AtomicU64::new(0),
                active: AtomicBool::new(false),
            }
        }

        fn reset(&self, active: bool) {
            self.downloaded_bytes.store(0, Ordering::Release);
            self.total_bytes.store(0, Ordering::Release);
            self.active.store(active, Ordering::Release);
        }

        fn update(&self, downloaded: u64, total: u64) {
            self.downloaded_bytes.store(downloaded, Ordering::Release);
            self.total_bytes.store(total, Ordering::Release);
        }

        fn snapshot(&self) -> (u64, u64, bool) {
            (
                self.downloaded_bytes.load(Ordering::Acquire),
                self.total_bytes.load(Ordering::Acquire),
                self.active.load(Ordering::Acquire),
            )
        }
    }

    static DECK_DOWNLOAD_PROGRESS: [DeckDownloadProgress; 2] = [
        DeckDownloadProgress::new(),
        DeckDownloadProgress::new(),
    ];

    pub(crate) fn download_progress(deck: i32) -> (u64, u64, bool) {
        DECK_DOWNLOAD_PROGRESS[deck_idx(deck)].snapshot()
    }

    /// Tracks the OS default output device name while the user has selected
    /// "System default" (`selected_device == None`), detecting both live default
    /// endpoint switches (e.g. Windows speakers ↔ headphones) and transient
    /// endpoint drops/reconnects (USB DAC / HDMI wake / Bluetooth handshake).
    #[derive(Debug, Default, Clone, PartialEq, Eq)]
    struct DefaultOutputTracker {
        last_opened_default: Option<String>,
        dirty: bool,
    }

    impl DefaultOutputTracker {
        fn record_opened(&mut self, current_default: Option<String>) {
            self.last_opened_default = current_default;
            self.dirty = false;
        }

        fn clear_dirty(&mut self) {
            self.dirty = false;
        }

        fn needs_reopen(
            &mut self,
            selected_device: Option<&str>,
            current_default: Option<&str>,
        ) -> bool {
            if selected_device.is_some() {
                self.dirty = false;
                return false;
            }
            let Some(cur) = current_default else {
                self.dirty = true;
                return false;
            };
            if self.dirty {
                return true;
            }
            match self.last_opened_default.as_deref() {
                None => {
                    self.last_opened_default = Some(cur.to_string());
                    false
                }
                Some(prev) => prev != cur,
            }
        }
    }

    #[derive(Clone, Copy)]
    struct DeckParams {
        volume: f32,
        speed: f32,
        eq: [f32; 3],
    }

    impl Default for DeckParams {
        fn default() -> Self {
            Self {
                volume: 1.0,
                speed: 1.0,
                eq: [0.0, 0.0, 0.0],
            }
        }
    }

    #[derive(Default)]
    struct DeckRuntime {
        loaded: bool,
        loaded_gen: u64,
        loaded_path: Option<String>,
        track_id: String,
        user_paused: bool,
        was_playing: bool,
        sink_drained: bool,
        completed_fired: bool,
        duration_sec: f64,
        track_pos_sec: f64,
        last_seek_at: Option<(Instant, f64)>,
    }

    const MAX_SEEK_SEC: f64 = 365.0 * 24.0 * 3600.0;

    /// Clamps a seek position safely away from EOF so VBR duration estimation jitter
    /// or tail seeks never drain the audio sink into an unintended track skip.
    fn clamp_seek_target(target_sec: f64, duration_sec: f64) -> f64 {
        if !target_sec.is_finite() || target_sec <= 0.0 {
            return 0.0;
        }
        let bounded = target_sec.min(MAX_SEEK_SEC);
        if duration_sec.is_finite() && duration_sec > 2.5 {
            bounded.min((duration_sec - 1.2).max(0.0))
        } else if duration_sec.is_finite() && duration_sec > 0.0 {
            bounded.min((duration_sec - 0.15).max(0.0))
        } else {
            bounded
        }
    }

    enum AudioCmd {
        PrepareLoad {
            deck: usize,
            gen: u64,
            reply: mpsc::SyncSender<()>,
        },
        Load {
            deck: usize,
            gen: u64,
            path: String,
            is_temp: bool,
            initial_pos: f64,
            duration_sec: f64,
            reply: mpsc::SyncSender<anyhow::Result<f64>>,
        },
        Play {
            deck: usize,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
        Pause {
            deck: usize,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
        Stop {
            deck: usize,
            gen: u64,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
        Seek {
            deck: usize,
            position_sec: f64,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
        SetVolume {
            deck: usize,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
        SetSpeed {
            deck: usize,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
        SetEq {
            deck: usize,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
        ListDevices {
            reply: mpsc::SyncSender<Vec<String>>,
        },
        SetDevice {
            name: Option<String>,
            reply: mpsc::SyncSender<anyhow::Result<()>>,
        },
    }

    static DECK_STATES: LazyLock<Arc<[Mutex<WinDeckState>; 2]>> = LazyLock::new(|| {
        Arc::new([
            Mutex::new(WinDeckState::default()),
            Mutex::new(WinDeckState::default()),
        ])
    });

    static DECK_GEN: [AtomicU64; 2] = [AtomicU64::new(0), AtomicU64::new(0)];

    static DECK_PARAMS: LazyLock<[Mutex<DeckParams>; 2]> = LazyLock::new(|| {
        [
            Mutex::new(DeckParams::default()),
            Mutex::new(DeckParams::default()),
        ]
    });

    static WORKER_TX: OnceLock<mpsc::Sender<AudioCmd>> = OnceLock::new();

    #[inline]
    fn deck_idx(deck: i32) -> usize {
        deck.clamp(0, 1) as usize
    }

    #[cfg(target_os = "linux")]
    fn current_euid() -> Option<u32> {
        use std::os::unix::fs::MetadataExt;
        if let Ok(status) = std::fs::read_to_string("/proc/self/status") {
            for line in status.lines() {
                if let Some(rest) = line.strip_prefix("Uid:") {
                    if let Some(euid) = rest.split_whitespace().nth(1).and_then(|s| s.parse::<u32>().ok()) {
                        return Some(euid);
                    }
                }
            }
        }
        std::fs::metadata("/proc/self").ok().map(|m| m.uid())
    }

    fn temp_decks_dir() -> PathBuf {
        #[cfg(target_os = "linux")]
        {
            if let Some(runtime_dir) = std::env::var_os("XDG_RUNTIME_DIR")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
            {
                return runtime_dir.join("poly-decks");
            }
            if let Some(cache_home) = std::env::var_os("XDG_CACHE_HOME")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
            {
                return cache_home.join("poly_music").join("decks");
            }
            if let Some(home) = std::env::var_os("HOME")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
            {
                return home.join(".cache").join("poly_music").join("decks");
            }
            let uid = current_euid().unwrap_or(0);
            std::env::temp_dir().join(format!("poly-decks-uid-{uid}-{}", std::process::id()))
        }
        #[cfg(not(target_os = "linux"))]
        {
            static WIN_DECKS_DIR: OnceLock<PathBuf> = OnceLock::new();
            WIN_DECKS_DIR
                .get_or_init(|| {
                    use rand::RngCore;
                    let mut rnd = [0u8; 6];
                    rand::thread_rng().fill_bytes(&mut rnd);
                    let hex: String = rnd.iter().map(|b| format!("{b:02x}")).collect();
                    let name = format!("poly-decks-{}-{hex}", std::process::id());
                    if let Some(local) = std::env::var_os("LOCALAPPDATA")
                        .map(PathBuf::from)
                        .filter(|p| p.is_absolute())
                    {
                        return local.join("PolyMusic").join("Temp").join(name);
                    }
                    std::env::temp_dir().join(name)
                })
                .clone()
        }
    }

    fn ensure_private_decks_dir(dir: &Path) -> anyhow::Result<()> {
        #[cfg(target_os = "linux")]
        {
            use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
            if let Some(parent) = dir.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            match std::fs::DirBuilder::new().mode(0o700).create(dir) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e.into()),
            }
            let meta = std::fs::symlink_metadata(dir)?;
            if meta.file_type().is_symlink() || !meta.is_dir() {
                anyhow::bail!("refusing to use symlink or non-directory decks dir");
            }
            let euid = current_euid().ok_or_else(|| anyhow::anyhow!("cannot determine effective uid"))?;
            if meta.uid() != euid {
                anyhow::bail!("decks dir is not owned by current user");
            }
            if (meta.mode() & 0o077) != 0 {
                std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
            }
            Ok(())
        }
        #[cfg(not(target_os = "linux"))]
        {
            #[cfg(windows)]
            {
                use std::os::windows::fs::MetadataExt;
                const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
                // Check ancestor components under LocalAppData/Temp for junctions/symlinks.
                if let Some(parent) = dir.parent() {
                    if parent.exists() {
                        let pmeta = std::fs::symlink_metadata(parent)?;
                        if (pmeta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0
                            || !pmeta.is_dir()
                        {
                            anyhow::bail!("refusing to use reparse point parent for decks dir");
                        }
                    }
                }
                std::fs::create_dir_all(dir)?;
                let meta = std::fs::symlink_metadata(dir)?;
                if (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0 || !meta.is_dir() {
                    anyhow::bail!("refusing to use reparse point or non-directory decks dir");
                }
                Ok(())
            }
            #[cfg(not(windows))]
            {
                std::fs::create_dir_all(dir)?;
                Ok(())
            }
        }
    }

    fn cleanup_deck_files(dir: &Path, deck: usize, keep_gen: Option<u64>) {
        if ensure_private_decks_dir(dir).is_err() {
            return;
        }
        let prefix = format!("deck_{deck}_");
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            let Some(rest) = name_str.strip_prefix(&prefix) else {
                continue;
            };
            if let Some(min_keep) = keep_gen {
                // Keep the target generation AND any newer generation created concurrently.
                if let Some(file_gen) = rest.split('.').next().and_then(|s| s.parse::<u64>().ok()) {
                    if file_gen >= min_keep {
                        continue;
                    }
                }
            }
            let p = entry.path();
            if std::fs::symlink_metadata(&p).is_ok_and(|m| m.file_type().is_file()) {
                let _ = std::fs::remove_file(p);
            }
        }
    }

    fn parse_sibling_decks_pid(name: &str) -> Option<u32> {
        if let Some(rest) = name.strip_prefix("poly-decks-uid-") {
            // Format: poly-decks-uid-<uid>-<pid>
            let (_uid_str, pid_str) = rest.split_once('-')?;
            return pid_str.parse::<u32>().ok().filter(|&p| p > 0);
        }
        let rest = name.strip_prefix("poly-decks-")?;
        let pid_str = rest.split('-').next()?;
        pid_str.parse::<u32>().ok().filter(|&p| p > 0)
    }

    fn is_process_alive(pid: u32) -> bool {
        if pid == 0 {
            return false;
        }
        if pid == std::process::id() {
            return true;
        }
        #[cfg(windows)]
        {
            const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
            const STILL_ACTIVE: u32 = 259;
            const ERROR_ACCESS_DENIED: i32 = 5;
            extern "system" {
                fn OpenProcess(
                    dwDesiredAccess: u32,
                    bInheritHandle: i32,
                    dwProcessId: u32,
                ) -> *mut std::ffi::c_void;
                fn GetExitCodeProcess(
                    hProcess: *mut std::ffi::c_void,
                    lpExitCode: *mut u32,
                ) -> i32;
                fn CloseHandle(hObject: *mut std::ffi::c_void) -> i32;
            }
            let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
            if handle.is_null() {
                let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
                // Access denied means the PID exists under another privilege/user: treat as alive.
                return err == ERROR_ACCESS_DENIED;
            }
            let mut code: u32 = 0;
            let ok = unsafe { GetExitCodeProcess(handle, &mut code) };
            unsafe {
                CloseHandle(handle);
            }
            ok != 0 && code == STILL_ACTIVE
        }
        #[cfg(target_os = "linux")]
        {
            if Path::new("/proc").is_dir() {
                return Path::new(&format!("/proc/{pid}")).exists();
            }
            true
        }
        #[cfg(not(any(windows, target_os = "linux")))]
        {
            let _ = pid;
            true
        }
    }

    fn is_reparse_or_symlink(meta: &std::fs::Metadata) -> bool {
        if meta.file_type().is_symlink() {
            return true;
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
            if (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
                return true;
            }
        }
        false
    }

    fn cleanup_dead_sibling_decks_dirs(current_dir: &Path) {
        let Some(parent) = current_dir.parent() else {
            return;
        };
        let Ok(entries) = std::fs::read_dir(parent) else {
            return;
        };
        let my_pid = std::process::id();
        for entry in entries.flatten() {
            let path = entry.path();
            if path == current_dir {
                continue;
            }
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            let Some(pid) = parse_sibling_decks_pid(name_str) else {
                continue;
            };
            if pid == my_pid || is_process_alive(pid) {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if !meta.is_dir() || is_reparse_or_symlink(&meta) {
                continue;
            }
            #[cfg(target_os = "linux")]
            {
                use std::os::unix::fs::MetadataExt;
                if let Some(euid) = current_euid() {
                    if meta.uid() != euid {
                        continue;
                    }
                }
            }
            let _ = std::fs::remove_dir_all(&path);
        }
    }

    fn cleanup_all_stale_temp_files() {
        let dir = temp_decks_dir();
        cleanup_dead_sibling_decks_dirs(&dir);
        cleanup_deck_files(&dir, 0, None);
        cleanup_deck_files(&dir, 1, None);
    }

    fn apply_eq(eng: &mut RodioAudioEngine, eq: [f32; 3]) {
        eng.set_eq(&[
            EqBand {
                frequency_hz: BASS_HZ,
                gain_db: eq[0],
                q: None,
            },
            EqBand {
                frequency_hz: MID_HZ,
                gain_db: eq[1],
                q: None,
            },
            EqBand {
                frequency_hz: TREBLE_HZ,
                gain_db: eq[2],
                q: None,
            },
        ]);
    }

    fn apply_deck_params(eng: &mut RodioAudioEngine, params: DeckParams) {
        eng.set_volume(params.volume);
        eng.set_playback_rate(params.speed, true);
        apply_eq(eng, params.eq);
    }

    fn read_deck_params(deck: usize) -> DeckParams {
        *DECK_PARAMS[deck].lock().unwrap_or_else(|p| p.into_inner())
    }

    fn ensure_engine<'a>(
        engines: &'a mut [Option<RodioAudioEngine>; 2],
        deck: usize,
        selected_device: Option<&str>,
        default_tracker: &mut DefaultOutputTracker,
    ) -> anyhow::Result<&'a mut RodioAudioEngine> {
        if engines[deck].is_none() {
            let mut eng = RodioAudioEngine::new().map_err(|e| anyhow::anyhow!("{e}"))?;
            if let Some(dev) = selected_device {
                let _ = eng.set_output_device(dev);
            } else {
                default_tracker.record_opened(RodioAudioEngine::default_output_device_name());
            }
            engines[deck] = Some(eng);
        }
        Ok(engines[deck].as_mut().expect("engine initialized"))
    }

    /// Reopens every active/initialized deck on the current OS default output device,
    /// keeping loaded track, position, volume/speed/EQ, and play/pause state intact.
    fn reopen_decks_on_default_device(
        engines: &mut [Option<RodioAudioEngine>; 2],
        rts: &mut [DeckRuntime; 2],
        states: &Arc<[Mutex<WinDeckState>; 2]>,
    ) -> anyhow::Result<()> {
        let mut first_err: Option<anyhow::Error> = None;
        for d in 0..2 {
            if engines[d].is_none() && !rts[d].loaded {
                continue;
            }
            let was_playing =
                rts[d].loaded && !rts[d].user_paused && !rts[d].completed_fired && !rts[d].sink_drained;
            if let Some(eng) = engines[d].as_mut() {
                if rts[d].loaded && was_playing {
                    let live_pos = eng.state().position_sec;
                    rts[d].track_pos_sec = if rts[d].duration_sec > 0.0 {
                        live_pos.clamp(0.0, rts[d].duration_sec)
                    } else {
                        live_pos.max(0.0)
                    };
                }
                if eng.reopen_default_output_device().is_ok() {
                    if rts[d].loaded {
                        if was_playing && !eng.state().is_playing {
                            let _ = eng.play();
                        } else if !was_playing {
                            eng.pause();
                        }
                        rts[d].was_playing = eng.state().is_playing;
                        if DECK_GEN[d].load(Ordering::SeqCst) == rts[d].loaded_gen {
                            let mut st = states[d].lock().unwrap_or_else(|p| p.into_inner());
                            st.playing = if rts[d].completed_fired {
                                false
                            } else {
                                eng.state().is_playing
                            };
                            st.position_sec = rts[d].track_pos_sec;
                        }
                    }
                    continue;
                }
            }
            // Fallback: rebuild engine cleanly if in-place stream adoption failed.
            // Errors are handled per-deck so a failure on deck 0 never prevents deck 1
            // from reopening or leaves `states[d]` out of sync.
            if let Some(mut old) = engines[d].take() {
                old.pause();
                drop(old);
            }
            let rebuild_res: anyhow::Result<RodioAudioEngine> = (|| {
                let mut fresh = RodioAudioEngine::new().map_err(|e| anyhow::anyhow!("{e}"))?;
                if rts[d].loaded {
                    let pos = rts[d].track_pos_sec;
                    reload_engine_for_deck(&mut fresh, &mut rts[d], d, pos)?;
                    if was_playing {
                        rts[d].user_paused = false;
                        fresh.play().map_err(|e| anyhow::anyhow!("{e}"))?;
                        rts[d].was_playing = fresh.state().is_playing;
                    } else {
                        rts[d].was_playing = false;
                    }
                }
                Ok(fresh)
            })();
            match rebuild_res {
                Ok(fresh) => {
                    if rts[d].loaded && DECK_GEN[d].load(Ordering::SeqCst) == rts[d].loaded_gen {
                        let mut st = states[d].lock().unwrap_or_else(|p| p.into_inner());
                        st.playing = if rts[d].completed_fired {
                            false
                        } else {
                            fresh.state().is_playing
                        };
                        st.position_sec = rts[d].track_pos_sec;
                        st.error = None;
                    }
                    engines[d] = Some(fresh);
                }
                Err(e) => {
                    rts[d].was_playing = false;
                    rts[d].sink_drained = true;
                    if rts[d].loaded && DECK_GEN[d].load(Ordering::SeqCst) == rts[d].loaded_gen {
                        let mut st = states[d].lock().unwrap_or_else(|p| p.into_inner());
                        st.playing = false;
                    }
                    first_err.get_or_insert(e);
                }
            }
        }
        if let Some(err) = first_err {
            return Err(err);
        }
        Ok(())
    }

    fn sync_default_output_if_changed(
        engines: &mut [Option<RodioAudioEngine>; 2],
        rts: &mut [DeckRuntime; 2],
        selected_device: &Option<String>,
        default_tracker: &mut DefaultOutputTracker,
        states: &Arc<[Mutex<WinDeckState>; 2]>,
    ) {
        if selected_device.is_some() || engines.iter().all(Option::is_none) {
            return;
        }
        let current_default = RodioAudioEngine::default_output_device_name();
        if !default_tracker.needs_reopen(selected_device.as_deref(), current_default.as_deref()) {
            return;
        }
        if reopen_decks_on_default_device(engines, rts, states).is_ok() {
            default_tracker.record_opened(current_default);
        }
    }

    fn reload_engine_for_deck(
        eng: &mut RodioAudioEngine,
        rt: &mut DeckRuntime,
        deck: usize,
        seek_pos_sec: f64,
    ) -> anyhow::Result<()> {
        let path = rt
            .loaded_path
            .clone()
            .ok_or_else(|| anyhow::anyhow!("no track loaded"))?;
        let params = read_deck_params(deck);
        eng.load(&path, &rt.track_id)
            .map_err(|e| anyhow::anyhow!("{e}"))?;
        apply_deck_params(eng, params);

        let clamped = clamp_seek_target(seek_pos_sec, rt.duration_sec);
        if clamped > 0.05 {
            eng.seek(clamped);
        }
        eng.pause();
        rt.sink_drained = false;
        rt.track_pos_sec = if clamped > 0.05 {
            let p = eng.state().position_sec;
            if rt.duration_sec > 0.0 {
                p.clamp(0.0, rt.duration_sec)
            } else {
                p.max(0.0)
            }
        } else {
            clamped
        };
        Ok(())
    }

    fn tick_decks(
        engines: &mut [Option<RodioAudioEngine>; 2],
        rts: &mut [DeckRuntime; 2],
        states: &Arc<[Mutex<WinDeckState>; 2]>,
    ) {
        for d in 0..2 {
            let rt = &mut rts[d];
            if !rt.loaded {
                continue;
            }
            let Some(eng) = engines[d].as_mut() else {
                continue;
            };
            eng.tick();
            let eng_state = eng.state();

            if eng_state.is_playing {
                rt.was_playing = true;
                rt.sink_drained = false;
                rt.track_pos_sec = if rt.duration_sec > 0.0 {
                    eng_state.position_sec.clamp(0.0, rt.duration_sec)
                } else {
                    eng_state.position_sec.max(0.0)
                };
            } else if !rt.user_paused {
                rt.sink_drained = true;
            }

            let sink_drained_now = rt.was_playing && !eng_state.is_playing;
            let mut resumed_from_seek_guard = false;
            if !rt.completed_fired && !rt.user_paused && sink_drained_now {
                if let Some((seek_inst, seek_target)) = rt.last_seek_at.take() {
                    if seek_inst.elapsed() < Duration::from_millis(650) && seek_target > 1.5 {
                        let backoff = (seek_target - 3.0).max(0.0);
                        if reload_engine_for_deck(eng, rt, d, backoff).is_ok()
                            && eng.play().is_ok()
                        {
                            rt.user_paused = false;
                            rt.completed_fired = false;
                            rt.sink_drained = false;
                            rt.was_playing = eng.state().is_playing;
                            resumed_from_seek_guard = true;
                        }
                    }
                }
                if !resumed_from_seek_guard {
                    rt.completed_fired = true;
                    rt.was_playing = false;
                    if rt.duration_sec > 0.0 {
                        rt.track_pos_sec = rt.duration_sec;
                    }
                }
            }

            let effective_state = if resumed_from_seek_guard {
                eng.state()
            } else {
                eng_state
            };

            if DECK_GEN[d].load(Ordering::SeqCst) == rt.loaded_gen {
                let mut st = states[d].lock().unwrap_or_else(|p| p.into_inner());
                st.loading = false;
                st.completed = rt.completed_fired;
                st.playing = if rt.completed_fired {
                    false
                } else {
                    effective_state.is_playing
                };
                st.position_sec = rt.track_pos_sec;
                st.duration_sec = rt.duration_sec;
            }
        }
    }

    fn handle_cmd(
        cmd: AudioCmd,
        engines: &mut [Option<RodioAudioEngine>; 2],
        rts: &mut [DeckRuntime; 2],
        selected_device: &mut Option<String>,
        default_tracker: &mut DefaultOutputTracker,
        states: &Arc<[Mutex<WinDeckState>; 2]>,
    ) {
        match cmd {
            AudioCmd::PrepareLoad { deck, gen, reply } => {
                if DECK_GEN[deck].load(Ordering::SeqCst) == gen {
                    if let Some(eng) = engines[deck].as_mut() {
                        eng.pause();
                    }
                    rts[deck] = DeckRuntime::default();
                }
                let _ = reply.send(());
            }
            AudioCmd::Load {
                deck,
                gen,
                path,
                is_temp,
                initial_pos,
                duration_sec,
                reply,
            } => {
                if DECK_GEN[deck].load(Ordering::SeqCst) != gen {
                    if is_temp {
                        let _ = std::fs::remove_file(&path);
                    }
                    let _ = reply.send(Err(anyhow::anyhow!("load superseded")));
                    return;
                }

                let res = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(
                    || -> anyhow::Result<f64> {
                        sync_default_output_if_changed(
                            engines,
                            rts,
                            selected_device,
                            default_tracker,
                            states,
                        );
                        let eng = ensure_engine(
                            engines,
                            deck,
                            selected_device.as_deref(),
                            default_tracker,
                        )?;
                        let track_id = format!("deck-{deck}-{gen}");
                        eng.load(&path, &track_id)
                            .map_err(|e| anyhow::anyhow!("{e}"))?;
                        // Old sink was dropped inside `eng.load`, releasing its file handle.
                        cleanup_deck_files(&temp_decks_dir(), deck, is_temp.then_some(gen));

                        let params = read_deck_params(deck);
                        apply_deck_params(eng, params);

                        let clean_init = if initial_pos.is_finite() {
                            initial_pos.clamp(0.0, MAX_SEEK_SEC)
                        } else {
                            0.0
                        };
                        let clamped_init = if duration_sec.is_finite() && duration_sec > 0.0 {
                            clean_init.clamp(0.0, (duration_sec - 0.1).max(0.0))
                        } else {
                            clean_init
                        };
                        if clamped_init > 0.05 {
                            eng.seek(clamped_init);
                        }
                        eng.pause();

                        rts[deck] = DeckRuntime {
                            loaded: true,
                            loaded_gen: gen,
                            loaded_path: Some(path.clone()),
                            track_id,
                            user_paused: true,
                            was_playing: false,
                            sink_drained: false,
                            completed_fired: false,
                            duration_sec,
                            track_pos_sec: clamped_init,
                            last_seek_at: None,
                        };

                        {
                            let mut st = states[deck].lock().unwrap_or_else(|p| p.into_inner());
                            if DECK_GEN[deck].load(Ordering::SeqCst) == gen {
                                st.loading = false;
                                st.playing = false;
                                st.completed = false;
                                st.position_sec = clamped_init;
                                st.duration_sec = duration_sec;
                                st.error = None;
                            }
                        }

                        Ok(duration_sec)
                    },
                )) {
                    Ok(r) => r,
                    Err(_) => {
                        engines[deck] = None;
                        rts[deck] = DeckRuntime::default();
                        Err(anyhow::anyhow!(
                            "декодер не смог открыть аудиопоток (внутренняя ошибка)"
                        ))
                    }
                };

                if let Err(err) = &res {
                    if is_temp {
                        let _ = std::fs::remove_file(&path);
                    }
                    let mut st = states[deck].lock().unwrap_or_else(|p| p.into_inner());
                    if DECK_GEN[deck].load(Ordering::SeqCst) == gen {
                        st.loading = false;
                        st.playing = false;
                        st.completed = false;
                        st.error = Some(crate::api::core::redact_proxy_token(&err.to_string()));
                    }
                }
                let _ = reply.send(res);
            }
            AudioCmd::Play { deck, reply } => {
                let res = (|| -> anyhow::Result<()> {
                    sync_default_output_if_changed(
                        engines,
                        rts,
                        selected_device,
                        default_tracker,
                        states,
                    );
                    let rt = &mut rts[deck];
                    if !rt.loaded {
                        anyhow::bail!("no track loaded");
                    }
                    let eng = engines[deck]
                        .as_mut()
                        .ok_or_else(|| anyhow::anyhow!("no track loaded"))?;

                    let eng_playing = eng.state().is_playing;
                    if rt.completed_fired && !eng_playing {
                        reload_engine_for_deck(eng, rt, deck, 0.0)?;
                    } else if rt.sink_drained && !eng_playing {
                        let pos = rt.track_pos_sec;
                        reload_engine_for_deck(eng, rt, deck, pos)?;
                    }

                    rt.completed_fired = false;
                    rt.user_paused = false;
                    rt.sink_drained = false;
                    eng.play().map_err(|e| anyhow::anyhow!("{e}"))?;
                    rt.was_playing = eng.state().is_playing;

                    let mut st = states[deck].lock().unwrap_or_else(|p| p.into_inner());
                    if DECK_GEN[deck].load(Ordering::SeqCst) == rt.loaded_gen {
                        st.loading = false;
                        st.completed = false;
                        st.playing = true;
                        st.position_sec = rt.track_pos_sec;
                        st.error = None;
                    }
                    Ok(())
                })();
                let _ = reply.send(res);
            }
            AudioCmd::Pause { deck, reply } => {
                let rt = &mut rts[deck];
                rt.user_paused = true;
                if let Some(eng) = engines[deck].as_mut() {
                    let was_playing = eng.state().is_playing;
                    eng.pause();
                    if rt.loaded && !rt.completed_fired && was_playing {
                        let pos = eng.state().position_sec;
                        rt.track_pos_sec = if rt.duration_sec > 0.0 {
                            pos.clamp(0.0, rt.duration_sec)
                        } else {
                            pos.max(0.0)
                        };
                    }
                }
                {
                    let mut st = states[deck].lock().unwrap_or_else(|p| p.into_inner());
                    if DECK_GEN[deck].load(Ordering::SeqCst) == rt.loaded_gen {
                        st.playing = false;
                        if rt.loaded {
                            st.position_sec = rt.track_pos_sec;
                        }
                    }
                }
                let _ = reply.send(Ok(()));
            }
            AudioCmd::Stop { deck, gen, reply } => {
                if DECK_GEN[deck].load(Ordering::SeqCst) == gen {
                    if let Some(mut eng) = engines[deck].take() {
                        eng.pause();
                        drop(eng);
                    }
                    rts[deck] = DeckRuntime::default();
                    cleanup_deck_files(&temp_decks_dir(), deck, None);
                    let mut st = states[deck].lock().unwrap_or_else(|p| p.into_inner());
                    if DECK_GEN[deck].load(Ordering::SeqCst) == gen {
                        *st = WinDeckState::default();
                    }
                }
                let _ = reply.send(Ok(()));
            }
            AudioCmd::Seek {
                deck,
                position_sec,
                reply,
            } => {
                let res = (|| -> anyhow::Result<()> {
                    sync_default_output_if_changed(
                        engines,
                        rts,
                        selected_device,
                        default_tracker,
                        states,
                    );
                    let rt = &mut rts[deck];
                    if !rt.loaded {
                        return Ok(());
                    }
                    let Some(eng) = engines[deck].as_mut() else {
                        return Ok(());
                    };
                    let clamped = clamp_seek_target(position_sec, rt.duration_sec);
                    rt.last_seek_at = if clamped > 0.5 {
                        Some((Instant::now(), clamped))
                    } else {
                        None
                    };

                    let eng_playing = eng.state().is_playing;
                    if rt.sink_drained || (rt.completed_fired && !eng_playing) {
                        let keep_paused = rt.user_paused || rt.completed_fired;
                        reload_engine_for_deck(eng, rt, deck, clamped)?;
                        rt.user_paused = keep_paused;
                        if !keep_paused {
                            eng.play().map_err(|e| anyhow::anyhow!("{e}"))?;
                        }
                    } else {
                        eng.seek(clamped);
                        let post_pos = eng.state().position_sec;
                        rt.track_pos_sec = if rt.duration_sec > 0.0 {
                            post_pos.clamp(0.0, rt.duration_sec)
                        } else {
                            post_pos.max(0.0)
                        };
                    }

                    rt.completed_fired = false;
                    rt.was_playing = eng.state().is_playing;

                    let mut st = states[deck].lock().unwrap_or_else(|p| p.into_inner());
                    if DECK_GEN[deck].load(Ordering::SeqCst) == rt.loaded_gen {
                        st.completed = false;
                        st.position_sec = rt.track_pos_sec;
                        st.playing = eng.state().is_playing;
                    }
                    Ok(())
                })();
                let _ = reply.send(res);
            }
            AudioCmd::SetVolume { deck, reply } => {
                if let Some(eng) = engines[deck].as_mut() {
                    let volume = read_deck_params(deck).volume;
                    eng.set_volume(volume);
                }
                let _ = reply.send(Ok(()));
            }
            AudioCmd::SetSpeed { deck, reply } => {
                if let Some(eng) = engines[deck].as_mut() {
                    let speed = read_deck_params(deck).speed;
                    eng.set_playback_rate(speed, true);
                }
                let _ = reply.send(Ok(()));
            }
            AudioCmd::SetEq { deck, reply } => {
                if let Some(eng) = engines[deck].as_mut() {
                    let eq = read_deck_params(deck).eq;
                    apply_eq(eng, eq);
                }
                let _ = reply.send(Ok(()));
            }
            AudioCmd::ListDevices { reply } => {
                let _ = reply.send(RodioAudioEngine::list_output_devices());
            }
            AudioCmd::SetDevice { name, reply } => {
                let res = (|| -> anyhow::Result<()> {
                    match name.as_deref() {
                        Some(dev_name) => {
                            if engines[0].is_none() && engines[1].is_none() {
                                let mut probe =
                                    RodioAudioEngine::new().map_err(|e| anyhow::anyhow!("{e}"))?;
                                probe
                                    .set_output_device(dev_name)
                                    .map_err(|e| anyhow::anyhow!("{e}"))?;
                                engines[0] = Some(probe);
                            } else {
                                for d in 0..2 {
                                    if let Some(eng) = engines[d].as_mut() {
                                        eng.set_output_device(dev_name)
                                            .map_err(|e| anyhow::anyhow!("{e}"))?;
                                    }
                                }
                            }
                            *selected_device = Some(dev_name.to_string());
                            default_tracker.clear_dirty();
                        }
                        None => {
                            *selected_device = None;
                            reopen_decks_on_default_device(engines, rts, states)?;
                            default_tracker
                                .record_opened(RodioAudioEngine::default_output_device_name());
                        }
                    }
                    Ok(())
                })();
                let _ = reply.send(res);
            }
        }
    }

    fn worker_tx() -> &'static mpsc::Sender<AudioCmd> {
        WORKER_TX.get_or_init(|| {
            cleanup_all_stale_temp_files();
            let (tx, rx) = mpsc::channel::<AudioCmd>();
            let states = Arc::clone(&*DECK_STATES);
            let _ = std::thread::Builder::new()
                .name("poly-win-audio".into())
                .spawn(move || {
                    let mut engines: [Option<RodioAudioEngine>; 2] = [None, None];
                    let mut rts: [DeckRuntime; 2] =
                        [DeckRuntime::default(), DeckRuntime::default()];
                    let mut selected_device: Option<String> = None;
                    let mut default_tracker = DefaultOutputTracker::default();
                    let mut last_tick = Instant::now();
                    let mut last_default_check = Instant::now();

                    loop {
                        let any_active = rts
                            .iter()
                            .any(|r| r.loaded && !r.user_paused && !r.completed_fired);
                        if !any_active {
                            match rx.recv() {
                                Ok(cmd) => {
                                    last_tick = Instant::now();
                                    if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                                        handle_cmd(
                                            cmd,
                                            &mut engines,
                                            &mut rts,
                                            &mut selected_device,
                                            &mut default_tracker,
                                            &states,
                                        );
                                    }))
                                    .is_err()
                                    {
                                        eprintln!("win_audio: recovered from panic in audio command");
                                    }
                                    while last_tick.elapsed() < TICK_INTERVAL {
                                        match rx.try_recv() {
                                            Ok(next_cmd) => {
                                                if std::panic::catch_unwind(
                                                    std::panic::AssertUnwindSafe(|| {
                                                        handle_cmd(
                                                            next_cmd,
                                                            &mut engines,
                                                            &mut rts,
                                                            &mut selected_device,
                                                            &mut default_tracker,
                                                            &states,
                                                        );
                                                    }),
                                                )
                                                .is_err()
                                                {
                                                    eprintln!(
                                                        "win_audio: recovered from panic in queued audio command"
                                                    );
                                                }
                                            }
                                            Err(_) => break,
                                        }
                                    }
                                }
                                Err(_) => break,
                            }
                            continue;
                        }

                        let wait = TICK_INTERVAL.saturating_sub(last_tick.elapsed());
                        match rx.recv_timeout(wait) {
                            Ok(cmd) => {
                                if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                                    handle_cmd(
                                        cmd,
                                        &mut engines,
                                        &mut rts,
                                        &mut selected_device,
                                        &mut default_tracker,
                                        &states,
                                    );
                                }))
                                .is_err()
                                {
                                    eprintln!("win_audio: recovered from panic in active audio command");
                                }
                                while last_tick.elapsed() < TICK_INTERVAL {
                                    match rx.try_recv() {
                                        Ok(next_cmd) => {
                                            if std::panic::catch_unwind(
                                                std::panic::AssertUnwindSafe(|| {
                                                    handle_cmd(
                                                        next_cmd,
                                                        &mut engines,
                                                        &mut rts,
                                                        &mut selected_device,
                                                        &mut default_tracker,
                                                        &states,
                                                    );
                                                }),
                                            )
                                            .is_err()
                                            {
                                                eprintln!(
                                                    "win_audio: recovered from panic in queued active audio command"
                                                );
                                            }
                                        }
                                        Err(_) => break,
                                    }
                                }
                            }
                            Err(mpsc::RecvTimeoutError::Timeout) => {}
                            Err(mpsc::RecvTimeoutError::Disconnected) => break,
                        }
                        if last_tick.elapsed() >= TICK_INTERVAL {
                            if last_default_check.elapsed() >= DEFAULT_DEVICE_CHECK_INTERVAL {
                                if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                                    sync_default_output_if_changed(
                                        &mut engines,
                                        &mut rts,
                                        &selected_device,
                                        &mut default_tracker,
                                        &states,
                                    );
                                }))
                                .is_err()
                                {
                                    eprintln!(
                                        "win_audio: recovered from panic checking default output device"
                                    );
                                }
                                last_default_check = Instant::now();
                            }
                            if rts
                                .iter()
                                .any(|r| r.loaded && !r.user_paused && !r.completed_fired)
                            {
                                if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                                    tick_decks(&mut engines, &mut rts, &states);
                                }))
                                .is_err()
                                {
                                    eprintln!("win_audio: recovered from panic in tick_decks");
                                }
                            }
                            last_tick = Instant::now();
                        }
                    }
                });
            tx
        })
    }

    fn call_worker<T>(build: impl FnOnce(mpsc::SyncSender<T>) -> AudioCmd) -> anyhow::Result<T> {
        let (reply_tx, reply_rx) = mpsc::sync_channel::<T>(1);
        worker_tx()
            .send(build(reply_tx))
            .map_err(|_| anyhow::anyhow!("audio worker stopped"))?;
        reply_rx
            .recv()
            .map_err(|_| anyhow::anyhow!("audio worker dropped reply"))
    }

    pub(crate) fn detect_ext(head: &[u8], content_type: &str) -> &'static str {
        let ct = content_type.split(';').next().unwrap_or("").trim();
        if head.len() >= 8 && &head[4..8] == b"ftyp" {
            return "m4a";
        }
        if head.starts_with(b"fLaC") {
            return "flac";
        }
        if head.starts_with(b"OggS") {
            return "ogg";
        }
        if head.len() >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"WAVE" {
            return "wav";
        }
        if head.starts_with(&[0x1a, 0x45, 0xdf, 0xa3]) {
            return "webm";
        }
        // ADTS AAC syncword: 0xFFF with MPEG layer == 00.
        if head.len() >= 2 && head[0] == 0xff && (head[1] & 0xf6) == 0xf0 {
            return "aac";
        }
        if head.starts_with(b"ID3") && !ct.contains("aac") {
            return "mp3";
        }
        if head.len() >= 2 && head[0] == 0xff && (head[1] & 0xe0) == 0xe0 && (head[1] & 0x06) != 0 {
            return "mp3";
        }
        if ct.contains("aac") {
            "aac"
        } else if ct.contains("mpeg") || ct.contains("mp3") {
            "mp3"
        } else if ct.contains("flac") {
            "flac"
        } else if ct.contains("ogg") || ct.contains("vorbis") {
            "ogg"
        } else if ct.contains("wav") {
            "wav"
        } else if ct.contains("webm") {
            "webm"
        } else {
            "m4a"
        }
    }

    fn hex_val(b: u8) -> Option<u8> {
        match b {
            b'0'..=b'9' => Some(b - b'0'),
            b'a'..=b'f' => Some(b - b'a' + 10),
            b'A'..=b'F' => Some(b - b'A' + 10),
            _ => None,
        }
    }

    pub(crate) fn percent_decode(s: &str) -> String {
        let bytes = s.as_bytes();
        let mut out = Vec::with_capacity(bytes.len());
        let mut i = 0;
        while i < bytes.len() {
            if bytes[i] == b'%' && i + 2 < bytes.len() {
                if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                    out.push((hi << 4) | lo);
                    i += 3;
                    continue;
                }
            }
            out.push(bytes[i]);
            i += 1;
        }
        String::from_utf8_lossy(&out).into_owned()
    }

    fn strip_prefix_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
        let head = s.get(..prefix.len())?;
        head.eq_ignore_ascii_case(prefix).then(|| &s[prefix.len()..])
    }

    fn is_windows_drive_path(s: &str) -> bool {
        if !cfg!(windows) {
            return false;
        }
        let b = s.as_bytes();
        b.len() >= 3
            && b[0].is_ascii_alphabetic()
            && b[1] == b':'
            && matches!(b[2], b'/' | b'\\')
    }

    fn is_windows_reserved_device_segment(seg: &str) -> bool {
        let trimmed = seg.trim_end_matches([' ', '.']);
        let stem = trimmed.split('.').next().unwrap_or(trimmed);
        let upper = stem.to_ascii_uppercase();
        matches!(
            upper.as_str(),
            "CON"
                | "PRN"
                | "AUX"
                | "NUL"
                | "COM1"
                | "COM2"
                | "COM3"
                | "COM4"
                | "COM5"
                | "COM6"
                | "COM7"
                | "COM8"
                | "COM9"
                | "LPT1"
                | "LPT2"
                | "LPT3"
                | "LPT4"
                | "LPT5"
                | "LPT6"
                | "LPT7"
                | "LPT8"
                | "LPT9"
        )
    }

    pub(crate) fn is_unsafe_local_audio_path(p: &str) -> bool {
        if crate::api::core::is_unsafe_local_path(p) {
            return true;
        }
        let norm = p.replace('\\', "/");
        if norm.starts_with("//")
            || norm.starts_with("/./")
            || norm.starts_with("/?/")
            || norm.starts_with("/??/")
        {
            return true;
        }
        #[cfg(windows)]
        {
            for seg in norm.split('/') {
                if !seg.is_empty() && is_windows_reserved_device_segment(seg) {
                    return true;
                }
            }
        }
        false
    }

    pub(crate) fn file_uri_to_path(uri: &str) -> String {
        if let Some(rest) = strip_prefix_ci(uri, "file://localhost/")
            .or_else(|| strip_prefix_ci(uri, "file:///"))
        {
            let decoded = percent_decode(rest);
            let trimmed = decoded.trim_start_matches('/');
            if is_windows_drive_path(trimmed) {
                return trimmed.to_string();
            }
            return format!("/{trimmed}");
        }
        if let Some(rest) = strip_prefix_ci(uri, "file://") {
            let decoded = percent_decode(rest);
            // Allow `file://C:/...` legacy Windows form ONLY; reject any non-localhost
            // authority (e.g. `file://host/share/x`, `file://./CON`, `file://?/...`) so
            // SMB/UNC Net-NTLMv2 leaks and Windows device namespace access are impossible.
            if is_windows_drive_path(&decoded) {
                return decoded;
            }
            return String::new();
        }
        if let Some(rest) = strip_prefix_ci(uri, "file:/") {
            let decoded = percent_decode(rest);
            let trimmed = decoded.trim_start_matches('/');
            if is_windows_drive_path(trimmed) {
                return trimmed.to_string();
            }
            return format!("/{trimmed}");
        }
        uri.to_string()
    }

    struct PartGuard(Option<PathBuf>);
    impl Drop for PartGuard {
        fn drop(&mut self) {
            if let Some(p) = self.0.take() {
                let _ = std::fs::remove_file(p);
            }
        }
    }

    async fn read_error_body_snippet(resp: reqwest::Response, max_bytes: usize) -> String {
        let mut out = Vec::with_capacity(max_bytes.min(512));
        let mut stream = resp.bytes_stream();
        let _ = tokio::time::timeout(Duration::from_secs(2), async {
            while let Some(item) = stream.next().await {
                let Ok(chunk) = item else { break };
                let rem = max_bytes.saturating_sub(out.len());
                if rem == 0 {
                    break;
                }
                let take = rem.min(chunk.len());
                out.extend_from_slice(&chunk[..take]);
                if out.len() >= max_bytes {
                    break;
                }
            }
        })
        .await;
        String::from_utf8_lossy(&out)
            .replace(['\r', '\n', '\t'], " ")
            .trim()
            .to_string()
    }

    fn format_download_http_error(
        is_local: bool,
        status: reqwest::StatusCode,
        x_poly_code: Option<&str>,
        body_snippet: &str,
    ) -> String {
        let sc = status.as_u16();
        let body = body_snippet.trim();
        if let Some(code) = x_poly_code.map(str::trim).filter(|c| !c.is_empty()) {
            let prefix = format!("[poly:{code}]");
            let detail = body
                .strip_prefix(&prefix)
                .map(str::trim)
                .unwrap_or(body);
            if detail.is_empty() {
                return format!("[poly:{code}] HTTP {status}");
            }
            return format!("[poly:{code}] HTTP {status}: {detail}");
        }
        if is_local && (sc == 407 || sc == 502) {
            return format!(
                "[poly:proxy_error] HTTP {sc}: системный прокси перехватил локальное соединение"
            );
        }
        if body.is_empty() {
            format!("HTTP {status}")
        } else {
            format!("HTTP {status}: {body}")
        }
    }

    fn parse_content_range_hdr(val: &str) -> Option<(u64, u64, u64)> {
        let rest = val.trim().strip_prefix("bytes ")?.trim();
        let (span, total_str) = rest.split_once('/')?;
        let total = total_str.trim().parse::<u64>().ok()?;
        let (s_str, e_str) = span.split_once('-')?;
        let s = s_str.trim().parse::<u64>().ok()?;
        let e = e_str.trim().parse::<u64>().ok()?;
        (s <= e && e < total).then_some((s, e, total))
    }

    struct ProgressResetGuard(usize);
    impl Drop for ProgressResetGuard {
        fn drop(&mut self) {
            DECK_DOWNLOAD_PROGRESS[self.0].active.store(false, Ordering::Release);
        }
    }

    async fn download_to_temp(
        url: &str,
        deck: usize,
        gen: u64,
        dir: &Path,
    ) -> anyhow::Result<PathBuf> {
        const MAX_RETRIES: u32 = 4;
        const BACKOFF_MS: [u64; 4] = [200, 500, 1000, 2000];

        if DECK_GEN[deck].load(Ordering::SeqCst) != gen {
            anyhow::bail!("load superseded");
        }
        ensure_private_decks_dir(dir)?;
        let is_own_proxy = crate::api::core::is_own_proxy_track_url(url);
        #[cfg(test)]
        let is_local = is_own_proxy || crate::api::core::is_loopback_url(url);
        #[cfg(not(test))]
        let is_local = is_own_proxy;
        let client = if is_local {
            crate::api::core::local_http().clone()
        } else {
            let parsed = reqwest::Url::parse(url)
                .map_err(|_| anyhow::anyhow!("invalid audio stream url"))?;
            anyhow::ensure!(
                crate::api::core::is_safe_redirect_url(&parsed),
                "blocked untrusted audio stream url"
            );
            crate::api::core::http()
        };

        let part_path = dir.join(format!("deck_{deck}_{gen}.part"));
        let _ = tokio::fs::remove_file(&part_path).await;
        let mut guard = PartGuard(Some(part_path.clone()));
        DECK_DOWNLOAD_PROGRESS[deck].reset(true);
        let _prog_guard = ProgressResetGuard(deck);

        let mut head = Vec::with_capacity(16);
        let mut content_type = String::new();
        let mut downloaded = 0u64;
        let mut expected_total: Option<u64> = None;
        let mut last_err: Option<anyhow::Error> = None;

        for attempt in 0..=MAX_RETRIES {
            if DECK_GEN[deck].load(Ordering::SeqCst) != gen {
                anyhow::bail!("load superseded");
            }
            if attempt > 0 {
                let base = BACKOFF_MS[((attempt - 1) as usize).min(BACKOFF_MS.len() - 1)];
                let jitter = rand::random::<u64>() % 120;
                tokio::time::sleep(Duration::from_millis(base + jitter)).await;
                if DECK_GEN[deck].load(Ordering::SeqCst) != gen {
                    anyhow::bail!("load superseded");
                }
            }

            let mut req = client.get(url);
            if downloaded > 0 {
                req = req.header(reqwest::header::RANGE, format!("bytes={downloaded}-"));
            }

            let resp = match tokio::time::timeout(Duration::from_secs(25), req.send()).await {
                Ok(Ok(r)) => r,
                Ok(Err(e)) => {
                    let chain =
                        crate::api::core::redact_proxy_token(&crate::api::core::format_err_chain(&e));
                    let low = chain.to_lowercase();
                    let err = if is_local && (low.contains("proxy") || low.contains("407")) {
                        anyhow::anyhow!("[poly:proxy_error] {chain}")
                    } else {
                        anyhow::anyhow!("{chain}")
                    };
                    if is_local && (low.contains("proxy") || low.contains("407")) {
                        return Err(err);
                    }
                    last_err = Some(err);
                    continue;
                }
                Err(_) => {
                    last_err = Some(anyhow::anyhow!("[poly:timeout] download timed out"));
                    continue;
                }
            };

            let status = resp.status();
            let sc = status.as_u16();
            if !status.is_success() {
                if sc == 416 && downloaded > 0 && expected_total.is_some_and(|exp| downloaded == exp)
                {
                    break;
                }
                let x_poly_code = resp
                    .headers()
                    .get("x-poly-error-code")
                    .and_then(|v| v.to_str().ok())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                let body_snippet = read_error_body_snippet(resp, 512).await;
                let msg = format_download_http_error(
                    is_local,
                    status,
                    x_poly_code.as_deref(),
                    &body_snippet,
                );
                let err = anyhow::anyhow!("{}", crate::api::core::redact_proxy_token(&msg));
                let is_retryable_status = if is_local && downloaded == 0 && x_poly_code.is_some() {
                    false
                } else {
                    matches!(sc, 408 | 429 | 500 | 503 | 504)
                        || (sc == 502 && (!is_local || x_poly_code.is_some()))
                };
                if is_retryable_status && attempt < MAX_RETRIES {
                    last_err = Some(err);
                    continue;
                }
                return Err(err);
            }

            if content_type.is_empty() {
                content_type = resp
                    .headers()
                    .get(reqwest::header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("")
                    .to_ascii_lowercase();
            }

            let parsed_cr = resp
                .headers()
                .get(reqwest::header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok())
                .and_then(parse_content_range_hdr);

            if downloaded > 0 {
                if sc == 206 {
                    let Some((cr_start, _, cr_total)) = parsed_cr else {
                        last_err = Some(anyhow::anyhow!("invalid 206 Content-Range on resume"));
                        continue;
                    };
                    if cr_start != downloaded {
                        last_err = Some(anyhow::anyhow!(
                            "Content-Range start mismatch on resume ({cr_start} != {downloaded})"
                        ));
                        continue;
                    }
                    if cr_total > MAX_TEMP_DOWNLOAD_BYTES {
                        anyhow::bail!("downloaded audio stream exceeds 256 MiB limit");
                    }
                    if let Some(prev) = expected_total {
                        if prev != cr_total {
                            // Upstream file changed: restart cleanly from byte 0 on next attempt.
                            downloaded = 0;
                            head.clear();
                            expected_total = None;
                            last_err = Some(anyhow::anyhow!("upstream length changed on resume"));
                            continue;
                        }
                    } else {
                        expected_total = Some(cr_total);
                    }
                } else if sc == 200 {
                    // Server ignored Range and restarted from byte 0: truncate `.part` cleanly.
                    if resp
                        .content_length()
                        .is_some_and(|n| n > MAX_TEMP_DOWNLOAD_BYTES)
                    {
                        anyhow::bail!("downloaded audio stream exceeds 256 MiB limit");
                    }
                    downloaded = 0;
                    head.clear();
                    expected_total = resp.content_length();
                } else {
                    last_err = Some(anyhow::anyhow!("unexpected HTTP {sc} during Range resume"));
                    continue;
                }
            } else {
                let total_from_resp = if sc == 206 {
                    parsed_cr.map(|(_, _, t)| t).or_else(|| resp.content_length())
                } else {
                    resp.content_length()
                };
                if total_from_resp.is_some_and(|n| n > MAX_TEMP_DOWNLOAD_BYTES) {
                    anyhow::bail!("downloaded audio stream exceeds 256 MiB limit");
                }
                expected_total = total_from_resp;
            }

            DECK_DOWNLOAD_PROGRESS[deck].update(downloaded, expected_total.unwrap_or(0));

            let mut file = if downloaded == 0 {
                tokio::fs::OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .open(&part_path)
                    .await?
            } else {
                let mut f = tokio::fs::OpenOptions::new()
                    .write(true)
                    .create(true)
                    .open(&part_path)
                    .await?;
                f.set_len(downloaded).await?;
                f.seek(std::io::SeekFrom::Start(downloaded)).await?;
                f
            };

            let mut stream = resp.bytes_stream();
            let mut stream_err: Option<anyhow::Error> = None;

            loop {
                match tokio::time::timeout(Duration::from_secs(25), stream.next()).await {
                    Ok(Some(Ok(chunk))) => {
                        if DECK_GEN[deck].load(Ordering::SeqCst) != gen {
                            drop(file);
                            anyhow::bail!("load superseded");
                        }
                        if chunk.is_empty() {
                            continue;
                        }
                        if downloaded.saturating_add(chunk.len() as u64) > MAX_TEMP_DOWNLOAD_BYTES {
                            drop(file);
                            anyhow::bail!("downloaded audio stream exceeds 256 MiB limit");
                        }
                        if head.len() < 16 {
                            let take = (16 - head.len()).min(chunk.len());
                            head.extend_from_slice(&chunk[..take]);
                        }
                        file.write_all(&chunk).await?;
                        downloaded = downloaded.saturating_add(chunk.len() as u64);
                        DECK_DOWNLOAD_PROGRESS[deck]
                            .update(downloaded, expected_total.unwrap_or(0));
                    }
                    Ok(Some(Err(e))) => {
                        stream_err = Some(anyhow::anyhow!(
                            "{}",
                            crate::api::core::redact_proxy_token(
                                &crate::api::core::format_err_chain(&e)
                            )
                        ));
                        break;
                    }
                    Ok(None) => break,
                    Err(_) => {
                        stream_err = Some(anyhow::anyhow!("[poly:timeout] stream chunk timed out"));
                        break;
                    }
                }
            }

            file.flush().await?;
            drop(file);

            if DECK_GEN[deck].load(Ordering::SeqCst) != gen {
                anyhow::bail!("load superseded");
            }

            if let Some(err) = stream_err {
                last_err = Some(err);
                continue;
            }

            // Strictly validate Content-Length when known so truncated responses are NEVER accepted!
            if let Some(exp) = expected_total {
                if downloaded < exp {
                    last_err = Some(anyhow::anyhow!(
                        "downloaded audio stream truncated ({downloaded}/{exp} bytes)"
                    ));
                    continue;
                }
                if downloaded > exp {
                    anyhow::bail!(
                        "downloaded audio stream exceeded Content-Length ({downloaded}/{exp} bytes)"
                    );
                }
            }

            if downloaded == 0 {
                last_err = Some(anyhow::anyhow!("downloaded audio stream was empty"));
                continue;
            }

            let ext = detect_ext(&head, &content_type);
            let final_path = dir.join(format!("deck_{deck}_{gen}.{ext}"));
            tokio::fs::rename(&part_path, &final_path).await?;
            guard.0 = None;
            return Ok(final_path);
        }

        Err(last_err.unwrap_or_else(|| anyhow::anyhow!("audio download failed")))
    }

    fn probe_duration_sec(path: &Path) -> f64 {
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            use lofty::config::ParseOptions;
            use lofty::file::AudioFile;
            use lofty::probe::Probe;

            if polyhrome_audio::is_adts(path) || polyhrome_audio::is_mp3(path) {
                if let Some(d) = polyhrome_audio::probe_file_duration_sec(path) {
                    if d.is_finite() && d > 0.0 {
                        return d;
                    }
                }
            }

            // Never enable tag or cover-art parsing here (prevents lofty zlib ID3v2
            // decompression bombs and cover-art RAM spikes on untrusted audio files).
            let opts = ParseOptions::new().read_tags(false).read_cover_art(false);
            if let Ok(probe) = Probe::open(path) {
                if let Ok(guessed) = probe.options(opts).guess_file_type() {
                    if let Ok(file) = guessed.read() {
                        let d = file.properties().duration().as_secs_f64();
                        if d.is_finite() && d > 0.0 {
                            return d;
                        }
                    }
                }
            }
            if let Ok(file) = Probe::open(path).and_then(|p| p.options(opts).read()) {
                let d = file.properties().duration().as_secs_f64();
                if d.is_finite() && d > 0.0 {
                    return d;
                }
            }
            polyhrome_audio::probe_file_duration_sec(path)
                .filter(|d| d.is_finite() && *d > 0.0)
                .unwrap_or(0.0)
        }))
        .unwrap_or(0.0)
    }

    fn validate_direct_ready_path(path: PathBuf) -> anyhow::Result<(PathBuf, bool)> {
        let ready_str = path.to_string_lossy();
        if is_unsafe_local_audio_path(&ready_str) {
            anyhow::bail!("rejected unsafe local audio path");
        }
        Ok((path, false))
    }

    pub(crate) fn load(deck: i32, url_or_path: String, initial_pos_sec: f64) -> anyhow::Result<f64> {
        let d = deck_idx(deck);
        let init_pos = if initial_pos_sec.is_finite() {
            initial_pos_sec.max(0.0)
        } else {
            0.0
        };
        let gen = DECK_GEN[d].fetch_add(1, Ordering::SeqCst) + 1;
        {
            let mut st = DECK_STATES[d].lock().unwrap_or_else(|p| p.into_inner());
            if DECK_GEN[d].load(Ordering::SeqCst) == gen {
                st.loading = true;
                st.playing = false;
                st.completed = false;
                st.position_sec = init_pos;
                st.duration_sec = 0.0;
                st.error = None;
            }
        }
        if DECK_GEN[d].load(Ordering::SeqCst) != gen {
            anyhow::bail!("load superseded");
        }

        let _ = call_worker(|reply| AudioCmd::PrepareLoad {
            deck: d,
            gen,
            reply,
        });
        if DECK_GEN[d].load(Ordering::SeqCst) != gen {
            anyhow::bail!("load superseded");
        }

        let is_http = strip_prefix_ci(&url_or_path, "http://").is_some()
            || strip_prefix_ci(&url_or_path, "https://").is_some();
        let dir = temp_decks_dir();
        if is_http && DECK_GEN[d].load(Ordering::SeqCst) == gen {
            cleanup_deck_files(&dir, d, Some(gen));
        }

        let (local_path, is_temp) = if is_http {
            if let Some(ready_path) = crate::api::core::local_ready_file_for_proxy_url(&url_or_path)
            {
                match validate_direct_ready_path(ready_path) {
                    Ok(pair) => pair,
                    Err(e) => {
                        if DECK_GEN[d].load(Ordering::SeqCst) == gen {
                            let mut st = DECK_STATES[d].lock().unwrap_or_else(|p| p.into_inner());
                            if DECK_GEN[d].load(Ordering::SeqCst) == gen {
                                st.loading = false;
                                st.playing = false;
                                st.completed = false;
                                st.error = Some(e.to_string());
                            }
                        }
                        return Err(e);
                    }
                }
            } else {
                match crate::api::core::RT.block_on(download_to_temp(&url_or_path, d, gen, &dir)) {
                    Ok(p) => (p, true),
                    Err(e) => {
                        let safe_err = crate::api::core::redact_proxy_token(&e.to_string());
                        if DECK_GEN[d].load(Ordering::SeqCst) == gen {
                            let mut st = DECK_STATES[d].lock().unwrap_or_else(|p| p.into_inner());
                            if DECK_GEN[d].load(Ordering::SeqCst) == gen {
                                st.loading = false;
                                st.playing = false;
                                st.completed = false;
                                st.error = Some(safe_err.clone());
                            }
                        }
                        return Err(anyhow::anyhow!("{safe_err}"));
                    }
                }
            }
        } else {
            let resolved = file_uri_to_path(&url_or_path);
            if is_unsafe_local_audio_path(&resolved) {
                if DECK_GEN[d].load(Ordering::SeqCst) == gen {
                    let mut st = DECK_STATES[d].lock().unwrap_or_else(|p| p.into_inner());
                    if DECK_GEN[d].load(Ordering::SeqCst) == gen {
                        st.loading = false;
                        st.playing = false;
                        st.completed = false;
                        st.error = Some("rejected unsafe local audio path".to_string());
                    }
                }
                anyhow::bail!("rejected unsafe local audio path");
            }
            (PathBuf::from(resolved), false)
        };

        if DECK_GEN[d].load(Ordering::SeqCst) != gen {
            if is_temp {
                let _ = std::fs::remove_file(&local_path);
            }
            anyhow::bail!("load superseded");
        }

        let duration_sec = probe_duration_sec(&local_path);
        if DECK_GEN[d].load(Ordering::SeqCst) != gen {
            if is_temp {
                let _ = std::fs::remove_file(&local_path);
            }
            anyhow::bail!("load superseded");
        }

        let path_str = local_path.to_string_lossy().into_owned();
        call_worker(|reply| AudioCmd::Load {
            deck: d,
            gen,
            path: path_str,
            is_temp,
            initial_pos: init_pos,
            duration_sec,
            reply,
        })?
    }

    pub(crate) fn play(deck: i32) -> anyhow::Result<()> {
        let d = deck_idx(deck);
        call_worker(|reply| AudioCmd::Play { deck: d, reply })?
    }

    pub(crate) fn pause(deck: i32) -> anyhow::Result<()> {
        let d = deck_idx(deck);
        call_worker(|reply| AudioCmd::Pause { deck: d, reply })?
    }

    pub(crate) fn stop(deck: i32) -> anyhow::Result<()> {
        let d = deck_idx(deck);
        let gen = DECK_GEN[d].fetch_add(1, Ordering::SeqCst) + 1;
        call_worker(|reply| AudioCmd::Stop {
            deck: d,
            gen,
            reply,
        })?
    }

    pub(crate) fn seek(deck: i32, position_sec: f64) -> anyhow::Result<()> {
        let d = deck_idx(deck);
        call_worker(|reply| AudioCmd::Seek {
            deck: d,
            position_sec,
            reply,
        })?
    }

    pub(crate) fn set_volume(deck: i32, volume: f64) -> anyhow::Result<()> {
        let d = deck_idx(deck);
        let v = if volume.is_finite() {
            volume.clamp(0.0, 4.0) as f32
        } else {
            1.0
        };
        {
            let mut p = DECK_PARAMS[d].lock().unwrap_or_else(|p| p.into_inner());
            p.volume = v;
        }
        call_worker(|reply| AudioCmd::SetVolume { deck: d, reply })?
    }

    pub(crate) fn set_speed(deck: i32, speed: f64) -> anyhow::Result<()> {
        let d = deck_idx(deck);
        let s = if speed.is_finite() {
            speed.clamp(0.25, 4.0) as f32
        } else {
            1.0
        };
        {
            let mut p = DECK_PARAMS[d].lock().unwrap_or_else(|p| p.into_inner());
            p.speed = s;
        }
        call_worker(|reply| AudioCmd::SetSpeed { deck: d, reply })?
    }

    pub(crate) fn set_eq(
        deck: i32,
        bass_db: f64,
        mid_db: f64,
        treble_db: f64,
    ) -> anyhow::Result<()> {
        let d = deck_idx(deck);
        let clamp_db = |x: f64| {
            if x.is_finite() {
                x.clamp(-24.0, 24.0) as f32
            } else {
                0.0
            }
        };
        let eq = [clamp_db(bass_db), clamp_db(mid_db), clamp_db(treble_db)];
        {
            let mut p = DECK_PARAMS[d].lock().unwrap_or_else(|p| p.into_inner());
            p.eq = eq;
        }
        call_worker(|reply| AudioCmd::SetEq { deck: d, reply })?
    }

    pub(crate) fn poll(deck: i32) -> WinDeckState {
        let d = deck_idx(deck);
        DECK_STATES[d]
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
    }

    pub(crate) fn list_devices() -> Vec<String> {
        call_worker(|reply| AudioCmd::ListDevices { reply }).unwrap_or_default()
    }

    pub(crate) fn set_device(name: Option<String>) -> anyhow::Result<()> {
        let cleaned = name.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
        call_worker(|reply| AudioCmd::SetDevice {
            name: cleaned,
            reply,
        })?
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn detects_containers_from_magic_and_content_type() {
            assert_eq!(detect_ext(b"\x00\x00\x00\x20ftypM4A ", "audio/mpeg"), "m4a");
            assert_eq!(detect_ext(b"\xff\xf1\x50\x80\x20\x1f\xfc", "audio/mpeg"), "aac");
            assert_eq!(detect_ext(b"fLaC\x00\x00\x00\x22", "audio/mpeg"), "flac");
            assert_eq!(detect_ext(b"OggS\x00\x02", "application/octet-stream"), "ogg");
            assert_eq!(detect_ext(b"RIFF\x24\x00\x00\x00WAVE", "audio/mpeg"), "wav");
            assert_eq!(
                detect_ext(&[0x1a, 0x45, 0xdf, 0xa3, 0x9f, 0x42], "application/octet-stream"),
                "webm"
            );
            assert_eq!(detect_ext(b"ID3\x04\x00", "audio/mpeg"), "mp3");
            assert_eq!(
                detect_ext(b"\xff\xfb\x90\x00", "application/octet-stream"),
                "mp3"
            );
            assert_eq!(detect_ext(b"\x00\x00\x00\x00", "audio/aac"), "aac");
            assert_eq!(detect_ext(b"\x00\x00\x00\x00", "audio/mpeg"), "mp3");
            assert_eq!(detect_ext(b"\x00\x00\x00\x00", "audio/flac"), "flac");
            assert_eq!(detect_ext(b"\x00\x00\x00\x00", "audio/ogg"), "ogg");
            assert_eq!(detect_ext(b"\x00\x00\x00\x00", "audio/webm"), "webm");
            assert_eq!(detect_ext(b"\x00\x00\x00\x00", "video/webm"), "webm");
            assert_eq!(
                detect_ext(b"\x00\x00\x00\x00", "application/octet-stream"),
                "m4a"
            );
        }

        #[test]
        fn converts_file_uris_and_clamps_decks() {
            assert_eq!(
                file_uri_to_path("file:///C:/Music/My%20Track.mp3"),
                "C:/Music/My Track.mp3"
            );
            assert_eq!(
                file_uri_to_path("file://C:/Music/My%20Track.mp3"),
                "C:/Music/My Track.mp3"
            );
            assert_eq!(
                file_uri_to_path("file:///home/alice/My%20Music/%D1%82%D1%80%D0%B5%D0%BA.flac"),
                "/home/alice/My Music/трек.flac"
            );
            assert_eq!(
                file_uri_to_path("file://localhost/home/alice/Track%201.ogg"),
                "/home/alice/Track 1.ogg"
            );
            assert_eq!(
                file_uri_to_path("file:/home/alice/Single%20Slash.mp3"),
                "/home/alice/Single Slash.mp3"
            );
            assert_eq!(
                file_uri_to_path("FILE:///home/alice/Upper.m4a"),
                "/home/alice/Upper.m4a"
            );
            assert_eq!(
                file_uri_to_path("/home/alice/100% Pure/трек #1.flac"),
                "/home/alice/100% Pure/трек #1.flac"
            );
            assert_eq!(
                file_uri_to_path("C:\\Music\\track.m4a"),
                "C:\\Music\\track.m4a"
            );
            #[cfg(windows)]
            {
                assert_eq!(
                    file_uri_to_path("file:////C:/Music/My%20Track.mp3"),
                    "C:/Music/My Track.mp3"
                );
                assert!(is_unsafe_local_audio_path(r"\\.\CON"));
                assert!(is_unsafe_local_audio_path(r"\\?\C:\track.mp3"));
                assert!(is_unsafe_local_audio_path(r"C:\Music\CON.mp3"));
                assert!(is_unsafe_local_audio_path(r"C:\Music\NUL"));
                assert!(is_unsafe_local_audio_path(r"C:\Music\PRN.wav"));
                assert!(is_unsafe_local_audio_path(r"C:\Music\AUX"));
            }
            // Remote UNC and Windows device authorities MUST be rejected (never synthesized to `\\host\share`).
            assert_eq!(file_uri_to_path("file://attacker/share/x.mp3"), "");
            assert_eq!(file_uri_to_path("file://./CON"), "");
            assert_eq!(file_uri_to_path("file://./pipe/secret"), "");
            assert_eq!(file_uri_to_path("file://?/C:/track.mp3"), "");
            assert!(is_unsafe_local_audio_path(&file_uri_to_path("file://attacker/share/x.mp3")));
            #[cfg(not(target_os = "linux"))]
            {
                let d = temp_decks_dir();
                assert!(
                    d.file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n.starts_with(&format!("poly-decks-{}-", std::process::id()))),
                    "expected per-process private decks dir, got {}",
                    d.display()
                );
            }
            #[cfg(target_os = "linux")]
            {
                let d = temp_decks_dir();
                assert!(!d.to_string_lossy().contains("/tmp/poly-decks-"));
            }
            assert_eq!(deck_idx(-1), 0);
            assert_eq!(deck_idx(0), 0);
            assert_eq!(deck_idx(1), 1);
            assert_eq!(deck_idx(5), 1);
        }

        #[test]
        fn clamps_near_end_seek_targets_safely() {
            assert_eq!(clamp_seek_target(-5.0, 180.0), 0.0);
            assert_eq!(clamp_seek_target(f64::NAN, 180.0), 0.0);
            assert_eq!(clamp_seek_target(0.0, 180.0), 0.0);
            assert!((clamp_seek_target(180.0, 180.0) - 178.8).abs() < 1e-6);
            assert!((clamp_seek_target(179.9, 180.0) - 178.8).abs() < 1e-6);
            assert!((clamp_seek_target(95.0, 180.0) - 95.0).abs() < 1e-6);
            assert!((clamp_seek_target(2.0, 2.0) - 1.85).abs() < 1e-6);
            assert!((clamp_seek_target(42.0, 0.0) - 42.0).abs() < 1e-6);
        }

        #[test]
        fn probes_adts_and_ignores_bogus_hls_xing_duration() {
            let dir = std::env::temp_dir();

            // 1) Raw ADTS .aac (200 frames at 44100 Hz, 1024 samples/frame = 4.644s).
            let aac_path = dir.join(format!("poly_win_adts_{}.aac", std::process::id()));
            let frame_len = 128usize;
            let mut adts_frame = vec![0u8; frame_len];
            adts_frame[0] = 0xFF;
            adts_frame[1] = 0xF1;
            adts_frame[2] = (1 << 6) | (4 << 2);
            adts_frame[3] = (2 << 6) | (((frame_len >> 11) & 0x03) as u8);
            adts_frame[4] = ((frame_len >> 3) & 0xFF) as u8;
            adts_frame[5] = (((frame_len & 0x07) << 5) as u8) | 0x1F;
            adts_frame[6] = 0xFC;
            let mut aac_bytes = Vec::with_capacity(200 * frame_len);
            for _ in 0..200 {
                aac_bytes.extend_from_slice(&adts_frame);
            }
            std::fs::write(&aac_path, &aac_bytes).unwrap();
            let aac_dur = probe_duration_sec(&aac_path);
            let expected_aac = (200.0 * 1024.0) / 44_100.0;
            assert!(
                (aac_dur - expected_aac).abs() < 1e-3,
                "expected ~{expected_aac}s for ADTS, got {aac_dur}s"
            );
            let _ = std::fs::remove_file(&aac_path);

            // 2) Stitched HLS .mp3 with bogus Segment-0 Xing header claiming ~10s (383 frames),
            //    followed by 2000 real frames (~52.245s).
            let mp3_path = dir.join(format!("poly_win_hls_{}.mp3", std::process::id()));
            let mp3_frame_len = 417usize; // MPEG-1 L3 128kbps 44100Hz
            let mut xing = vec![0u8; mp3_frame_len];
            xing[0] = 0xFF;
            xing[1] = 0xFB;
            xing[2] = 0x90;
            xing[3] = 0x00;
            xing[36..40].copy_from_slice(b"Xing");
            xing[40..44].copy_from_slice(&0x0000_0001u32.to_be_bytes());
            xing[44..48].copy_from_slice(&383u32.to_be_bytes());
            let mut mp3_frame = vec![0u8; mp3_frame_len];
            mp3_frame[0] = 0xFF;
            mp3_frame[1] = 0xFB;
            mp3_frame[2] = 0x90;
            mp3_frame[3] = 0x00;
            let mut mp3_bytes = Vec::with_capacity(2001 * mp3_frame_len);
            mp3_bytes.extend_from_slice(&xing);
            for _ in 0..2000 {
                mp3_bytes.extend_from_slice(&mp3_frame);
            }
            std::fs::write(&mp3_path, &mp3_bytes).unwrap();
            let mp3_dur = probe_duration_sec(&mp3_path);
            let expected_mp3 = (2000.0 * 1152.0) / 44_100.0;
            assert!(
                (mp3_dur - expected_mp3).abs() < 1e-2,
                "expected ~{expected_mp3}s ignoring bogus 10s Xing, got {mp3_dur}s"
            );
            let _ = std::fs::remove_file(&mp3_path);
        }

        #[test]
        fn default_output_tracker_detects_windows_output_switches_and_reconnects() {
            let mut tr = DefaultOutputTracker::default();
            // First observation seeds the opened default without a redundant reopen.
            assert!(!tr.needs_reopen(None, Some("Speakers (Realtek)")));
            assert!(!tr.needs_reopen(None, Some("Speakers (Realtek)")));

            // Switching Windows default output to headphones must trigger reopen until recorded.
            assert!(tr.needs_reopen(None, Some("Headphones (USB DAC)")));
            // Failed reopen keeps tracker armed for retry on next tick.
            assert!(tr.needs_reopen(None, Some("Headphones (USB DAC)")));
            tr.record_opened(Some("Headphones (USB DAC)".into()));
            assert!(!tr.needs_reopen(None, Some("Headphones (USB DAC)")));

            // Switching back to original speakers triggers reopen again.
            assert!(tr.needs_reopen(None, Some("Speakers (Realtek)")));
            tr.record_opened(Some("Speakers (Realtek)".into()));
            assert!(!tr.needs_reopen(None, Some("Speakers (Realtek)")));

            // Transient endpoint disappearance (unplug/monitor wake) sets dirty so even
            // reconnecting the same device name forces a clean stream reopen.
            assert!(!tr.needs_reopen(None, None));
            assert!(tr.needs_reopen(None, Some("Speakers (Realtek)")));
            tr.record_opened(Some("Speakers (Realtek)".into()));
            assert!(!tr.needs_reopen(None, Some("Speakers (Realtek)")));

            // Explicit pinned device suppresses automatic default switching.
            assert!(!tr.needs_reopen(Some("Headphones (USB DAC)"), Some("Speakers (Realtek)")));
            assert!(!tr.needs_reopen(Some("Headphones (USB DAC)"), Some("HDMI Monitor")));
        }

        #[test]
        fn download_http_error_formats_poly_header_and_detects_loopback_proxy_hijack() {
            // Embedded proxy sent structured X-Poly-Error-Code header + prefixed body.
            let msg = format_download_http_error(
                true,
                reqwest::StatusCode::FORBIDDEN,
                Some("vpn_blocked"),
                "[poly:vpn_blocked] Sign in to confirm you're not a bot",
            );
            assert!(msg.starts_with("[poly:vpn_blocked] HTTP 403"));
            assert!(msg.contains("Sign in to confirm you're not a bot"));
            // Must not double-prefix `[poly:vpn_blocked]`.
            assert_eq!(msg.matches("[poly:vpn_blocked]").count(), 1);

            // Missing X-Poly-Error-Code on loopback 502 or 407 -> proxy hijack!
            let hijack_502 = format_download_http_error(
                true,
                reqwest::StatusCode::BAD_GATEWAY,
                None,
                "",
            );
            assert!(hijack_502.starts_with("[poly:proxy_error] HTTP 502:"));
            assert!(hijack_502.contains("системный прокси перехватил локальное соединение"));

            let hijack_407 = format_download_http_error(
                true,
                reqwest::StatusCode::PROXY_AUTHENTICATION_REQUIRED,
                None,
                "Proxy auth required",
            );
            assert!(hijack_407.starts_with("[poly:proxy_error] HTTP 407:"));

            // Non-loopback 502 without X-Poly-Error-Code stays standard HTTP 502.
            let ext_502 = format_download_http_error(
                false,
                reqwest::StatusCode::BAD_GATEWAY,
                None,
                "upstream down",
            );
            assert!(ext_502.starts_with("HTTP 502"));
            assert!(ext_502.contains("upstream down"));
        }

        #[test]
        fn download_to_temp_reads_x_poly_error_code_over_loopback() {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            use tokio::net::TcpListener;

            let rt = tokio::runtime::Runtime::new().unwrap();
            rt.block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let port = listener.local_addr().unwrap().port();
                tokio::spawn(async move {
                    if let Ok((mut s, _)) = listener.accept().await {
                        let mut req = [0u8; 512];
                        let _ = s.read(&mut req).await;
                        let body = "[poly:dpi_blocked] stream failed before first byte";
                        let resp = format!(
                            "HTTP/1.1 504 Gateway Timeout\r\nX-Poly-Error-Code: dpi_blocked\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                        let _ = s.write_all(resp.as_bytes()).await;
                    }
                });

                let deck = 1usize;
                let gen = DECK_GEN[deck].fetch_add(1, Ordering::SeqCst) + 1;
                let dir = std::env::temp_dir().join(format!("poly_win_dl_err_{}", std::process::id()));
                let url = format!("http://127.0.0.1:{port}/t/tok/youtube/deadbeef");
                let err = download_to_temp(&url, deck, gen, &dir).await.unwrap_err().to_string();
                let _ = std::fs::remove_dir_all(&dir);
                assert!(
                    err.starts_with("[poly:dpi_blocked] HTTP 504"),
                    "unexpected error string: {err}"
                );
                assert!(err.contains("stream failed before first byte"), "missing detail: {err}");
            });
        }

        #[test]
        fn cleanup_deck_files_preserves_current_and_newer_generations() {
            let dir = std::env::temp_dir().join(format!(
                "poly_win_gen_keep_{}_{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            std::fs::create_dir_all(&dir).unwrap();
            let old_f = dir.join("deck_0_4.mp3");
            let cur_f = dir.join("deck_0_5.part");
            let newer_f = dir.join("deck_0_6.m4a");
            let other_deck = dir.join("deck_1_2.mp3");
            for p in [&old_f, &cur_f, &newer_f, &other_deck] {
                std::fs::write(p, b"audio").unwrap();
            }
            cleanup_deck_files(&dir, 0, Some(5));
            assert!(!old_f.exists(), "older generation should be cleaned up");
            assert!(cur_f.exists(), "target generation must be kept");
            assert!(newer_f.exists(), "concurrent newer generation must be kept");
            assert!(other_deck.exists(), "other deck files must be untouched");
            let _ = std::fs::remove_dir_all(&dir);
        }

        #[test]
        fn clamp_seek_target_bounds_huge_and_non_finite_values_even_with_zero_duration() {
            assert_eq!(clamp_seek_target(f64::NAN, 0.0), 0.0);
            assert_eq!(clamp_seek_target(f64::INFINITY, 0.0), 0.0);
            assert_eq!(clamp_seek_target(-5.0, 120.0), 0.0);
            assert_eq!(clamp_seek_target(f64::MAX, 0.0), MAX_SEEK_SEC);
            assert_eq!(clamp_seek_target(1e308, 0.0), MAX_SEEK_SEC);
            assert!((clamp_seek_target(200.0, 100.0) - 98.8).abs() < 1e-6);
            assert_eq!(clamp_seek_target(50.0, f64::NAN), 50.0);
        }

        #[test]
        fn direct_ready_path_opens_as_non_temp_and_preserves_unc_device_guard() {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let base = std::env::temp_dir().join(format!(
                "poly_win_direct_ready_{}_{nanos}",
                std::process::id()
            ));
            let offline_dir = base.join("offline");
            let cache_dir = base.join("cache");
            let imported_dir = base.join("imported");
            std::fs::create_dir_all(&offline_dir).unwrap();
            std::fs::create_dir_all(&cache_dir).unwrap();
            std::fs::create_dir_all(&imported_dir).unwrap();

            let safe_cached = cache_dir.join("s256_demo.audio");
            let (resolved, is_temp) = validate_direct_ready_path(safe_cached.clone()).unwrap();
            assert_eq!(resolved, safe_cached);
            assert!(!is_temp, "cached file must be opened directly with is_temp = false");

            // End-to-end Windows regression test: `local_ready_file_for_proxy_url_in` on
            // `source == "local"` MUST strip `\\?\X:\` so `validate_direct_ready_path` accepts it!
            let imp_file = imported_dir.join("local_song.mp3");
            std::fs::write(&imp_file, b"ID3\x04\x00local_song").unwrap();
            let imp_hex: String = imp_file
                .to_string_lossy()
                .as_bytes()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect();
            let tok = "0123456789abcdef0123456789abcdef";
            let imp_url = format!("http://127.0.0.1:45678/t/{tok}/local/{imp_hex}");
            let ready_local = crate::api::core::local_ready_file_for_proxy_url_in(
                &imp_url,
                45678,
                tok,
                Some(&offline_dir),
                Some(&cache_dir),
            )
            .expect("local imported track must resolve from proxy url");
            let (validated_local, local_is_temp) = validate_direct_ready_path(ready_local)
                .expect("stripped local imported path must pass validate_direct_ready_path");
            assert!(!local_is_temp);
            assert_eq!(
                std::fs::canonicalize(&validated_local).unwrap(),
                std::fs::canonicalize(&imp_file).unwrap()
            );

            // UNC and Windows device paths MUST stay blocked!
            for bad in [
                r"\\attacker\share\track.mp3",
                r"\\.\CON",
                r"\\?\C:\Windows\win.ini",
                r"\\?\UNC\attacker\share\track.mp3",
                "//attacker/share/track.mp3",
                r"C:\Music\..\secret.mp3",
            ] {
                assert!(
                    validate_direct_ready_path(PathBuf::from(bad)).is_err(),
                    "expected direct path guard to reject {bad:?}"
                );
            }
            let _ = std::fs::remove_dir_all(&base);
        }

        #[test]
        fn chaos_7_download_to_temp_midbody_drop_resumes_part_and_rejects_truncation() {
            use std::sync::atomic::{AtomicBool, AtomicUsize};
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            use tokio::net::TcpListener;

            let rt = tokio::runtime::Runtime::new().unwrap();
            rt.block_on(async {
                // 7a) Mid-body TCP drop at 50 KiB -> must preserve `.part` and Range-resume from byte 51200!
                let mut payload = vec![0x22u8; 128 * 1024];
                payload[0..4].copy_from_slice(b"ID3\x04");
                for (i, b) in payload[4..].iter_mut().enumerate() {
                    *b = ((i * 13 + 7) & 0xFF) as u8;
                }
                let split = 50 * 1024usize;
                let data = Arc::new(payload.clone());
                let hits = Arc::new(AtomicUsize::new(0));
                let saw_range_resume = Arc::new(AtomicBool::new(false));

                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let port = listener.local_addr().unwrap().port();
                let data_s = Arc::clone(&data);
                let hits_s = Arc::clone(&hits);
                let range_s = Arc::clone(&saw_range_resume);

                tokio::spawn(async move {
                    while let Ok((mut s, _)) = listener.accept().await {
                        let data = Arc::clone(&data_s);
                        let h = hits_s.fetch_add(1, Ordering::SeqCst);
                        let rg = Arc::clone(&range_s);
                        tokio::spawn(async move {
                            let mut req = [0u8; 1024];
                            let n = s.read(&mut req).await.unwrap_or(0);
                            let text = String::from_utf8_lossy(&req[..n]);
                            let range_hdr = text
                                .lines()
                                .find(|l| l.to_ascii_lowercase().starts_with("range:"))
                                .and_then(|l| l.split_once(':'))
                                .map(|(_, v)| v.trim().to_string());
                            if h == 0 {
                                let hdr = format!(
                                    "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                                    data.len()
                                );
                                let _ = s.write_all(hdr.as_bytes()).await;
                                let _ = s.write_all(&data[..split]).await;
                                let _ = s.flush().await;
                                drop(s); // drop mid-body at 50 KiB!
                            } else {
                                let expected = format!("bytes={split}-");
                                if range_hdr.as_deref().is_some_and(|v| v.starts_with(&expected)) {
                                    rg.store(true, Ordering::SeqCst);
                                    let slice = &data[split..];
                                    let hdr = format!(
                                        "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mpeg\r\nContent-Length: {}\r\nContent-Range: bytes {split}-{}/{}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                                        slice.len(),
                                        data.len() - 1,
                                        data.len()
                                    );
                                    let _ = s.write_all(hdr.as_bytes()).await;
                                    let _ = s.write_all(slice).await;
                                } else {
                                    // Fail loudly if client restarted from byte 0 instead of Range-resuming .part!
                                    let _ = s
                                        .write_all(b"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                        .await;
                                }
                            }
                        });
                    }
                });

                // Use deck 0 so this test never races with deck-1 download tests on DECK_GEN[1].
                let deck = 0usize;
                let gen = DECK_GEN[deck].fetch_add(1, Ordering::SeqCst) + 1;
                let dir = std::env::temp_dir().join(format!(
                    "poly_win_chaos_dl_{}_{}",
                    std::process::id(),
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap()
                        .as_nanos()
                ));
                let url = format!("http://127.0.0.1:{port}/t/tok/bandcamp/deadbeef");
                let final_path = download_to_temp(&url, deck, gen, &dir)
                    .await
                    .expect("download_to_temp must Range-resume .part after mid-body drop instead of failing!");
                assert!(
                    saw_range_resume.load(Ordering::SeqCst),
                    "download_to_temp must send Range: bytes={split}- preserving .part!"
                );
                let got = std::fs::read(&final_path).unwrap();
                assert_eq!(got.len(), payload.len());
                assert_eq!(got, payload);

                // 7b) Persistent truncation (short Content-Length every attempt) must return Err!
                let trunc_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let trunc_port = trunc_listener.local_addr().unwrap().port();
                tokio::spawn(async move {
                    while let Ok((mut s, _)) = trunc_listener.accept().await {
                        tokio::spawn(async move {
                            let mut req = [0u8; 512];
                            let _ = s.read(&mut req).await;
                            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: 131072\r\nConnection: close\r\n\r\n";
                            let _ = s.write_all(hdr.as_bytes()).await;
                            let _ = s.write_all(&vec![0x11u8; 8192]).await;
                            let _ = s.flush().await;
                            drop(s);
                        });
                    }
                });
                let gen2 = DECK_GEN[deck].fetch_add(1, Ordering::SeqCst) + 1;
                let url2 = format!("http://127.0.0.1:{trunc_port}/t/tok/bandcamp/truncated");
                assert!(
                    download_to_temp(&url2, deck, gen2, &dir).await.is_err(),
                    "download_to_temp must reject persistently truncated Content-Length!"
                );
                let _ = std::fs::remove_dir_all(&dir);
            });
        }

        #[test]
        fn cleanup_dead_sibling_decks_dirs_removes_stale_pids_only() {
            let root = std::env::temp_dir().join(format!(
                "poly_sibling_cleanup_{}_{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            let cur_dir = root.join(format!("poly-decks-{}-abcdef", std::process::id()));
            // Unreachable/dead high PID (outside valid active Windows/Linux PID range).
            let dead_dir = root.join("poly-decks-4194303-deadbe");
            let unrelated_dir = root.join("other-cache-dir");
            std::fs::create_dir_all(&cur_dir).unwrap();
            std::fs::create_dir_all(&dead_dir).unwrap();
            std::fs::create_dir_all(&unrelated_dir).unwrap();
            std::fs::write(dead_dir.join("deck_0_1.part"), b"stale").unwrap();
            std::fs::write(cur_dir.join("deck_0_1.mp3"), b"live").unwrap();

            cleanup_dead_sibling_decks_dirs(&cur_dir);

            assert!(cur_dir.exists(), "current process decks dir must stay intact");
            assert!(!dead_dir.exists(), "dead-PID sibling poly-decks-* dir must be cleaned up");
            assert!(unrelated_dir.exists(), "unrelated sibling dir must never be touched");
            let _ = std::fs::remove_dir_all(&root);
        }
    }
}

#[cfg(not(any(windows, target_os = "linux")))]
mod imp {
    use crate::api::win_audio::WinDeckState;

    pub(crate) fn download_progress(_deck: i32) -> (u64, u64, bool) {
        (0, 0, false)
    }

    pub(crate) fn load(
        deck: i32,
        url_or_path: String,
        initial_pos_sec: f64,
    ) -> anyhow::Result<f64> {
        let _ = (deck, url_or_path, initial_pos_sec);
        anyhow::bail!("win_audio is only supported on Windows and Linux")
    }

    pub(crate) fn play(deck: i32) -> anyhow::Result<()> {
        let _ = deck;
        anyhow::bail!("win_audio is only supported on Windows and Linux")
    }

    pub(crate) fn pause(deck: i32) -> anyhow::Result<()> {
        let _ = deck;
        Ok(())
    }

    pub(crate) fn stop(deck: i32) -> anyhow::Result<()> {
        let _ = deck;
        Ok(())
    }

    pub(crate) fn seek(deck: i32, position_sec: f64) -> anyhow::Result<()> {
        let _ = (deck, position_sec);
        Ok(())
    }

    pub(crate) fn set_volume(deck: i32, volume: f64) -> anyhow::Result<()> {
        let _ = (deck, volume);
        Ok(())
    }

    pub(crate) fn set_speed(deck: i32, speed: f64) -> anyhow::Result<()> {
        let _ = (deck, speed);
        Ok(())
    }

    pub(crate) fn set_eq(
        deck: i32,
        bass_db: f64,
        mid_db: f64,
        treble_db: f64,
    ) -> anyhow::Result<()> {
        let _ = (deck, bass_db, mid_db, treble_db);
        Ok(())
    }

    pub(crate) fn poll(deck: i32) -> WinDeckState {
        let _ = deck;
        WinDeckState::default()
    }

    pub(crate) fn list_devices() -> Vec<String> {
        Vec::new()
    }

    pub(crate) fn set_device(name: Option<String>) -> anyhow::Result<()> {
        let _ = name;
        Ok(())
    }
}
