//! Playback abstraction. v1 backend = `player-audio` crate (rodio/cpal), running
//! in-process inside the app binary. Kept behind this trait so a different backend
//! (native platform players on mobile, etc.) can be swapped in later.

#[derive(Debug, Clone, Copy, Default)]
pub struct PlaybackState {
    pub is_playing: bool,
    pub position_sec: f64,
    pub duration_sec: f64,
    pub volume: f32,
    pub playback_rate: f32,
}

#[derive(Debug, Clone, Copy)]
pub struct EqBand {
    pub frequency_hz: f32,
    pub gain_db: f32,
    pub q: Option<f32>,
}

#[derive(thiserror::Error, Debug)]
pub enum AudioError {
    #[error("failed to load track: {0}")]
    Load(String),
    #[error("device error: {0}")]
    Device(String),
}

pub trait AudioEngine {
    fn load(&mut self, path_or_url: &str, track_id: &str) -> Result<(), AudioError>;
    fn play(&mut self) -> Result<(), AudioError>;
    fn pause(&mut self);
    fn seek(&mut self, position_sec: f64);
    fn set_volume(&mut self, volume: f32);
    fn set_playback_rate(&mut self, rate: f32, preserve_pitch: bool);
    fn set_eq(&mut self, bands: &[EqBand]);
    fn set_crossfade_sec(&mut self, seconds: f32);
    fn state(&self) -> PlaybackState;
}

/// Extension point: plugins insert extra DSP nodes into the playback chain.
pub trait AudioEffect: Send {
    fn id(&self) -> &str;
    fn display_name(&self) -> &str;
    fn process(&mut self, samples: &mut [f32]);
}
