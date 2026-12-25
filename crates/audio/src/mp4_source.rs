//! A gapless-free symphonia 0.6 decoder for MP4/M4A, ADTS/AAC, MP3, and fallback audio.
//!
//! rodio 0.19's built-in symphonia wrapper depended on legacy `symphonia 0.5` and
//! probed with `enable_gapless: true`, which aborted on YouTube progressive MP4s.
//! Decoding directly via `symphonia >= 0.6.1` fixes CVE-2026-15276, avoids the
//! legacy 0.5 dependency entirely, disables gapless trimming, and picks the first
//! supported audio track (skipping muxed video tracks).

use std::fs::File;
use std::path::Path;
use std::time::Duration;

use rodio::source::SeekError;
use rodio::Source;
use symphonia::core::audio::{AudioSpec, GenericAudioBufferRef};
use symphonia::core::codecs::audio::{AudioDecoder, AudioDecoderOptions, CODEC_ID_NULL_AUDIO};
use symphonia::core::codecs::CodecParameters;
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::probe::Hint;
use symphonia::core::formats::{FormatOptions, FormatReader, SeekMode, SeekTo};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::MetadataOptions;
use symphonia::core::units::{Duration as SymDuration, Time};

use crate::adts;

const MIN_SAMPLE_RATE: u32 = 4_000;
const MAX_SAMPLE_RATE: u32 = 768_000;
const MIN_CHANNELS: usize = 1;
const MAX_CHANNELS: usize = 8;
const MAX_SKIP_TOTAL_PACKETS: usize = 4096;
const MAX_SKIP_BAD_AUDIO_PACKETS: usize = 256;

#[inline]
pub(crate) fn is_valid_audio_spec_params(rate: u32, channels: usize) -> bool {
    (MIN_SAMPLE_RATE..=MAX_SAMPLE_RATE).contains(&rate)
        && (MIN_CHANNELS..=MAX_CHANNELS).contains(&channels)
}

#[inline]
fn is_valid_spec(spec: &AudioSpec) -> bool {
    is_valid_audio_spec_params(spec.rate(), spec.channels().count())
}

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
    decoder: Box<dyn AudioDecoder>,
    format: Box<dyn FormatReader>,
    track_id: u32,
    buffer: Vec<i16>,
    /// Index of the next sample to hand out of `buffer`.
    offset: usize,
    spec: AudioSpec,
    total_duration: Option<Duration>,
    /// Set if an underlying symphonia call panicked and was caught by `catch_unwind`.
    poisoned: bool,
}

fn store_decoded(
    buffer: &mut Vec<i16>,
    spec: &mut AudioSpec,
    offset: &mut usize,
    decoded: GenericAudioBufferRef<'_>,
) -> bool {
    if decoded.is_empty() || !is_valid_spec(decoded.spec()) {
        return false;
    }
    let next_spec = decoded.spec().clone();
    buffer.clear();
    decoded.copy_to_vec_interleaved(buffer);
    *offset = 0;
    if buffer.is_empty() {
        return false;
    }
    *spec = next_spec;
    true
}

impl Mp4Source {
    pub fn open(path: &Path) -> Result<Self, String> {
        let ext = path.extension().and_then(|e| e.to_str());
        // `symphonia`'s `id3v2` feature is intentionally disabled to prevent recursive
        // CTOC/CHAP stack overflows; skip any leading ID3v2 tags cleanly via `OffsetFile`.
        if !is_mp4(path) {
            let id3_end = adts::leading_id3v2_end(path);
            if id3_end > 0 {
                let file = adts::OffsetFile::open_at(path, id3_end).map_err(|e| e.to_string())?;
                return Self::open_media_source(Box::new(file), ext, true);
            }
        }
        let file = File::open(path).map_err(|e| e.to_string())?;
        Self::open_media_source(Box::new(file), ext, true)
    }

    pub(crate) fn open_mp3_at(path: &Path, byte_off: u64) -> Result<Self, String> {
        let start = if byte_off == 0 {
            adts::leading_id3v2_end(path)
        } else {
            byte_off
        };
        let file = adts::OffsetFile::open_at(path, start).map_err(|e| e.to_string())?;
        Self::open_media_source(Box::new(file), Some("mp3"), false)
    }

