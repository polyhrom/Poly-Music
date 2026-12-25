//! 3-band EQ (bass/mid/treble) as a cascade of RBJ "peaking" biquad filters, wrapped
//! around any `f32` rodio `Source`. Frequencies are fixed (only gain is user-facing —
//! see `RodioAudioEngine::set_eq`); that means the frequency-dependent trig only needs
//! computing once per band, not per sample, and live slider drags just update a target
//! gain the audio thread picks up lock-free.
//!
//! Volume control and a tanh soft-limiter also live here instead of in the Sink:
//!   1. Keeps the entire gain-staging chain before the samples reach cpal/the OS mixer.
//!   2. `tanh(x * v)` is transparent at normal levels (≈ linear for |x·v| ≪ 1) and
//!      provides smooth saturation instead of hard digital clipping when v > 1.0.
//!      Verified by ear is not an option in this environment (no speakers) — verified
//!      instead in `tests` below by feeding a sine wave at each band's own frequency
//!      through the filter and checking the output amplitude actually moves the direction
//!      (and roughly the magnitude) the gain implies, which is the property that matters:
//!      "turning bass up makes the bass louder."

use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;

use rodio::Source;

pub const BASS_HZ: f32 = 100.0;
pub const MID_HZ: f32 = 1_000.0;
pub const TREBLE_HZ: f32 = 8_000.0;
const Q: f32 = 1.0;
const BAND_COUNT: usize = 3;
const BAND_FREQS: [f32; BAND_COUNT] = [BASS_HZ, MID_HZ, TREBLE_HZ];

// ---------------------------------------------------------------------------
// Shared, lock-free gain state

/// Shared, lock-free EQ gain state (dB, one per band) — cheap to read every sample
/// from the audio thread, cheap to write occasionally from the UI thread.
#[derive(Clone)]
pub struct EqGains(Arc<[AtomicU32; BAND_COUNT]>);

impl EqGains {
    pub fn new() -> Self {
        Self(Arc::new(std::array::from_fn(|_| AtomicU32::new(0f32.to_bits()))))
    }

    pub fn set(&self, band: usize, gain_db: f32) {
        let clean = sanitize_gain_db(gain_db);
        if let Some(slot) = self.0.get(band) {
            slot.store(clean.to_bits(), Ordering::Relaxed);
        }
    }

    fn get(&self, band: usize) -> f32 {
        f32::from_bits(self.0[band].load(Ordering::Relaxed))
    }
}

impl Default for EqGains {
    fn default() -> Self {
        Self::new()
    }
}

// ---------------------------------------------------------------------------
// Shared, lock-free volume

/// Shared, lock-free user volume (linear, 0.0 … ∞) stored as f32 bits.
/// Kept separate from `EqGains` so crossfades can ramp it per-sink independently.
#[derive(Clone)]
pub struct Volume(Arc<AtomicU32>);

impl Volume {
    pub fn new(initial: f32) -> Self {
        let clean = if initial.is_finite() && initial >= 0.0 { initial } else { 0.0 };
        Self(Arc::new(AtomicU32::new(clean.to_bits())))
    }

    pub fn set(&self, v: f32) {
        let clean = if v.is_finite() && v >= 0.0 { v } else { 0.0 };
        self.0.store(clean.to_bits(), Ordering::Relaxed);
    }

    pub fn get(&self) -> f32 {
        f32::from_bits(self.0.load(Ordering::Relaxed))
    }
}

// ---------------------------------------------------------------------------
// Biquad filter

/// RBJ cookbook peaking-EQ biquad, Direct Form I. `w0`/`cos_w0`/`alpha` depend only on
/// frequency+Q (fixed here), so they're computed once; `recompute` (cheap) reruns only
/// when this band's gain actually changed since the last sample.
const MAX_EQ_GAIN_DB: f32 = 24.0;

