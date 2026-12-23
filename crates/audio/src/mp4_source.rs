//! A gapless-free symphonia decoder for MP4/M4A containers.
//!
//! rodio 0.19 always probes with `FormatOptions { enable_gapless: true, .. }`, and
//! symphonia's ISO-MP4 reader answers that with `Error::SeekError` on containers it
//! can't rewind for trimming — for example the muxed video+AAC MP4 that YouTube
//! serves for a plain progressive URL. rodio turns that error into
//! `unreachable!("Seek errors should not occur during initialization")`
//! (`decoder/symphonia.rs:44`), i.e. it **aborts the process**.
//!
//! Those files decode perfectly once gapless trimming is off, so MP4 input is
//! decoded here instead of through `rodio::Decoder`: same symphonia codecs, no
//! gapless probe, and the first track whose codec symphonia actually supports —
//! a muxed file's video track is skipped rather than treated as "the" track.

use std::fs::File;
use std::path::Path;
use std::time::Duration;

use rodio::source::SeekError;
use rodio::Source;
use symphonia::core::audio::{AudioBufferRef, SampleBuffer, SignalSpec};
use symphonia::core::codecs::{Decoder, DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, FormatReader, SeekMode, SeekTo};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use symphonia::core::units::Time;

use crate::adts;

/// True when the file starts with an ISO base media header (`....ftyp`), which is
/// what `.m4a`, `.mp4` and `.aac`-named YouTube downloads actually are.
pub fn is_mp4(path: &Path) -> bool {
    use std::io::Read;
    let Ok(mut f) = File::open(path) else { return false };
    let mut head = [0u8; 12];
    if f.read_exact(&mut head).is_err() {
        return false;
    }
    &head[4..8] == b"ftyp"
}

pub struct Mp4Source {
    decoder: Box<dyn Decoder>,
    format: Box<dyn FormatReader>,
    track_id: u32,
    buffer: SampleBuffer<i16>,
    /// Index of the next sample to hand out of `buffer`.
    offset: usize,
    spec: SignalSpec,
    total_duration: Option<Duration>,
}

fn store_decoded(
    buffer: &mut SampleBuffer<i16>,
    spec: &mut SignalSpec,
    offset: &mut usize,
    decoded: AudioBufferRef<'_>,
) -> bool {
    if decoded.capacity() == 0 {
        return false;
    }
    let next_spec = *decoded.spec();
    if next_spec != *spec
        || buffer.capacity() < decoded.capacity() * next_spec.channels.count()
    {
        *buffer = SampleBuffer::<i16>::new(decoded.capacity() as u64, next_spec);
        *spec = next_spec;
    }
    buffer.copy_interleaved_ref(decoded);
    *offset = 0;
    buffer.len() > 0
}

impl Mp4Source {
    pub fn open(path: &Path) -> Result<Self, String> {
        let file = File::open(path).map_err(|e| e.to_string())?;
        let ext = path.extension().and_then(|e| e.to_str());
        Self::open_media_source(Box::new(file), ext, true)
    }

    pub(crate) fn open_mp3_at(path: &Path, byte_off: u64) -> Result<Self, String> {
        let file = adts::OffsetFile::open_at(path, byte_off).map_err(|e| e.to_string())?;
        Self::open_media_source(Box::new(file), Some("mp3"), false)
    }

    fn open_media_source(
        source: Box<dyn MediaSource>,
        ext: Option<&str>,
        keep_duration: bool,
    ) -> Result<Self, String> {
        let mss = MediaSourceStream::new(source, Default::default());

        let mut hint = Hint::new();
        if let Some(ext) = ext {
            hint.with_extension(ext);
        }
        // The whole point of this decoder: gapless trimming stays off.
        let format_opts = FormatOptions { enable_gapless: false, ..Default::default() };
        let probed = symphonia::default::get_probe()
            .format(&hint, mss, &format_opts, &MetadataOptions::default())
            .map_err(|e| e.to_string())?;
        let mut format = probed.format;

        let track = format
            .tracks()
            .iter()
            .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
            .ok_or_else(|| "в файле нет поддерживаемой аудиодорожки".to_string())?;
        let track_id = track.id;
        let codec_params = track.codec_params.clone();
        let total_duration = if keep_duration {
            codec_params
                .time_base
                .zip(codec_params.n_frames)
                .and_then(|(base, frames)| {
                    let t = base.calc_time(frames);
                    let secs = t.seconds as f64 + t.frac;
                    (secs.is_finite() && secs >= 0.0)
                        .then(|| Duration::try_from_secs_f64(secs).ok())
                        .flatten()
                })
                .filter(|d| *d > Duration::from_millis(500))
        } else {
            None
        };

        let mut decoder = symphonia::default::get_codecs()
            .make(&codec_params, &DecoderOptions::default())
            .map_err(|e| e.to_string())?;

        // Decode the first audio packet up front: the sample spec (rate/channels)
        // is only known once something has actually been decoded, and `Source`
        // must be able to answer `channels()`/`sample_rate()` immediately.
        let (spec, buffer) = loop {
            let packet = match format.next_packet() {
                Ok(p) => p,
                Err(e) => return Err(e.to_string()),
            };
            if packet.track_id() != track_id {
                continue;
            }
            match decoder.decode(&packet) {
                Ok(decoded) => {
                    if decoded.capacity() == 0 {
                        continue;
                    }
                    let spec = *decoded.spec();
                    let mut buf =
                        SampleBuffer::<i16>::new(decoded.capacity() as u64, spec);
                    buf.copy_interleaved_ref(decoded);
                    break (spec, buf);
                }
                // A leading corrupt packet is normal; keep pulling.
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(e) => return Err(e.to_string()),
            }
        };

        Ok(Self { decoder, format, track_id, buffer, offset: 0, spec, total_duration })
    }

