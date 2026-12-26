mod adts;
mod eq;
mod mp3_seek;
mod mp4_source;

use std::time::{Duration, Instant};

use polyhrome_shared::{AudioEngine, AudioError, EqBand, PlaybackState};
use rodio::cpal::traits::HostTrait;
use rodio::{DeviceTrait, OutputStream, OutputStreamHandle, Sink, Source};

pub use adts::is_adts;
pub use eq::{BASS_HZ, BASS_LEVEL, BEATS, MID_HZ, TREBLE_HZ};
use eq::{EqGains, EqSource, Volume};
pub use mp3_seek::is_mp3;

const MAX_SEEK_SEC: f64 = 365.0 * 24.0 * 3600.0;

fn safe_duration_from_secs_f64(secs: f64) -> Duration {
    if !secs.is_finite() || secs <= 0.0 {
        return Duration::ZERO;
    }
    Duration::try_from_secs_f64(secs).unwrap_or(Duration::ZERO)
}

/// Probes true audio duration in seconds for raw ADTS `.aac`, MP3 (bypassing bogus
/// Segment-0 HLS `Xing` frame counts), and MP4/M4A containers.
pub fn probe_file_duration_sec(path: &std::path::Path) -> Option<f64> {
    let dur = if adts::is_adts(path) {
        adts::probe_adts_duration(path)
    } else if mp3_seek::is_mp3(path) {
        mp3_seek::probe_mp3_duration(path)
    } else if mp4_source::is_mp4(path) {
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            mp4_source::Mp4Source::open(path)
        }))
        .ok()
        .and_then(|r| r.ok())
        .and_then(|s| s.total_duration())
    } else {
        None
    };
    dur.map(|d| d.as_secs_f64())
        .filter(|d| d.is_finite() && *d > 0.0)
}

/// State for an in-progress crossfade: the old sink keeps playing (fading out) while
/// the new one (already `self.sink`) fades in, both driven by `RodioAudioEngine::tick`
/// on a plain timer tick — no dedicated audio-callback hook is available at this layer,
/// so the ramp's smoothness is bounded by how often the caller ticks (the app's
/// existing 300ms poller).
///
/// Volume is now held inside the `EqSource` (as a `Volume` atomic) rather than on the
/// `Sink`. Crossfade still needs to ramp two independent volumes, so it stores the
/// outgoing `Volume` alongside its sink. The incoming volume is `self.vol`.
struct CrossfadeState {
    outgoing: Sink,
    outgoing_vol: Volume,
    outgoing_base: f32,
    started_at: Instant,
    duration: Duration,
    target_volume: f32,
}

/// Cache key for the currently loaded track's compact seek index.
#[derive(Clone, PartialEq, Eq)]
struct SeekCacheKey {
    path: String,
    len: u64,
    mtime: Option<std::time::SystemTime>,
}

enum SeekTable {
    Adts(adts::AdtsIndex),
    Mp3(mp3_seek::Mp3Index),
    Other,
}

struct CachedSeekTable {
    key: SeekCacheKey,
    table: SeekTable,
}

/// Wall-clock duration a playing sink's position must remain frozen before the
/// output stream is treated as dead and reopened. Independent of the caller's tick
/// interval (50ms on desktop, 300ms elsewhere), so transient 200–500ms decode/OS
/// jitter never tears down the sink mid-track.
const STALL_DURATION_BEFORE_RECOVERY: Duration = Duration::from_millis(1500);
/// Minimum interval between repeated `OutputStream::try_default()` probes while
/// the OS has no available audio endpoint.
const DEVICE_RECOVERY_RETRY_INTERVAL: Duration = Duration::from_millis(500);

/// v1 playback backend: rodio (cpal under the hood) running in-process in the app binary.
pub struct RodioAudioEngine {
    _stream: Option<OutputStream>,
    stream_handle: Option<OutputStreamHandle>,
    sink: Option<Sink>,
    current_track_id: Option<String>,
    /// Remembered alongside `current_track_id` purely so `set_output_device` can
    /// rebuild the sink on the new stream without the caller having to reload.
    current_path: Option<String>,
    /// Compact ADTS/MP3 frame-offset table cached for the loaded track so repeated seeks
    /// run in O(log N) in-memory with zero disk re-scans.
    seek_cache: Option<CachedSeekTable>,
    duration_sec: f64,
    volume: f32,
    playback_rate: f32,
    base_offset: Duration,
    /// Guards against `rodio 0.19` `Sink::get_pos()` returning the pre-seek position for
    /// up to ~5ms after `Sink::try_seek()` returns `Ok(())` (or while paused):
    /// `(when_seeked, expected_sink_pos, target_media_sec)`.
    pending_seek: Option<(Instant, Duration, f64)>,
    /// Tracks sink/media anchor when `playback_rate` changes mid-track so `state().position_sec`
    /// never jumps proportionally when speed changes after playback/seeks.
    rate_sink_anchor: Duration,
    rate_media_anchor: f64,
    /// Shared with whatever `EqSource` is currently wrapping the sink's decoder —
    /// updating it here is picked up live by the audio thread, no reload needed.
    eq_gains: EqGains,
    /// The `Volume` atomic for the currently active sink's `EqSource`.
    vol: Volume,
    crossfade: Option<CrossfadeState>,
    /// Watchdog state for output-device loss (Bluetooth drop, headphones unplugged,
    /// default device switched). cpal surfaces that only through rodio's internal
    /// error callback, which 0.19 gives no hook into, so the one signal available at
    /// this layer is a sink whose position stops advancing while it claims to play.
    last_pos: Duration,
    stalled_since: Option<Instant>,
    /// Set when the output went away while paused (headphones unplugged): the old
    /// stream may be dead, so the next `play` reopens the default device first.
    reopen_on_play: bool,
}