#[inline]
fn sanitize_gain_db(gain_db: f32) -> f32 {
    if gain_db.is_finite() {
        gain_db.clamp(-MAX_EQ_GAIN_DB, MAX_EQ_GAIN_DB)
    } else {
        0.0
    }
}

struct Biquad {
    bypass: bool,
    cos_w0: f32,
    alpha: f32,
    last_gain_db: f32,
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    // Direct Form I state, per channel (interleaved samples cycle through channels).
    x1: Vec<f32>,
    x2: Vec<f32>,
    y1: Vec<f32>,
    y2: Vec<f32>,
}

impl Biquad {
    fn new(freq_hz: f32, sample_rate: u32, channels: usize) -> Self {
        let ch = channels.max(1);
        let bypass_input = sample_rate == 0
            || !freq_hz.is_finite()
            || freq_hz <= 0.0
            || freq_hz >= sample_rate as f32 * 0.48;
        let (bypass, cos_w0, alpha) = if bypass_input {
            (true, 1.0, 0.0)
        } else {
            let w0 = 2.0 * std::f32::consts::PI * freq_hz / sample_rate as f32;
            let cos_w0 = w0.cos();
            let alpha = w0.sin() / (2.0 * Q);
            if !cos_w0.is_finite() || !alpha.is_finite() || alpha <= 0.0 {
                (true, 1.0, 0.0)
            } else {
                (false, cos_w0, alpha)
            }
        };
        let mut biquad = Biquad {
            bypass,
            cos_w0,
            alpha,
            last_gain_db: if bypass { 0.0 } else { f32::NAN },
            b0: 1.0,
            b1: 0.0,
            b2: 0.0,
            a1: 0.0,
            a2: 0.0,
            x1: vec![0.0; ch],
            x2: vec![0.0; ch],
            y1: vec![0.0; ch],
            y2: vec![0.0; ch],
        };
        biquad.recompute(0.0);
        biquad
    }

    fn set_unity_bypass(&mut self) {
        self.b0 = 1.0;
        self.b1 = 0.0;
        self.b2 = 0.0;
        self.a1 = 0.0;
        self.a2 = 0.0;
    }

    fn recompute(&mut self, gain_db: f32) {
        if self.bypass {
            return;
        }
        let gain_db = sanitize_gain_db(gain_db);
        if gain_db == self.last_gain_db {
            return;
        }
        self.last_gain_db = gain_db;
        let a = 10f32.powf(gain_db / 40.0);
        if !a.is_finite() || a <= 0.0 {
            self.set_unity_bypass();
            return;
        }
        let b0 = 1.0 + self.alpha * a;
        let b1 = -2.0 * self.cos_w0;
        let b2 = 1.0 - self.alpha * a;
        let a0 = 1.0 + self.alpha / a;
        let a1 = -2.0 * self.cos_w0;
        let a2 = 1.0 - self.alpha / a;
        if !a0.is_finite() || a0.abs() < 1e-6 {
            self.set_unity_bypass();
            return;
        }
        let nb0 = b0 / a0;
        let nb1 = b1 / a0;
        let nb2 = b2 / a0;
        let na1 = a1 / a0;
        let na2 = a2 / a0;
        if nb0.is_finite()
            && nb1.is_finite()
            && nb2.is_finite()
            && na1.is_finite()
            && na2.is_finite()
        {
            self.b0 = nb0;
            self.b1 = nb1;
            self.b2 = nb2;
            self.a1 = na1;
            self.a2 = na2;
        } else {
            self.set_unity_bypass();
        }
    }

    fn reset(&mut self) {
        for buf in [&mut self.x1, &mut self.x2, &mut self.y1, &mut self.y2] {
            buf.fill(0.0);
        }
    }