    pub(crate) fn open_adts_at(path: &Path, byte_off: u64) -> Result<Self, String> {
        let start = if byte_off == 0 {
            adts::leading_id3v2_end(path)
        } else {
            byte_off
        };
        let file = adts::OffsetFile::open_at(path, start).map_err(|e| e.to_string())?;
        Self::open_media_source(Box::new(file), Some("aac"), false)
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
        let mut format = symphonia::default::get_probe()
            .probe(&hint, mss, FormatOptions::default(), MetadataOptions::default())
            .map_err(|e| e.to_string())?;

        let (track_id, codec_params, total_duration) = format
            .tracks()
            .iter()
            .find_map(|t| match &t.codec_params {
                Some(CodecParameters::Audio(params)) if params.codec != CODEC_ID_NULL_AUDIO => {
                    let dur = if keep_duration {
                        t.time_base
                            .and_then(|base| {
                                t.duration
                                    .and_then(|d| base.calc_duration(d))
                                    .or_else(|| {
                                        t.num_frames
                                            .and_then(|f| base.calc_duration(SymDuration::from(f)))
                                    })
                            })
                            .and_then(|tm| {
                                let secs = tm.as_secs_f64();
                                (secs.is_finite() && secs >= 0.0)
                                    .then(|| Duration::try_from_secs_f64(secs).ok())
                                    .flatten()
                            })
                            .filter(|d| *d > Duration::from_millis(500))
                    } else {
                        None
                    };
                    Some((t.id, params.clone(), dur))
                }
                _ => None,
            })
            .ok_or_else(|| "в файле нет поддерживаемой аудиодорожки".to_string())?;

        // The whole point of this decoder: gapless trimming stays off.
        let mut decoder_opts = AudioDecoderOptions::default();
        decoder_opts.gapless = false;
        let mut decoder = symphonia::default::get_codecs()
            .make_audio_decoder(&codec_params, &decoder_opts)
            .map_err(|e| e.to_string())?;

        // Decode the first audio packet up front: the sample spec (rate/channels)
        // is only known once something has actually been decoded, and `Source`
        // must be able to answer `channels()`/`sample_rate()` immediately.
        let mut total_packets = 0usize;
        let mut bad_audio_packets = 0usize;
        let (spec, buffer) = loop {
            if total_packets >= MAX_SKIP_TOTAL_PACKETS
                || bad_audio_packets >= MAX_SKIP_BAD_AUDIO_PACKETS
            {
                return Err("в файле слишком много повреждённых или пустых пакетов".to_string());
            }
            total_packets += 1;
            let packet = match format.next_packet() {
                Ok(Some(p)) => p,
                Ok(None) => return Err("в файле нет аудиоданных".to_string()),
                Err(e) => return Err(e.to_string()),
            };
            if packet.track_id != track_id {
                continue;
            }
            match decoder.decode(&packet) {
                Ok(decoded) => {
                    if decoded.is_empty() {
                        bad_audio_packets += 1;
                        continue;
                    }
                    let spec = decoded.spec().clone();
                    if !is_valid_spec(&spec) {
                        return Err(format!(
                            "некорректные параметры аудиопотока ({} Hz, {} ch)",
                            spec.rate(),
                            spec.channels().count()
                        ));
                    }
                    let mut buf = Vec::new();
                    decoded.copy_to_vec_interleaved(&mut buf);
                    if !buf.is_empty() {
                        break (spec, buf);
                    }
                    bad_audio_packets += 1;
                }
                // A leading corrupt packet is normal; keep pulling up to the cap.
                Err(SymphoniaError::DecodeError(_)) => {
                    bad_audio_packets += 1;
                    continue;
                }
                Err(e) => return Err(e.to_string()),
            }
        };

        Ok(Self {
            decoder,
            format,
            track_id,
            buffer,
            offset: 0,
            spec,
            total_duration,
            poisoned: false,
        })
    }