impl RodioAudioEngine {
    pub fn new() -> Result<Self, AudioError> {
        let (stream, stream_handle) = OutputStream::try_default()
            .map(|(s, h)| (Some(s), Some(h)))
            .unwrap_or_else(|e| {
                eprintln!("Warning: could not open default audio output stream: {e}");
                (None, None)
            });
        Ok(Self {
            _stream: stream,
            stream_handle,
            sink: None,
            current_track_id: None,
            current_path: None,
            seek_cache: None,
            duration_sec: 0.0,
            volume: 1.0,
            playback_rate: 1.0,
            base_offset: Duration::ZERO,
            pending_seek: None,
            rate_sink_anchor: Duration::ZERO,
            rate_media_anchor: 0.0,
            eq_gains: EqGains::new(),
            vol: Volume::new(1.0),
            crossfade: None,
            last_pos: Duration::ZERO,
            stalled_since: None,
            reopen_on_play: false,
        })
    }

    fn ensure_stream(&mut self) -> Result<&OutputStreamHandle, AudioError> {
        if self.stream_handle.is_none() {
            let (stream, handle) = OutputStream::try_default()
                .map_err(|e| AudioError::Device(format!("failed to open audio device: {e}")))?;
            self._stream = Some(stream);
            self.stream_handle = Some(handle);
        }
        self.stream_handle.as_ref().ok_or_else(|| AudioError::Device("no audio device handle".into()))
    }

    fn reset_position_tracking(&mut self) {
        self.base_offset = Duration::ZERO;
        self.pending_seek = None;
        self.rate_sink_anchor = Duration::ZERO;
        self.rate_media_anchor = 0.0;
        self.last_pos = Duration::ZERO;
        self.stalled_since = None;
    }