    fn process(&mut self, channel: usize, gain_db: f32, x0: f32) -> f32 {
        if !x0.is_finite() {
            return 0.0;
        }
        if self.bypass {
            return x0;
        }
        self.recompute(gain_db);
        let y0 = self.b0 * x0 + self.b1 * self.x1[channel] + self.b2 * self.x2[channel]
            - self.a1 * self.y1[channel]
            - self.a2 * self.y2[channel];
        if !y0.is_finite() {
            self.x1[channel] = 0.0;
            self.x2[channel] = 0.0;
            self.y1[channel] = 0.0;
            self.y2[channel] = 0.0;
            return x0;
        }
        self.x2[channel] = self.x1[channel];
        self.x1[channel] = x0;
        self.y2[channel] = self.y1[channel];
        self.y1[channel] = y0;
        y0
    }
}

// ---------------------------------------------------------------------------
// EqSource — EQ + volume + tanh soft-limiter in one rodio Source wrapper

/// Wraps a decoder source and applies:
///
/// ```text
/// decoder → EQ biquads → × volume → tanh soft-limiter → cpal
/// ```
///
/// Keeping volume multiplication and the limiter inside this source (rather than
/// using `Sink::set_volume`) means the signal is already bounded before it reaches
/// cpal/the OS mixer. At volumes ≤ 1.0 the limiter is essentially transparent
/// (`tanh(x) ≈ x` for |x| ≪ 1). Above 1.0 it saturates smoothly:
/// - 2.0× → peaks at `tanh(2.0) = 0.964`  (gentle warmth, no crackle)
/// - 3.0× → peaks at `tanh(3.0) = 0.995`  (loud but not distorted)
///
/// The Sink must be kept at `1.0`; crossfade drives the `Volume` atomic directly.
pub struct EqSource<S> {
    inner: S,
    gains: EqGains,
    pub volume: Volume,
    bands: [Biquad; BAND_COUNT],
    channels: u16,
    channel_pos: usize,
    beat: BeatDetector,
}

/// Bumped on every detected bass hit of whatever is playing; the phone UI polls it
/// to pulse its background. Wraps around — readers only compare for change.
pub static BEATS: AtomicU32 = AtomicU32::new(0);

/// How hard the bass is hitting right now, 0.0–1.0 (f32 bits): the fast bass
/// envelope against the slow one, so it is loudness-independent. Published every
/// ~10 ms from the audio thread; the phone UI makes its live background breathe
/// with it.
pub static BASS_LEVEL: AtomicU32 = AtomicU32::new(0);

/// Cheap kick/bass onset detector: one-pole low-pass (~150 Hz) on the first
/// channel, a fast (~15 ms) and a slow (~1 s) energy envelope; a hit is the fast one
/// jumping well above the slow one, at most ~4 per second. A few multiplies per
/// frame, no allocation, no locks — safe on the audio thread.
struct BeatDetector {
    lp: f32,
    fast: f32,
    slow: f32,
    k_lp: f32,
    k_fast: f32,
    k_slow: f32,
    gap: u32,
    holdoff: u32,
    /// This detector's own count (tests read it; the UI reads the shared `BEATS`).
    hits: u32,
    /// Samples since `BASS_LEVEL` was last published.
    tick: u32,
    publish_every: u32,
}

impl BeatDetector {
    fn new(sample_rate: u32) -> Self {
        let sr = sample_rate.max(1) as f32;
        let coef = |sec: f32| 1.0 - (-1.0 / (sec * sr)).exp();
        Self {
            lp: 0.0,
            fast: 0.0,
            slow: 0.0,
            k_lp: 1.0 - (-2.0 * std::f32::consts::PI * 150.0 / sr).exp(),
            k_fast: coef(0.015),
            k_slow: coef(1.0),
            gap: 0,
            holdoff: (sr * 0.22) as u32,
            hits: 0,
            tick: 0,
            publish_every: ((sr * 0.01) as u32).max(1),
        }
    }