    /// Performs a coarse container seek, resets the decoder, and advances packets up to
    /// `SeekedTo::required_ts` (decoding along the way to keep codec state valid) so coarse
    /// YouTube MP4 seeks land accurately near `t_pos`.
    fn seek_and_reset(&mut self, t_pos: Duration) -> Result<(), SeekError> {
        let time = Time::new(t_pos.as_secs(), f64::from(t_pos.subsec_nanos()) / 1e9);
        let seeked = self
            .format
            .seek(SeekMode::Coarse, SeekTo::Time { time, track_id: Some(self.track_id) })
            .map_err(|e| SeekError::Other(Box::new(std::io::Error::other(e.to_string()))))?;
        self.decoder.reset();
        self.offset = self.buffer.len();

        let mut audio_packets = 0usize;
        let mut total_packets = 0usize;
        while audio_packets < 256 && total_packets < 4096 {
            total_packets += 1;
            let packet = match self.format.next_packet() {
                Ok(p) => p,
                Err(_) => break,
            };
            if packet.track_id() != self.track_id {
                continue;
            }
            audio_packets += 1;
            let reached = packet.ts().saturating_add(packet.dur().max(1)) > seeked.required_ts;
            match self.decoder.decode(&packet) {
                Ok(decoded) => {
                    if reached
                        && store_decoded(
                            &mut self.buffer,
                            &mut self.spec,
                            &mut self.offset,
                            decoded,
                        )
                    {
                        break;
                    }
                }
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(_) => break,
            }
        }
        Ok(())
    }

    /// Pulls packets until one decodes into a non-empty buffer. `false` = end of stream.
    fn refill(&mut self) -> bool {
        loop {
            let packet = match self.format.next_packet() {
                Ok(p) => p,
                Err(_) => return false,
            };
            if packet.track_id() != self.track_id {
                continue;
            }
            match self.decoder.decode(&packet) {
                Ok(decoded) => {
                    if store_decoded(
                        &mut self.buffer,
                        &mut self.spec,
                        &mut self.offset,
                        decoded,
                    ) {
                        return true;
                    }
                }
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(_) => return false,
            }
        }
    }
}

impl Iterator for Mp4Source {
    type Item = i16;

    #[inline]
    fn next(&mut self) -> Option<i16> {
        if self.offset >= self.buffer.len() && !self.refill() {
            return None;
        }
        let s = self.buffer.samples()[self.offset];
        self.offset += 1;
        Some(s)
    }
}

impl Source for Mp4Source {
    #[inline]
    fn current_frame_len(&self) -> Option<usize> {
        Some(self.buffer.len().saturating_sub(self.offset))
    }

    #[inline]
    fn channels(&self) -> u16 {
        self.spec.channels.count() as u16
    }

    #[inline]
    fn sample_rate(&self) -> u32 {
        self.spec.rate
    }

    #[inline]
    fn total_duration(&self) -> Option<Duration> {
        self.total_duration
    }

    fn try_seek(&mut self, pos: Duration) -> Result<(), SeekError> {
        let mut target = pos;
        if !target.is_zero() {
            if let Some(total) = self.total_duration {
                if total > Duration::from_millis(800) {
                    target = target.min(total - Duration::from_millis(450));
                }
            }
        }

        if let Err(err) = self.seek_and_reset(target) {
            if target > Duration::from_secs(2) {
                let backoff = target.saturating_sub(Duration::from_millis(2500));
                self.seek_and_reset(backoff)?;
                if self.offset >= self.buffer.len() {
                    let _ = self.refill();
                }
                return Ok(());
            }
            return Err(err);
        }

        if self.offset >= self.buffer.len() && !self.refill() && target > Duration::from_secs(2) {
            let backoff = target.saturating_sub(Duration::from_millis(2500));
            self.seek_and_reset(backoff)?;
            if self.offset >= self.buffer.len() {
                let _ = self.refill();
            }
        }
        Ok(())
    }
}