    /// Builds a new sink with the EqSource+Volume chain.
    /// The Sink is always kept at volume 1.0 — all amplitude control goes through
    /// the `Volume` atomic inside `EqSource`, followed by a tanh soft-limiter that
    /// prevents hard digital clipping even when volume > 1.0.
    fn build_sink(&mut self, path_or_url: &str, vol: Volume) -> Result<Sink, AudioError> {
        let path = std::path::Path::new(path_or_url);
        // MP4/M4A never goes through `rodio::Decoder`: rodio probes with
        // `enable_gapless: true`, and symphonia's ISO-MP4 reader answers that with a
        // `SeekError` on the muxed video+AAC MP4 a plain progressive YouTube URL
        // serves — which rodio turns into `unreachable!()`, aborting the process
        // (decoder/symphonia.rs:44). `Mp4Source` decodes the same file with gapless
        // trimming off and picks the first track symphonia actually supports.
        if mp4_source::is_mp4(path) {
            let source = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                mp4_source::Mp4Source::open(path)
            }))
            .map_err(|_| {
                AudioError::Load(
                    "декодер не смог открыть MP4-файл (повреждён или неподдерживаемый формат)"
                        .to_string(),
                )
            })?
            .map_err(AudioError::Load)?;
            return self.finish_sink(source, vol);
        }
        // Stitched HLS MP3s can carry Segment-0 Xing headers (~10s) or VBR frames that
        // Symphonia's gapless trimming truncates when `enable_gapless: true` is active.
        if mp3_seek::is_mp3(path) {
            if let Ok(Ok(source)) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                mp4_source::Mp4Source::open_mp3_at(path, 0)
            })) {
                return self.finish_sink(source, vol);
            }
        }
        // Raw ADTS `.aac` streams (SoundCloud HLS) decode directly through symphonia >= 0.6.1.
        if adts::is_adts(path) {
            let source = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                mp4_source::Mp4Source::open_adts_at(path, 0)
            }))
            .map_err(|_| {
                AudioError::Load(
                    "декодер не смог открыть AAC-файл (повреждён или неподдерживаемый формат)"
                        .to_string(),
                )
            })?
            .map_err(AudioError::Load)?;
            return self.finish_sink(source, vol);
        }
        // Decode all other supported containers/codecs (OGG/FLAC/WAV/ALAC/PCM) exclusively
        // through hardened symphonia 0.6.1 (no lewton/claxon/hound rodio fallback).
        let source = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            mp4_source::Mp4Source::open(path)
        }))
        .map_err(|_| {
            AudioError::Load(
                "декодер не смог открыть файл (повреждён или неподдерживаемый формат)".to_string(),
            )
        })?
        .map_err(AudioError::Load)?;
        self.finish_sink(source, vol)
    }

    /// Builds a Sink starting from a validated ADTS or MP3 frame boundary using `OffsetFile`
    /// so format probe rewinds stay anchored on that frame instead of byte `0`.
    fn build_sink_at_byte_offset(
        &mut self,
        path: &std::path::Path,
        byte_off: u64,
        is_mp3: bool,
        vol: Volume,
    ) -> Result<Sink, AudioError> {
        let open_res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if is_mp3 {
                mp4_source::Mp4Source::open_mp3_at(path, byte_off)
            } else {
                mp4_source::Mp4Source::open_adts_at(path, byte_off)
            }
        }))
        .map_err(|_| {
            AudioError::Load(
                "декодер не смог открыть файл после перемотки (повреждён или неподдерживаемый формат)"
                    .to_string(),
            )
        })?
        .map_err(AudioError::Load)?;
        self.finish_sink(open_res, vol)
    }

    /// Wraps a decoded source in the EQ chain and hands it to a fresh sink.
    fn finish_sink<S>(&mut self, source: S, vol: Volume) -> Result<Sink, AudioError>
    where
        S: Source<Item = i16> + Send + 'static,
    {
        let rate = source.sample_rate();
        let ch = source.channels();
        if !(4_000..=768_000).contains(&rate) || !(1..=8).contains(&ch) {
            return Err(AudioError::Load(format!(
                "некорректные параметры аудиопотока ({rate} Hz, {ch} ch)"
            )));
        }
        if self.duration_sec <= 0.0 {
            if let Some(d) = source
                .total_duration()
                .map(|d| d.as_secs_f64())
                .filter(|d| d.is_finite() && *d > 0.0)
            {
                self.duration_sec = d;
            }
        }
        let source = EqSource::new(source.convert_samples::<f32>(), self.eq_gains.clone(), vol);
        let handle = self.ensure_stream()?;
        let sink = Sink::try_new(handle).map_err(|e| AudioError::Device(e.to_string()))?;
        // Sink stays at 1.0: amplitude is entirely controlled by Volume inside EqSource.
        sink.set_volume(1.0);
        sink.append(source);
        Ok(sink)
    }

    /// Starts the next track on a second sink at volume 0 and hands the current sink
    /// off to `crossfade` to fade out — both ramp on the next few `tick()` calls.
    /// `target_volume` is the caller's already fully-computed effective volume (user
    /// volume × that track's loudness-normalization gain), since only the caller (the
    /// UI layer, via `effective_volume`) knows the next track's `gain_db`.
    pub fn start_crossfade(
        &mut self,
        path_or_url: &str,
        track_id: &str,
        target_volume: f32,
        duration: Duration,
    ) -> Result<(), AudioError> {
        let new_vol = Volume::new(0.0); // fades in to target_volume
        self.duration_sec = 0.0;
        let new_sink = self.build_sink(path_or_url, new_vol.clone())?;
        if self.duration_sec <= 0.0
            || adts::is_adts(std::path::Path::new(path_or_url))
            || mp3_seek::is_mp3(std::path::Path::new(path_or_url))
        {
            if let Some(d) = probe_file_duration_sec(std::path::Path::new(path_or_url)) {
                self.duration_sec = d;
            }
        }
        new_sink.set_speed(self.playback_rate);
        new_sink.play();

        if let Some(old_sink) = self.sink.take() {
            let outgoing_base = self.vol.get();
            self.crossfade = Some(CrossfadeState {
                outgoing: old_sink,
                outgoing_vol: self.vol.clone(),
                outgoing_base,
                started_at: Instant::now(),
                duration,
                target_volume,
            });
        }

        self.vol = new_vol;
        self.sink = Some(new_sink);
        self.reset_position_tracking();
        if self.current_path.as_deref() != Some(path_or_url) {
            self.seek_cache = None;
        }
        self.current_track_id = Some(track_id.to_string());
        self.current_path = Some(path_or_url.to_string());
        self.volume = target_volume;
        Ok(())
    }

    /// Device names as reported by cpal (e.g. `"Speakers (Realtek)"` or a
    /// Bluetooth headset's own name) — anything already paired/connected at the
    /// OS level shows up here like any other output. No Bluetooth pairing/
    /// discovery is done here; that stays Windows' own job.
    pub fn list_output_devices() -> Vec<String> {
        let host = rodio::cpal::default_host();
        match host.output_devices() {
            Ok(devices) => devices.filter_map(|d| d.name().ok()).collect(),
            Err(_) => Vec::new(),
        }
    }

    /// Name of the current OS default audio output device as reported by cpal,
    /// or `None` when no default output endpoint is currently available.
    pub fn default_output_device_name() -> Option<String> {
        let host = rodio::cpal::default_host();
        host.default_output_device()?.name().ok()
    }

    /// Reopens playback on the current OS default output device, preserving the
    /// loaded track, position, playback rate, EQ, volume, and play/pause state.
    pub fn reopen_default_output_device(&mut self) -> Result<(), AudioError> {
        let (stream, stream_handle) =
            OutputStream::try_default().map_err(|e| AudioError::Device(e.to_string()))?;
        self.adopt_stream(stream, stream_handle)
    }

    /// Switches playback to a different output device by name (from
    /// `list_output_devices`) — rebuilds the underlying stream on that device and,
    /// if a track is loaded, recreates the sink on it at the same position and
    /// play/pause state, so switching to a Bluetooth headset mid-track doesn't
    /// stop playback.
    pub fn set_output_device(&mut self, device_name: &str) -> Result<(), AudioError> {
        let host = rodio::cpal::default_host();
        let device = host
            .output_devices()
            .map_err(|e| AudioError::Device(e.to_string()))?
            .find(|d| d.name().map(|n| n == device_name).unwrap_or(false))
            .ok_or_else(|| AudioError::Device(format!("устройство «{device_name}» не найдено")))?;

        let (stream, stream_handle) =
            OutputStream::try_from_device(&device).map_err(|e| AudioError::Device(e.to_string()))?;
        self.adopt_stream(stream, stream_handle)
    }

    /// Moves playback onto an already-opened output stream, rebuilding the sink at
    /// the current position and play/pause state. Shared by the explicit device
    /// switch and by the device-loss watchdog.
    fn adopt_stream(
        &mut self,
        stream: OutputStream,
        stream_handle: OutputStreamHandle,
    ) -> Result<(), AudioError> {
        let resume = self
            .sink
            .as_ref()
            .map(|s| (safe_duration_from_secs_f64(self.state().position_sec), !s.is_paused()));

        // Stop & drop the old sink before swapping the OS output stream so the old
        // device stops immediately and never overlaps while rebuilding on the new one.
        if let Some(old_sink) = self.sink.take() {
            old_sink.pause();
            drop(old_sink);
        }
        self._stream = Some(stream);
        self.stream_handle = Some(stream_handle);
        // A half-finished fade can't be carried across streams, so drop it and let
        // the new device start fresh on the incoming track.
        self.crossfade = None;
        self.reset_position_tracking();

        if let Some(path) = self.current_path.clone() {
            let new_vol = Volume::new(self.volume);
            let new_sink = self.build_sink(&path, new_vol.clone())?;
            new_sink.set_speed(self.playback_rate);
            new_sink.pause();
            self.vol = new_vol;
            self.sink = Some(new_sink);
            if let Some((pos, was_playing)) = resume {
                if pos > Duration::from_millis(50) {
                    let target_sec = pos.as_secs_f64();
                    if !self.seek_checking_result(target_sec, was_playing) {
                        // Last-resort retry with slight backoff so device recovery never
                        // silently restarts from 0:00 on a transient container seek hiccup.
                        let mut recovered = false;
                        for delta in [0.5, 1.5, 3.0] {
                            let alt = (target_sec - delta).max(0.0);
                            if alt > 0.05 && self.seek_checking_result(alt, was_playing) {
                                recovered = true;
                                break;
                            }
                        }
                        if !recovered {
                            eprintln!(
                                "audio: adopt_stream could not seek back to {target_sec:.2}s; resuming from start"
                            );
                            if let Some(s) = self.sink.as_ref() {
                                if was_playing {
                                    s.play();
                                } else {
                                    s.pause();
                                }
                            }
                        }
                    }
                } else if let Some(s) = self.sink.as_ref() {
                    if was_playing {
                        s.play();
                    } else {
                        s.pause();
                    }
                }
                self.last_pos = self.sink.as_ref().map(|s| s.get_pos()).unwrap_or(Duration::ZERO);
            }
        }
        self.stalled_since = None;
        Ok(())
    }

    fn active_pending_seek_pos(&self, sink: &Sink, raw_sink_pos: Duration) -> Option<f64> {
        let (when, expected_sink_pos, media_pos) = self.pending_seek?;
        let active = sink.is_paused()
            || (when.elapsed() < Duration::from_millis(400)
                && raw_sink_pos.abs_diff(expected_sink_pos) > Duration::from_millis(200));
        active.then_some(media_pos)
    }

    /// Reopens the output on the current default device when the active one goes
    /// away mid-track. Uses wall-clock stall duration (`>= 1500ms`) rather than tick
    /// counts so 50ms desktop ticks never trigger premature recovery on 200–500ms jitter.
    fn recover_if_device_lost(&mut self) {
        let Some(sink) = self.sink.as_ref() else {
            self.stalled_since = None;
            return;
        };
        let pos = sink.get_pos();
        let waiting_for_seek = self
            .pending_seek
            .is_some_and(|(when, _, _)| when.elapsed() < Duration::from_millis(400));
        // Paused or finished sinks are supposed to sit still — only a sink that
        // believes it is playing can stall.
        if sink.is_paused() || sink.empty() || waiting_for_seek || pos != self.last_pos {
            self.last_pos = pos;
            self.stalled_since = None;
            return;
        }
        let since = *self.stalled_since.get_or_insert_with(Instant::now);
        if since.elapsed() < STALL_DURATION_BEFORE_RECOVERY {
            return;
        }
        // Opening the default device is also the probe: while the OS still has no
        // usable output it fails, and we re-probe on a bounded retry interval.
        match OutputStream::try_default() {
            Ok((stream, handle)) => {
                if let Err(e) = self.adopt_stream(stream, handle) {
                    eprintln!("audio: failed to resume after device loss: {e:?}");
                    self.stalled_since = Some(Instant::now());
                }
            }
            Err(e) => {
                eprintln!("audio: output device unavailable, retrying: {e}");
                let backdated = STALL_DURATION_BEFORE_RECOVERY
                    .saturating_sub(DEVICE_RECOVERY_RETRY_INTERVAL);
                self.stalled_since = Some(
                    Instant::now()
                        .checked_sub(backdated)
                        .unwrap_or_else(Instant::now),
                );
            }
        }
    }

    /// Attempts to seek the active track to `pos_sec` and returns `true` only when the
    /// underlying sink confirmed the seek without draining to EOF or silently resetting to 0:00.
    fn seek_checking_result(&mut self, position_sec: f64, was_playing: bool) -> bool {
        let mut pos_sec = if position_sec.is_finite() {
            position_sec.clamp(0.0, MAX_SEEK_SEC)
        } else {
            0.0
        };
        if self.duration_sec.is_finite() && self.duration_sec > 0.2 {
            // Clamp slightly before EOF so `rodio 0.19` `try_seek` never drives the
            // underlying source past EOF into a drain/TOCTOU race.
            pos_sec = pos_sec.min((self.duration_sec - 0.15).max(0.0));
        } else if self.duration_sec.is_finite() && self.duration_sec > 0.0 {
            pos_sec = pos_sec.min(self.duration_sec);
        }
        let rate = self.playback_rate.max(0.25) as f64;

        if let Some(path_str) = self.current_path.clone() {
            if let Some((byte_off, actual_dur, is_mp3)) =
                self.cached_seek_offset(&path_str, pos_sec)
            {
                let path = std::path::Path::new(&path_str);
                if let Ok(new_sink) =
                    self.build_sink_at_byte_offset(path, byte_off, is_mp3, self.vol.clone())
                {
                    new_sink.set_speed(self.playback_rate);
                    if was_playing {
                        new_sink.play();
                    } else {
                        new_sink.pause();
                    }
                    self.reset_position_tracking();
                    self.base_offset = actual_dur;
                    self.sink = Some(new_sink);
                    return true;
                }
            }
        }

        let sink_target = safe_duration_from_secs_f64(pos_sec / rate);
        if let Some(sink) = &self.sink {
            if !sink.empty() {
                let seek_res = sink.try_seek(sink_target);
                let drained = sink.empty();
                if seek_res.is_ok() && !drained {
                    if was_playing {
                        sink.play();
                    } else {
                        sink.pause();
                    }
                    self.reset_position_tracking();
                    self.pending_seek = Some((Instant::now(), sink_target, pos_sec));
                    self.last_pos = sink_target;
                    return true;
                }
            }
        }

        // Recovery when `try_seek` fails or lands past real VBR/container EOF and drains the Sink:
        // rebuild the sink paused (preventing any brief byte-0 blip before seeking!) and verify
        // stepped backoff seeks succeed instead of silently falling back to 0:00.
        if let Some(path_str) = self.current_path.clone() {
            for backoff_delta in [0.0f64, 1.0, 2.5, 5.0] {
                let backoff_media = (pos_sec - backoff_delta).max(0.0);
                let Ok(new_sink) = self.build_sink(&path_str, self.vol.clone()) else {
                    break;
                };
                new_sink.pause();
                new_sink.set_speed(self.playback_rate);
                let backoff_sink = safe_duration_from_secs_f64(backoff_media / rate);
                let ok = if backoff_media > 0.05 {
                    new_sink.try_seek(backoff_sink).is_ok() && !new_sink.empty()
                } else {
                    !new_sink.empty()
                };
                if ok {
                    if was_playing {
                        new_sink.play();
                    } else {
                        new_sink.pause();
                    }
                    self.reset_position_tracking();
                    self.pending_seek = (backoff_media > 0.05)
                        .then_some((Instant::now(), backoff_sink, backoff_media));
                    self.last_pos = backoff_sink;
                    self.sink = Some(new_sink);
                    return backoff_media > 0.05 || pos_sec <= 0.05;
                }
            }
        }
        false
    }

    /// The output device is going away (Android `AUDIO_BECOMING_NOISY`): pause now
    /// and move to whatever the default output is when playback resumes.
    pub fn pause_for_device_loss(&mut self) {
        self.pause();
        self.reopen_on_play = true;
    }

    /// Resolves `(byte_offset, actual_timestamp, is_mp3)` via a cached compact frame table
    /// keyed by `(path, len, mtime)`, building it once via streaming header scan on first seek.
    fn cached_seek_offset(&mut self, path_str: &str, pos_sec: f64) -> Option<(u64, Duration, bool)> {
        let path = std::path::Path::new(path_str);
        let meta = std::fs::metadata(path).ok()?;
        let key = SeekCacheKey {
            path: path_str.to_string(),
            len: meta.len(),
            mtime: meta.modified().ok(),
        };
        let needs_build = self.seek_cache.as_ref().is_none_or(|c| c.key != key);
        if needs_build {
            let table = if adts::is_adts(path) {
                adts::AdtsIndex::from_path(path)
                    .map(SeekTable::Adts)
                    .unwrap_or(SeekTable::Other)
            } else if mp3_seek::is_mp3(path) {
                mp3_seek::Mp3Index::from_path(path)
                    .map(SeekTable::Mp3)
                    .unwrap_or(SeekTable::Other)
            } else {
                SeekTable::Other
            };
            self.seek_cache = Some(CachedSeekTable { key, table });
        }
        match &self.seek_cache.as_ref()?.table {
            SeekTable::Adts(idx) => idx.seek_offset(pos_sec).map(|(off, dur)| (off, dur, false)),
            SeekTable::Mp3(idx) => idx.seek_offset(pos_sec).map(|(off, dur)| (off, dur, true)),
            SeekTable::Other => None,
        }
    }

    /// Advances any in-progress crossfade's volume ramp. A no-op when nothing is
    /// crossfading — safe (and expected) to call on every tick regardless.
    pub fn tick(&mut self) {
        self.recover_if_device_lost();
        let Some(cf) = self.crossfade.as_ref() else {
            return;
        };
        let elapsed = cf.started_at.elapsed();
        let frac = if cf.duration.is_zero() {
            1.0
        } else {
            (elapsed.as_secs_f32() / cf.duration.as_secs_f32()).clamp(0.0, 1.0)
        };
        // Ramp volumes through the EqSource atomics, not the Sink.
        cf.outgoing_vol.set(cf.outgoing_base * (1.0 - frac));
        self.vol.set(cf.target_volume * frac);
        if frac >= 1.0 {
            // The outgoing `Sink` drops (and stops) right here.
            self.crossfade = None;
        }
    }
}