    /// Performs a coarse container seek, resets the decoder, and advances packets up to
    /// `SeekedTo::required_ts` (decoding along the way to keep codec state valid) so coarse
    /// YouTube MP4 seeks land accurately near `t_pos`.
    fn seek_and_reset(&mut self, t_pos: Duration) -> Result<(), SeekError> {
        if self.poisoned {
            return Err(SeekError::Other(Box::new(std::io::Error::other(
                "decoder poisoned after panic",
            ))));
        }
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            self.seek_and_reset_inner(t_pos)
        }));
        match res {
            Ok(inner) => inner,
            Err(_) => {
                self.poisoned = true;
                self.buffer.clear();
                self.offset = 0;
                Err(SeekError::Other(Box::new(std::io::Error::other(
                    "decoder panicked during seek",
                ))))
            }
        }
    }

    fn seek_and_reset_inner(&mut self, t_pos: Duration) -> Result<(), SeekError> {
        let time = Time::try_from_nanos_u128(t_pos.as_nanos()).ok_or_else(|| {
            SeekError::Other(Box::new(std::io::Error::other("seek time out of range")))
        })?;
        let seeked = self
            .format
            .seek(SeekMode::Coarse, SeekTo::Time { time, track_id: Some(self.track_id) })
            .map_err(|e| SeekError::Other(Box::new(std::io::Error::other(e.to_string()))))?;
        self.decoder.reset();
        self.offset = self.buffer.len();

        let mut audio_packets = 0usize;
        let mut total_packets = 0usize;
        while audio_packets < MAX_SKIP_BAD_AUDIO_PACKETS && total_packets < MAX_SKIP_TOTAL_PACKETS {
            total_packets += 1;
            let packet = match self.format.next_packet() {
                Ok(Some(p)) => p,
                Ok(None) | Err(_) => break,
            };
            if packet.track_id != self.track_id {
                continue;
            }
            audio_packets += 1;
            let reached = packet.pts.saturating_add(packet.dur.max(SymDuration::from(1u64)))
                > seeked.required_ts;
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
        if self.poisoned {
            return false;
        }
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| self.refill_inner()));
        match res {
            Ok(ok) => ok,
            Err(_) => {
                self.poisoned = true;
                self.buffer.clear();
                self.offset = 0;
                false
            }
        }
    }

    fn refill_inner(&mut self) -> bool {
        let mut total_packets = 0usize;
        let mut bad_audio_packets = 0usize;
        while total_packets < MAX_SKIP_TOTAL_PACKETS
            && bad_audio_packets < MAX_SKIP_BAD_AUDIO_PACKETS
        {
            total_packets += 1;
            let packet = match self.format.next_packet() {
                Ok(Some(p)) => p,
                Ok(None) | Err(_) => return false,
            };
            if packet.track_id != self.track_id {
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
                    bad_audio_packets += 1;
                }
                Err(SymphoniaError::DecodeError(_)) => {
                    bad_audio_packets += 1;
                    continue;
                }
                Err(_) => return false,
            }
        }
        false
    }
}

impl Iterator for Mp4Source {
    type Item = i16;

    #[inline]
    fn next(&mut self) -> Option<i16> {
        if self.poisoned {
            return None;
        }
        if self.offset >= self.buffer.len() && !self.refill() {
            return None;
        }
        let s = *self.buffer.get(self.offset)?;
        self.offset += 1;
        Some(s)
    }
}

impl Source for Mp4Source {
    #[inline]
    fn current_frame_len(&self) -> Option<usize> {
        let rem = self.buffer.len().saturating_sub(self.offset);
        (rem > 0).then_some(rem)
    }

    #[inline]
    fn channels(&self) -> u16 {
        self.spec.channels().count() as u16
    }

    #[inline]
    fn sample_rate(&self) -> u32 {
        self.spec.rate()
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spec_validation_enforces_rate_and_channel_bounds() {
        assert!(!is_valid_audio_spec_params(0, 2));
        assert!(!is_valid_audio_spec_params(3_999, 2));
        assert!(!is_valid_audio_spec_params(768_001, 2));
        assert!(!is_valid_audio_spec_params(44_100, 0));
        assert!(!is_valid_audio_spec_params(44_100, 9));
        assert!(is_valid_audio_spec_params(4_000, 1));
        assert!(is_valid_audio_spec_params(44_100, 2));
        assert!(is_valid_audio_spec_params(768_000, 8));
    }

    #[test]
    fn rejects_wav_with_zero_sample_rate() {
        // Minimal 44-byte WAV header with sample_rate = 0 and 4 bytes of PCM data.
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(40u32).to_le_bytes());
        wav.extend_from_slice(b"WAVE");
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&(16u32).to_le_bytes());
        wav.extend_from_slice(&(1u16).to_le_bytes()); // PCM
        wav.extend_from_slice(&(2u16).to_le_bytes()); // channels
        wav.extend_from_slice(&(0u32).to_le_bytes()); // INVALID sample_rate = 0
        wav.extend_from_slice(&(0u32).to_le_bytes()); // byte_rate
        wav.extend_from_slice(&(4u16).to_le_bytes()); // block_align
        wav.extend_from_slice(&(16u16).to_le_bytes()); // bits_per_sample
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&(4u32).to_le_bytes());
        wav.extend_from_slice(&[0u8; 4]);

        let path = std::env::temp_dir().join(format!("poly_bad_wav_{}.wav", std::process::id()));
        std::fs::write(&path, &wav).unwrap();
        let res = Mp4Source::open(&path);
        let _ = std::fs::remove_file(&path);
        assert!(res.is_err(), "WAV with sample_rate=0 must be rejected");
    }

    #[test]
    fn rejects_mkv_container_since_mkv_feature_disabled() {
        let path = std::env::temp_dir().join(format!("poly_no_mkv_{}.mkv", std::process::id()));
        std::fs::write(&path, &[0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01]).unwrap();
        let res = Mp4Source::open(&path);
        let _ = std::fs::remove_file(&path);
        assert!(res.is_err(), "MKV must not be probed when mkv feature is disabled");
    }
}