    #[inline]
    fn feed(&mut self, x: f32) {
        if !x.is_finite() {
            return;
        }
        self.lp += (x - self.lp) * self.k_lp;
        let e = self.lp * self.lp;
        self.fast += (e - self.fast) * self.k_fast;
        self.slow += (e - self.slow) * self.k_slow;
        self.gap = self.gap.saturating_add(1);
        self.tick += 1;
        if self.tick >= self.publish_every {
            self.tick = 0;
            let ratio = (self.fast / (self.slow + 1e-9)).sqrt();
            let level = if self.slow < 1e-6 { 0.0 } else { ((ratio - 0.9) / 1.1).clamp(0.0, 1.0) };
            BASS_LEVEL.store(level.to_bits(), Ordering::Relaxed);
        }
        if self.gap > self.holdoff && self.fast > self.slow * 1.55 && self.fast > 1.5e-4 {
            self.gap = 0;
            self.hits = self.hits.wrapping_add(1);
            BEATS.fetch_add(1, Ordering::Relaxed);
        }
    }

    fn reset(&mut self) {
        self.lp = 0.0;
        self.fast = 0.0;
        self.slow = 0.0;
    }
}

impl<S> EqSource<S>
where
    S: Source<Item = f32>,
{
    pub fn new(inner: S, gains: EqGains, volume: Volume) -> Self {
        let channels = inner.channels();
        let sample_rate = inner.sample_rate();
        let bands = BAND_FREQS.map(|freq| Biquad::new(freq, sample_rate, channels as usize));
        Self { inner, gains, volume, bands, channels, channel_pos: 0, beat: BeatDetector::new(sample_rate) }
    }
}

impl<S> Iterator for EqSource<S>
where
    S: Source<Item = f32>,
{
    type Item = f32;

    fn next(&mut self) -> Option<f32> {
        let sample = self.inner.next()?;
        let channel = self.channel_pos;
        self.channel_pos = (self.channel_pos + 1) % self.channels.max(1) as usize;
        if channel == 0 {
            self.beat.feed(sample);
        }
        let mut x = sample;
        for (band_idx, band) in self.bands.iter_mut().enumerate() {
            x = band.process(channel, self.gains.get(band_idx), x);
        }
        // Volume then tanh soft-limit.
        Some((x * self.volume.get()).tanh())
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        self.inner.size_hint()
    }
}