impl AudioEngine for RodioAudioEngine {
    fn load(&mut self, path_or_url: &str, track_id: &str) -> Result<(), AudioError> {
        // A plain load replaces the track outright — abandon any crossfade in flight
        // rather than let it keep fading against a sink that's about to disappear.
        self.crossfade = None;
        self.reset_position_tracking();
        self.duration_sec = 0.0;
        let new_vol = Volume::new(self.volume);
        let sink = self.build_sink(path_or_url, new_vol.clone())?;
        if self.duration_sec <= 0.0
            || adts::is_adts(std::path::Path::new(path_or_url))
            || mp3_seek::is_mp3(std::path::Path::new(path_or_url))
        {
            if let Some(d) = probe_file_duration_sec(std::path::Path::new(path_or_url)) {
                self.duration_sec = d;
            }
        }
        sink.set_speed(self.playback_rate);
        sink.pause();
        self.vol = new_vol;
        self.sink = Some(sink);
        if self.current_path.as_deref() != Some(path_or_url) {
            self.seek_cache = None;
        }
        self.current_track_id = Some(track_id.to_string());
        self.current_path = Some(path_or_url.to_string());
        Ok(())
    }

    fn play(&mut self) -> Result<(), AudioError> {
        if std::mem::take(&mut self.reopen_on_play) {
            match OutputStream::try_default() {
                Ok((stream, handle)) => {
                    if let Err(e) = self.adopt_stream(stream, handle) {
                        eprintln!("audio: reopen after device loss failed: {e:?}");
                    }
                }
                Err(e) => eprintln!("audio: no output device to reopen: {e}"),
            }
        }
        if let Some((ref mut when, _, _)) = self.pending_seek {
            *when = Instant::now();
        }
        if let Some(sink) = &self.sink {
            sink.play();
            if let Some(cf) = &self.crossfade {
                cf.outgoing.play();
            }
            Ok(())
        } else {
            Err(AudioError::Load("no track loaded".into()))
        }
    }

