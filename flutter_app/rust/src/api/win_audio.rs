//! Native Windows dual-deck WASAPI audio engine bridge (via `polyhrome-audio`),
//! exposed through `flutter_rust_bridge` with zero-warning no-op stubs on non-Windows targets.

#[derive(Debug, Clone, Default)]
pub struct WinDeckState {
    pub playing: bool,
    pub completed: bool,
    pub loading: bool,
    pub position_sec: f64,
    pub duration_sec: f64,
    pub error: Option<String>,
}

pub fn win_audio_load(deck: i32, url_or_path: String, initial_pos_sec: f64) -> anyhow::Result<f64> {
    crate::win_audio_imp::load(deck, url_or_path, initial_pos_sec)
}

pub fn win_audio_play(deck: i32) -> anyhow::Result<()> {
    crate::win_audio_imp::play(deck)
}

pub fn win_audio_pause(deck: i32) -> anyhow::Result<()> {
    crate::win_audio_imp::pause(deck)
}

pub fn win_audio_stop(deck: i32) -> anyhow::Result<()> {
    crate::win_audio_imp::stop(deck)
}

pub fn win_audio_seek(deck: i32, position_sec: f64) -> anyhow::Result<()> {
    crate::win_audio_imp::seek(deck, position_sec)
}

pub fn win_audio_set_volume(deck: i32, volume: f64) -> anyhow::Result<()> {
    crate::win_audio_imp::set_volume(deck, volume)
}

pub fn win_audio_set_speed(deck: i32, speed: f64) -> anyhow::Result<()> {
    crate::win_audio_imp::set_speed(deck, speed)
}

pub fn win_audio_set_eq(deck: i32, bass_db: f64, mid_db: f64, treble_db: f64) -> anyhow::Result<()> {
    crate::win_audio_imp::set_eq(deck, bass_db, mid_db, treble_db)
}

pub fn win_audio_poll(deck: i32) -> WinDeckState {
    crate::win_audio_imp::poll(deck)
}

pub fn win_audio_list_devices() -> Vec<String> {
    crate::win_audio_imp::list_devices()
}

pub fn win_audio_set_device(name: Option<String>) -> anyhow::Result<()> {
    crate::win_audio_imp::set_device(name)
}