impl<S> Source for EqSource<S>
where
    S: Source<Item = f32>,
{
    fn current_frame_len(&self) -> Option<usize> {
        self.inner.current_frame_len()
    }

    fn channels(&self) -> u16 {
        self.inner.channels()
    }

    fn sample_rate(&self) -> u32 {
        self.inner.sample_rate()
    }

    fn total_duration(&self) -> Option<std::time::Duration> {
        self.inner.total_duration()
    }

    /// Without this override, `Source::try_seek`'s default (`Err(NotSupported)`) wins
    /// even though the wrapped decoder itself can seek fine — the scrub bar would
    /// silently stop working the moment a track got wrapped in an `EqSource`.
    fn try_seek(&mut self, pos: std::time::Duration) -> Result<(), rodio::source::SeekError> {
        self.inner.try_seek(pos)?;
        // Clears the filters' state so the sample right after a seek doesn't get
        // blended with whatever was in the pipeline from a completely different part
        // of the track (a faint click/pop otherwise).
        for band in &mut self.bands {
            band.reset();
        }
        self.beat.reset();
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Tests

#[cfg(test)]
mod tests {
    use super::*;
    use rodio::source::SineWave;

    fn rms(samples: impl Iterator<Item = f32>) -> f32 {
        let mut sum_sq = 0.0f64;
        let mut n = 0u32;
        for s in samples {
            sum_sq += (s as f64) * (s as f64);
            n += 1;
        }
        ((sum_sq / n.max(1) as f64).sqrt()) as f32
    }

    fn unity_volume() -> Volume {
        Volume::new(1.0)
    }

    /// A low-amplitude (0.3) sine, generated directly rather than via rodio's
    /// full-scale `SineWave`, so a +12dB boost (~4x) can't clip against the output
    /// clamp and mask the very effect the test is checking for.
    fn quiet_sine(freq: f32, sample_rate: u32, seconds: f32) -> rodio::buffer::SamplesBuffer<f32> {
        let n = (sample_rate as f32 * seconds) as usize;
        let samples: Vec<f32> = (0..n)
            .map(|i| 0.3 * (2.0 * std::f32::consts::PI * freq * i as f32 / sample_rate as f32).sin())
            .collect();
        rodio::buffer::SamplesBuffer::new(1, sample_rate, samples)
    }

    /// A sine at a band's own frequency should come out louder when that band's gain
    /// is boosted, and quieter when cut — the whole point of an EQ.
    #[test]
    fn boosting_a_band_raises_energy_at_its_frequency() {
        let gains = EqGains::new();
        let flat_rms = rms(EqSource::new(quiet_sine(BASS_HZ, 44_100, 0.25), gains.clone(), unity_volume()));

        gains.set(0, 12.0);
        let boosted_rms = rms(EqSource::new(quiet_sine(BASS_HZ, 44_100, 0.25), gains.clone(), unity_volume()));

        assert!(
            boosted_rms > flat_rms * 1.5,
            "boosted RMS {boosted_rms} should clear flat RMS {flat_rms} by a wide margin at +12dB"
        );
    }

    #[test]
    fn cutting_a_band_lowers_energy_at_its_frequency() {
        let gains = EqGains::new();
        let flat_rms = rms(EqSource::new(quiet_sine(TREBLE_HZ, 44_100, 0.25), gains.clone(), unity_volume()));

        gains.set(2, -12.0);
        let cut_rms = rms(EqSource::new(quiet_sine(TREBLE_HZ, 44_100, 0.25), gains.clone(), unity_volume()));

        assert!(
            cut_rms < flat_rms * 0.7,
            "cut RMS {cut_rms} should drop well below flat RMS {flat_rms} at -12dB"
        );
    }

    /// 0dB on every band, volume 1.0 → output ≈ tanh(input), which for small |x|
    /// is ≈ x. For a full-scale SineWave the tanh introduces a tiny amount of harmonic
    /// content, so we only assert it's within 5% of unity rather than epsilon.
    #[test]
    fn zero_gain_unity_volume_is_near_unity() {
        let gains = EqGains::new();
        let input: Vec<f32> = SineWave::new(MID_HZ).take(2_000).collect();
        // Feed at 0.1 amplitude so tanh(x) ≈ x within floating-point noise.
        let quiet: Vec<f32> = input.iter().map(|x| x * 0.1).collect();
        let mut source = EqSource::new(
            rodio::buffer::SamplesBuffer::new(1, 44_100, quiet.clone()),
            gains,
            unity_volume(),
        );
        let output: Vec<f32> = (&mut source).collect();
        for (i, o) in quiet.iter().zip(output.iter()) {
            assert!((i - o).abs() < 0.01, "expected near-unity at 0dB vol=1: in={i} out={o}");
        }
    }

    /// At 3× volume a full-scale sine would hard-clip to a square wave at ±1.0.
    /// With tanh it saturates smoothly — the output peak must stay below 1.0 and
    /// the output must be strictly louder than at 1× (limiter doesn't attenuate quiet).
    #[test]
    fn tanh_prevents_hard_clipping_at_high_volume() {
        let gains = EqGains::new();
        let sine: Vec<f32> = SineWave::new(MID_HZ).take(4_000).collect();
        let buf = || rodio::buffer::SamplesBuffer::new(1, 44_100, sine.clone());

        let vol1 = Volume::new(1.0);
        let rms1 = rms(EqSource::new(buf(), gains.clone(), vol1));

        let vol3 = Volume::new(3.0);
        let mut loud = EqSource::new(buf(), gains.clone(), vol3);
        let samples3: Vec<f32> = (&mut loud).collect();

        let max3 = samples3.iter().cloned().fold(0.0f32, f32::max);
        assert!(max3 < 1.0, "tanh must keep output below 1.0 at 3× volume, got {max3}");

        let rms3 = rms(samples3.into_iter());
        assert!(rms3 > rms1, "3× volume must be louder than 1× (rms1={rms1} rms3={rms3})");
    }

    /// A 120 BPM kick (decaying 55 Hz bursts every 0.5 s) gives about two hits per
    /// second; silence gives none. Reads the detector's own count — `BEATS` is shared
    /// with other tests running in parallel.
    #[test]
    fn beat_detector_counts_kicks() {
        let sr = 44_100u32;
        let mut d = BeatDetector::new(sr);
        for i in 0..(sr * 4) {
            let t = (i % (sr / 2)) as f32 / sr as f32;
            let x = (2.0 * std::f32::consts::PI * 55.0 * t).sin() * (-t * 18.0).exp() * 0.8;
            d.feed(x);
        }
        let hits = d.hits;
        assert!((6..=9).contains(&hits), "expected ~8 hits in 4 s at 120 BPM, got {hits}");

        let mut quiet = BeatDetector::new(sr);
        for _ in 0..sr * 2 {
            quiet.feed(0.0);
        }
        assert_eq!(quiet.hits, 0);
    }

    #[test]
    fn biquad_bypasses_at_nyquist_low_sample_rates_and_zero_sr() {
        for sr in [8_000u32, 11_025, 12_000, 16_000] {
            let gains = EqGains::new();
            // Previously -14.5 dB at 12 kHz drove TREBLE_HZ=8000 poles outside unit circle -> NaN/Inf.
            gains.set(2, -14.5);
            gains.set(0, 6.0);
            let mut src = EqSource::new(quiet_sine(MID_HZ, sr, 0.2), gains.clone(), unity_volume());
            let out: Vec<f32> = (&mut src).collect();
            assert!(!out.is_empty());
            assert!(out.iter().all(|s| s.is_finite()), "non-finite output at sr={sr}");
            let r = rms(out.into_iter());
            assert!(r > 0.1 && r < 0.9, "unexpected RMS {r} at sr={sr}");
        }

        // Direct Biquad test for sr == 0 and freq >= sr * 0.48.
        let mut zero_sr = Biquad::new(TREBLE_HZ, 0, 2);
        assert!(zero_sr.bypass);
        assert_eq!(zero_sr.process(0, 12.0, 0.25), 0.25);

        let mut nyquist = Biquad::new(TREBLE_HZ, 16_000, 1);
        assert!(nyquist.bypass);
        for _ in 0..500 {
            let y = nyquist.process(0, -14.5, 0.5);
            assert!(y.is_finite());
            assert_eq!(y, 0.5);
        }
    }

    #[test]
    fn eq_sanitizes_nan_inf_and_extreme_gains() {
        let gains = EqGains::new();
        gains.set(0, f32::NAN);
        gains.set(1, f32::INFINITY);
        gains.set(2, f32::NEG_INFINITY);
        let mut src = EqSource::new(quiet_sine(MID_HZ, 44_100, 0.1), gains.clone(), unity_volume());
        let out: Vec<f32> = (&mut src).collect();
        assert!(!out.is_empty());
        assert!(out.iter().all(|s| s.is_finite()));
        assert!(rms(out.into_iter()) > 0.05);

        // Extreme out-of-range gain clamps cleanly rather than blowing up.
        let mut bq = Biquad::new(MID_HZ, 44_100, 1);
        for g in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY, 1e30, -1e30] {
            let y = bq.process(0, g, 0.25);
            assert!(y.is_finite(), "non-finite output for gain {g}");
        }
    }
}