    fn pause(&mut self) {
        if let Some(sink) = &self.sink {
            sink.pause();
        }
        // Without this the outgoing track would keep fading (and audibly playing) in
        // the background while the UI shows playback as paused.
        if let Some(cf) = &self.crossfade {
            cf.outgoing.pause();
        }
    }

    fn seek(&mut self, position_sec: f64) {
        let was_playing = self
            .sink
            .as_ref()
            .map(|s| !s.is_paused())
            .unwrap_or(false);
        let _ = self.seek_checking_result(position_sec, was_playing);
    }

    fn set_volume(&mut self, volume: f32) {
        self.volume = volume;
        // Write directly to the EqSource's Volume atomic — the audio thread picks
        // it up on the very next sample without a sink rebuild.
        self.vol.set(volume);
    }

    fn set_playback_rate(&mut self, rate: f32, _preserve_pitch: bool) {
        let clean_rate = if rate.is_finite() {
            rate.clamp(0.25, 4.0)
        } else {
            1.0
        };
        if (clean_rate - self.playback_rate).abs() > 1e-6 {
            if let Some(sink) = self.sink.as_ref() {
                let raw_sink_pos = sink.get_pos();
                if let Some(media_pos) = self.active_pending_seek_pos(sink, raw_sink_pos) {
                    if let Some((_, expected_sink_pos, _)) = self.pending_seek {
                        self.rate_sink_anchor = expected_sink_pos;
                        self.rate_media_anchor = media_pos - self.base_offset.as_secs_f64();
                    }
                } else {
                    let cur_media = self.state().position_sec;
                    self.rate_sink_anchor = raw_sink_pos;
                    self.rate_media_anchor = cur_media - self.base_offset.as_secs_f64();
                }
            }
        }
        self.playback_rate = clean_rate;
        if let Some(sink) = &self.sink {
            sink.set_speed(clean_rate);
        }
    }

    fn set_eq(&mut self, bands: &[EqBand]) {
        // Matched by nearest fixed center frequency rather than array position, so a
        // caller passing bands in any order (or omitting one) still lands correctly.
        const CENTERS: [(usize, f32); 3] = [(0, BASS_HZ), (1, MID_HZ), (2, TREBLE_HZ)];
        for band in bands {
            if let Some((slot, _)) = CENTERS
                .iter()
                .min_by(|a, b| {
                    (a.1 - band.frequency_hz).abs().total_cmp(&(b.1 - band.frequency_hz).abs())
                })
                .copied()
            {
                self.eq_gains.set(slot, band.gain_db);
            }
        }
    }

    fn set_crossfade_sec(&mut self, _seconds: f32) {
        // Crossfade is driven explicitly by the caller via `start_crossfade`/`tick`
        // (it needs to pick the *next* track and its per-track volume, which this
        // trait method has no way to receive) — this setter is a no-op by design, not
        // an unfinished stub. See `crates/audio/src/lib.rs`'s `CrossfadeState`.
    }

    fn state(&self) -> PlaybackState {
        let rate = self.playback_rate.max(0.25) as f64;
        let position_sec = self
            .sink
            .as_ref()
            .map(|s| {
                let raw_sink_pos = s.get_pos();
                if let Some(media_pos) = self.active_pending_seek_pos(s, raw_sink_pos) {
                    return media_pos;
                }
                let delta_sink = raw_sink_pos.as_secs_f64() - self.rate_sink_anchor.as_secs_f64();
                (self.base_offset.as_secs_f64() + self.rate_media_anchor + delta_sink * rate)
                    .max(0.0)
            })
            .unwrap_or(0.0);
        PlaybackState {
            // `is_paused()` only reflects an explicit `.pause()` call — a sink whose
            // queued audio has simply run out (track finished on its own) is NOT
            // paused, so it must be checked separately via `.empty()`, or natural
            // end-of-track never gets detected and the queue never auto-advances.
            is_playing: self
                .sink
                .as_ref()
                .map(|s| !s.is_paused() && !s.empty())
                .unwrap_or(false),
            position_sec,
            duration_sec: self.duration_sec,
            volume: self.volume,
            playback_rate: self.playback_rate,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rodio::buffer::SamplesBuffer;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;

    fn idle_engine_with_tone(
        seconds: usize,
        sample_rate: u32,
    ) -> (RodioAudioEngine, impl Iterator<Item = f32>) {
        let mut eng = RodioAudioEngine {
            _stream: None,
            stream_handle: None,
            sink: None,
            current_track_id: Some("test".into()),
            current_path: None,
            seek_cache: None,
            duration_sec: seconds as f64,
            volume: 1.0,
            playback_rate: 1.0,
            base_offset: Duration::ZERO,
            pending_seek: None,
            rate_sink_anchor: Duration::ZERO,
            rate_media_anchor: 0.0,
            eq_gains: EqGains::new(),
            vol: Volume::new(1.0),
            crossfade: None,
            last_pos: Duration::ZERO,
            stalled_since: None,
            reopen_on_play: false,
        };
        let (sink, rx) = Sink::new_idle();
        let samples = vec![0i16; seconds * sample_rate as usize];
        sink.append(SamplesBuffer::new(1, sample_rate, samples));
        sink.pause();
        eng.sink = Some(sink);
        (eng, rx)
    }

    #[test]
    fn pending_seek_guards_against_stale_rodio_get_pos_and_scales_by_rate() {
        let (mut eng, _rx) = idle_engine_with_tone(200, 44_100);
        // Simulate playing sink whose Sink::get_pos() is still 0s right after seek(120.0) at 2.0x.
        eng.playback_rate = 2.0;
        if let Some(s) = &eng.sink {
            s.play();
        }
        eng.pending_seek = Some((Instant::now(), Duration::from_secs(60), 120.0));
        assert!((eng.state().position_sec - 120.0).abs() < 1e-6);

        // Once paused, pending_seek stays authoritative even past 400ms.
        if let Some(s) = &eng.sink {
            s.pause();
        }
        eng.pending_seek = Some((
            Instant::now() - Duration::from_millis(600),
            Duration::from_secs(60),
            120.0,
        ));
        assert!((eng.state().position_sec - 120.0).abs() < 1e-6);

        // With base_offset (ADTS/MP3 OffsetFile seek) at 2.0x and no pending_seek,
        // state() reports base_offset + raw_sink_pos * rate.
        eng.pending_seek = None;
        eng.base_offset = Duration::from_secs(90);
        assert!((eng.state().position_sec - 90.0).abs() < 1e-6);
    }

    #[test]
    fn seek_and_speed_scaling_converge_with_live_sink_consumer() {
        let mut eng = RodioAudioEngine {
            _stream: None,
            stream_handle: None,
            sink: None,
            current_track_id: Some("live".into()),
            current_path: None,
            seek_cache: None,
            duration_sec: 200.0,
            volume: 1.0,
            playback_rate: 2.0,
            base_offset: Duration::ZERO,
            pending_seek: None,
            rate_sink_anchor: Duration::ZERO,
            rate_media_anchor: 0.0,
            eq_gains: EqGains::new(),
            vol: Volume::new(1.0),
            crossfade: None,
            last_pos: Duration::ZERO,
            stalled_since: None,
            reopen_on_play: false,
        };
        let (sink, mut rx) = Sink::new_idle();
        let samples = vec![0i16; 200 * 44_100];
        sink.append(SamplesBuffer::new(1, 44_100, samples));
        sink.set_speed(2.0);
        sink.play();
        eng.sink = Some(sink);

        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = Arc::clone(&stop);
        let consumer = std::thread::spawn(move || {
            while !stop_bg.load(Ordering::Relaxed) {
                for _ in 0..512 {
                    if rx.next().is_none() {
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(2));
            }
        });

        // Seek to 120s media time while playing at 2.0x speed.
        eng.seek(120.0);
        // Immediately after seek (before or around 5ms periodic_access), state() must report ~120s.
        let p_imm = eng.state().position_sec;
        assert!(
            (p_imm - 120.0).abs() < 1.0,
            "immediate post-seek position should be ~120s, got {p_imm}"
        );

        // Wait > 30ms so Sink's 5ms periodic_access updates get_pos() to ~60s sink time.
        std::thread::sleep(Duration::from_millis(35));
        let p_settled = eng.state().position_sec;
        assert!(
            (119.5..=123.0).contains(&p_settled),
            "settled post-seek media position at 2.0x should be ~120s (not 60s or 240s), got {p_settled}"
        );

        // Switching playback rate mid-track back to 1.0x must not cause position_sec to halve.
        let before_rate_switch = eng.state().position_sec;
        eng.set_playback_rate(1.0, true);
        let after_rate_switch = eng.state().position_sec;
        assert!(
            (after_rate_switch - before_rate_switch).abs() < 0.5,
            "speed change must not jump position: before={before_rate_switch}, after={after_rate_switch}"
        );

        stop.store(true, Ordering::Relaxed);
        let _ = consumer.join();
    }

    #[test]
    fn seek_cache_reuses_index_and_invalidates_on_file_change() {
        let (mut eng, _rx) = idle_engine_with_tone(10, 44_100);
        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_seek_cache_{}.aac", std::process::id()));
        let make_adts = |n_frames: usize| -> Vec<u8> {
            let frame_len = 128usize;
            let mut f = vec![0u8; frame_len];
            f[0] = 0xFF;
            f[1] = 0xF1;
            f[2] = (1 << 6) | (4 << 2);
            f[3] = (2 << 6) | (((frame_len >> 11) & 0x03) as u8);
            f[4] = ((frame_len >> 3) & 0xFF) as u8;
            f[5] = (((frame_len & 0x07) << 5) as u8) | 0x1F;
            f[6] = 0xFC;
            let mut out = Vec::with_capacity(n_frames * frame_len);
            for _ in 0..n_frames {
                out.extend_from_slice(&f);
            }
            out
        };

        let path_str = path.to_string_lossy().to_string();
        std::fs::write(&path, make_adts(120)).unwrap();

        let first = eng.cached_seek_offset(&path_str, 1.0).unwrap();
        assert!(!first.2); // ADTS (is_mp3 == false)
        assert!(matches!(eng.seek_cache.as_ref().map(|c| &c.table), Some(SeekTable::Adts(_))));
        let second = eng.cached_seek_offset(&path_str, 1.0).unwrap();
        assert_eq!(first, second);

        // Overwrite with a longer file -> (path, len, mtime) key changes and cache refreshes.
        std::fs::write(&path, make_adts(240)).unwrap();
        let before_end = eng.cached_seek_offset(&path_str, 10.0).unwrap();
        // With 240 frames (len - 55 = 185), offset is 185 * 128 (vs 65 * 128 for 120 frames).
        assert_eq!(before_end.0, 185 * 128);

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn seek_clamps_extreme_and_non_finite_targets_without_panic() {
        // 1) With known duration (10s), extreme targets clamp safely inside (duration - 0.15s)
        //    so repeated extreme seeks never drive rodio 0.19 past EOF into a drain deadlock.
        let (mut eng, mut rx) = idle_engine_with_tone(10, 44_100);
        if let Some(s) = &eng.sink {
            s.play();
        }
        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = Arc::clone(&stop);
        let consumer = std::thread::spawn(move || {
            while !stop_bg.load(Ordering::Relaxed) {
                for _ in 0..512 {
                    if rx.next().is_none() {
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(1));
            }
        });
        for bad in [f64::MAX, 1e308, f64::INFINITY, f64::NEG_INFINITY, f64::NAN, -50.0] {
            eng.seek(bad);
            let p = eng.state().position_sec;
            assert!(p.is_finite() && p <= 10.0, "expected clamped finite position, got {p}");
        }
        stop.store(true, Ordering::Relaxed);
        let _ = consumer.join();

        // 2) With duration_sec == 0.0, single non-finite / negative / extreme seeks never panic.
        for bad in [f64::INFINITY, f64::NEG_INFINITY, f64::NAN, -50.0, f64::MAX] {
            let (mut eng0, mut rx0) = idle_engine_with_tone(10, 44_100);
            eng0.duration_sec = 0.0;
            if let Some(s) = &eng0.sink {
                s.play();
            }
            let stop0 = Arc::new(AtomicBool::new(false));
            let stop0_bg = Arc::clone(&stop0);
            let consumer0 = std::thread::spawn(move || {
                while !stop0_bg.load(Ordering::Relaxed) {
                    for _ in 0..512 {
                        if rx0.next().is_none() {
                            break;
                        }
                    }
                    std::thread::sleep(Duration::from_millis(1));
                }
            });
            eng0.seek(bad);
            assert!(eng0.state().position_sec.is_finite());
            stop0.store(true, Ordering::Relaxed);
            let _ = consumer0.join();
        }

        assert_eq!(safe_duration_from_secs_f64(f64::NAN), Duration::ZERO);
        assert_eq!(safe_duration_from_secs_f64(f64::INFINITY), Duration::ZERO);
        assert_eq!(safe_duration_from_secs_f64(f64::MAX), Duration::ZERO);
        assert_eq!(safe_duration_from_secs_f64(-1.0), Duration::ZERO);
    }

    #[test]
    fn chaos_8_500ms_tick_stall_must_not_trigger_adopt_stream_at_200ms() {
        // win_audio_imp ticks every 50ms. A 500ms jitter stall (10 ticks x 50ms) MUST NOT
        // trigger device-loss recovery / adopt_stream teardown (only >= 1500ms wall-clock!).
        let (mut eng, _rx) = idle_engine_with_tone(60, 44_100);
        if let Some(s) = &eng.sink {
            s.play();
        }
        for tick_idx in 1..=10 {
            std::thread::sleep(Duration::from_millis(50));
            eng.tick();
            assert!(
                eng.sink.is_some() && eng._stream.is_none(),
                "RodioAudioEngine prematurely triggered adopt_stream recovery at tick {tick_idx} (~{}ms < 1500ms)!",
                tick_idx * 50
            );
        }
    }
}
