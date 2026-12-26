//! Fast MPEG Audio (`.mp3`) frame-offset scanner and duration prober.
//!
//! `rodio 0.19.0`'s `SymphoniaDecoder` panics on `Duration::new(secs, (1.0 / frac) as u32)`
//! when `total_duration` has a tiny fractional part, enables gapless trimming that trusts
//! Segment 0's `Xing` frame count on stitched SoundCloud HLS MP3s (often ~10s), and breaks
//! seeks past ~60%. Scanning MPEG audio frame headers directly lets us probe exact durations
//! across all segments and jump cleanly via `adts::OffsetFile`.

use std::path::Path;
use std::time::Duration;

use crate::adts;

const MPEG1_SAMPLE_RATES: [u32; 3] = [44_100, 48_000, 32_000];
const MPEG2_SAMPLE_RATES: [u32; 3] = [22_050, 24_000, 16_000];
const MPEG25_SAMPLE_RATES: [u32; 3] = [11_025, 12_000, 8_000];

const BITRATES_MPEG1_L1: [u32; 15] = [
    0, 32_000, 64_000, 96_000, 128_000, 160_000, 192_000, 224_000, 256_000, 288_000, 320_000,
    352_000, 384_000, 416_000, 448_000,
];
const BITRATES_MPEG1_L2: [u32; 15] = [
    0, 32_000, 48_000, 56_000, 64_000, 80_000, 96_000, 112_000, 128_000, 160_000, 192_000, 224_000,
    256_000, 320_000, 384_000,
];
const BITRATES_MPEG1_L3: [u32; 15] = [
    0, 32_000, 40_000, 48_000, 56_000, 64_000, 80_000, 96_000, 112_000, 128_000, 160_000, 192_000,
    224_000, 256_000, 320_000,
];
const BITRATES_MPEG2_L1: [u32; 15] = [
    0, 32_000, 48_000, 56_000, 64_000, 80_000, 96_000, 112_000, 128_000, 144_000, 160_000, 176_000,
    192_000, 224_000, 256_000,
];
const BITRATES_MPEG2_L23: [u32; 15] = [
    0, 8_000, 16_000, 24_000, 32_000, 40_000, 48_000, 56_000, 64_000, 80_000, 96_000, 112_000,
    128_000, 144_000, 160_000,
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Mp3FrameInfo {
    sample_rate: u32,
    frame_len: usize,
    samples_per_frame: u64,
    layer: u8,
    is_mpeg1: bool,
    is_mono: bool,
    has_crc: bool,
}

#[inline]
fn parse_mp3_header(h: &[u8]) -> Option<Mp3FrameInfo> {
    if h.len() < 4 {
        return None;
    }
    if h[0] != 0xFF || (h[1] & 0xE0) != 0xE0 {
        return None;
    }
    let version = (h[1] >> 3) & 0x03;
    if version == 0b01 {
        return None;
    }
    let layer_bits = (h[1] >> 1) & 0x03;
    let layer = match layer_bits {
        0b01 => 3,
        0b10 => 2,
        0b11 => 1,
        _ => return None,
    };
    let has_crc = (h[1] & 0x01) == 0;

    let bitrate_idx = ((h[2] >> 4) & 0x0F) as usize;
    if bitrate_idx == 0 || bitrate_idx == 15 {
        return None;
    }
    let sr_idx = ((h[2] >> 2) & 0x03) as usize;
    if sr_idx >= 3 {
        return None;
    }
    let padding = ((h[2] >> 1) & 0x01) as usize;
    let is_mono = ((h[3] >> 6) & 0x03) == 0b11;

    let is_mpeg1 = version == 0b11;
    let sample_rate = match version {
        0b11 => MPEG1_SAMPLE_RATES[sr_idx],
        0b10 => MPEG2_SAMPLE_RATES[sr_idx],
        0b00 => MPEG25_SAMPLE_RATES[sr_idx],
        _ => return None,
    };
    let bitrate = match (is_mpeg1, layer) {
        (true, 1) => BITRATES_MPEG1_L1[bitrate_idx],
        (true, 2) => BITRATES_MPEG1_L2[bitrate_idx],
        (true, 3) => BITRATES_MPEG1_L3[bitrate_idx],
        (false, 1) => BITRATES_MPEG2_L1[bitrate_idx],
        (false, 2 | 3) => BITRATES_MPEG2_L23[bitrate_idx],
        _ => return None,
    };

    let (frame_len, samples_per_frame) = match (layer, is_mpeg1) {
        (1, _) => (((12 * bitrate / sample_rate) as usize + padding) * 4, 384),
        (2, _) => ((144 * bitrate / sample_rate) as usize + padding, 1152),
        (3, true) => ((144 * bitrate / sample_rate) as usize + padding, 1152),
        (3, false) => ((72 * bitrate / sample_rate) as usize + padding, 576),
        _ => return None,
    };
    if frame_len < 24 {
        return None;
    }

    Some(Mp3FrameInfo {
        sample_rate,
        frame_len,
        samples_per_frame,
        layer,
        is_mpeg1,
        is_mono,
        has_crc,
    })
}

fn is_xing_or_vbri_frame(frame: &[u8], info: &Mp3FrameInfo) -> bool {
    if info.layer != 3 {
        return false;
    }
    let side_info_len = match (info.is_mpeg1, info.is_mono) {
        (true, true) => 17,
        (true, false) => 32,
        (false, true) => 9,
        (false, false) => 17,
    };
    let check_xing = |off: usize| -> bool {
        frame.len() >= off + 8
            && (&frame[off..off + 4] == b"Xing" || &frame[off..off + 4] == b"Info")
            && frame[4..off].iter().all(|&b| b == 0)
    };
    if check_xing(4 + side_info_len) {
        return true;
    }
    if info.has_crc && check_xing(6 + side_info_len) {
        return true;
    }
    const VBRI_OFF: usize = 4 + 32;
    frame.len() >= VBRI_OFF + 26
        && &frame[VBRI_OFF..VBRI_OFF + 4] == b"VBRI"
        && frame[4..VBRI_OFF].iter().all(|&b| b == 0)
}

#[inline]
fn is_known_non_mp3_container(data: &[u8]) -> bool {
    (data.len() >= 8 && &data[4..8] == b"ftyp")
        || data.starts_with(b"fLaC")
        || data.starts_with(b"OggS")
        || (data.len() >= 12 && &data[0..4] == b"RIFF" && &data[8..12] == b"WAVE")
        || data.starts_with(&[0x1A, 0x45, 0xDF, 0xA3])
}

#[inline]
fn has_boundary_marker(data: &[u8], off: usize) -> bool {
    if off == data.len() {
        return true;
    }
    if off + 4 > data.len() {
        return false;
    }
    parse_mp3_header(&data[off..]).is_some()
        || adts::id3v2_declared_len(&data[off..]).is_some()
        || (data.len() - off >= 128 && &data[off..off + 3] == b"TAG")
}

/// True when the file contains MPEG audio frames (after any leading ID3v2 tags) and is not
/// another known container format or raw ADTS AAC.
pub fn is_mp3(path: &Path) -> bool {
    let Some(head) = adts::read_after_id3v2(path, 32 * 1024) else {
        return false;
    };
    is_mp3_bytes(&head)
}

pub fn is_mp3_bytes(data: &[u8]) -> bool {
    if is_known_non_mp3_container(data) {
        return false;
    }
    let start = adts::skip_leading_id3v2(data);
    let mut off = start;
    while off < data.len() && off - start < 2048 && data[off] == 0 {
        off += 1;
    }
    let Some(info) = parse_mp3_header(&data[off..]) else {
        return false;
    };
    let next = off + info.frame_len;
    if next > data.len() {
        return false;
    }
    has_boundary_marker(data, next)
}

#[allow(dead_code)]
fn scan_mp3_frames_inner(data: &[u8]) -> Option<(Vec<(u64, u64, u32)>, u64)> {
    if is_known_non_mp3_container(data) {
        return None;
    }
    let start = adts::skip_leading_id3v2(data);
    let mut off = start;
    let mut frames: Vec<(u64, u64, u32)> = Vec::new();
    let mut expected_sr = 0u32;
    let mut cum_samples = 0u64;
    let mut in_sync = false;

    while off < data.len() {
        if let Some(tag_len) = adts::id3v2_declared_len(&data[off..]) {
            let next = off.saturating_add(tag_len).min(data.len());
            if next == off {
                break;
            }
            off = next;
            in_sync = false;
            continue;
        }

        if data.len() - off >= 128 && &data[off..off + 3] == b"TAG" {
            if data.len() - off == 128 {
                break;
            }
            if off + 132 <= data.len() && parse_mp3_header(&data[off + 128..]).is_some() {
                off += 128;
                in_sync = false;
                continue;
            }
        }

        if off + 4 > data.len() {
            break;
        }

        if let Some(info) = parse_mp3_header(&data[off..]) {
            if off + info.frame_len <= data.len()
                && (expected_sr == 0 || info.sample_rate == expected_sr)
            {
                let next = off + info.frame_len;
                let boundary_ok = if in_sync {
                    true
                } else {
                    has_boundary_marker(data, next)
                };
                if boundary_ok {
                    if is_xing_or_vbri_frame(&data[off..next], &info) {
                        off = next;
                        in_sync = true;
                        continue;
                    }
                    if expected_sr == 0 {
                        expected_sr = info.sample_rate;
                    }
                    frames.push((off as u64, cum_samples, info.sample_rate));
                    cum_samples += info.samples_per_frame;
                    off = next;
                    in_sync = true;
                    continue;
                }
            }
        }

        in_sync = false;
        off += 1;
        if frames.is_empty() && off.saturating_sub(start) > 16 * 1024 {
            return None;
        }
    }

    if frames.is_empty() || cum_samples == 0 || expected_sr == 0 {
        return None;
    }
    Some((frames, cum_samples))
}

/// Compact in-memory MP3 frame-offset index for O(log N) seeks without re-scanning disk.
#[derive(Debug, Clone)]
pub(crate) struct Mp3Index {
    frames: Vec<(u64, u64)>,
    sample_rate: u32,
    stride: usize,
}

impl Mp3Index {
    pub(crate) fn from_path(path: &Path) -> Option<Self> {
        let mut frames = Vec::new();
        let mut stride = 1usize;
        let (_, sample_rate) = scan_mp3_stream(path, Some((&mut frames, &mut stride)))?;
        Some(Self {
            frames,
            sample_rate,
            stride,
        })
    }

    pub(crate) fn seek_offset(&self, target_sec: f64) -> Option<(u64, Duration)> {
        resolve_mp3_seek(&self.frames, self.sample_rate, self.stride, target_sec)
    }
}

fn has_boundary_marker_stream(sr: &mut adts::StreamReader, off: u64) -> bool {
    let file_len = sr.file_len();
    if off == file_len {
        return true;
    }
    if off.saturating_add(4) > file_len {
        return false;
    }
    let Ok(hdr) = sr.peek_at(off, 10) else {
        return false;
    };
    if hdr.len() < 4 {
        return false;
    }
    let is_hdr_or_id3 = parse_mp3_header(hdr).is_some() || adts::id3v2_declared_len(hdr).is_some();
    let is_tag = &hdr[0..3] == b"TAG";
    is_hdr_or_id3 || (is_tag && sr.file_len().saturating_sub(off) >= 128)
}

fn scan_mp3_stream(
    path: &Path,
    mut frames_out: Option<(&mut Vec<(u64, u64)>, &mut usize)>,
) -> Option<(u64, u32)> {
    let mut sr = adts::StreamReader::open(path).ok()?;
    let head12 = sr.peek_at(0, 12).ok()?;
    if is_known_non_mp3_container(head12) {
        return None;
    }
    let mut off = 0u64;
    while off < sr.file_len() {
        let hdr = sr.peek_at(off, 10).ok()?;
        let Some(tag_len) = adts::id3v2_declared_len(hdr) else {
            break;
        };
        let next = off.saturating_add(tag_len as u64).min(sr.file_len());
        if next == off {
            break;
        }
        off = next;
    }
    let start = off;
    let mut frame_count = 0usize;
    let mut expected_sr = 0u32;
    let mut cum_samples = 0u64;
    let mut in_sync = false;

    while off < sr.file_len() {
        let hdr = sr.peek_at(off, 10).ok()?;
        if hdr.is_empty() {
            break;
        }

        if let Some(tag_len) = adts::id3v2_declared_len(hdr) {
            let next = off.saturating_add(tag_len as u64).min(sr.file_len());
            if next == off {
                break;
            }
            off = next;
            in_sync = false;
            continue;
        }

        let starts_with_tag = hdr.len() >= 3 && &hdr[0..3] == b"TAG";
        let rem = sr.file_len().saturating_sub(off);
        if starts_with_tag && rem >= 128 {
            if rem == 128 {
                break;
            }
            if off.saturating_add(132) <= sr.file_len() {
                if let Ok(after_tag) = sr.peek_at(off + 128, 4) {
                    if parse_mp3_header(after_tag).is_some() {
                        off += 128;
                        in_sync = false;
                        continue;
                    }
                }
            }
        }

        if off.saturating_add(4) > sr.file_len() {
            break;
        }

        let hdr4 = sr.peek_at(off, 4).ok()?;
        if let Some(info) = parse_mp3_header(hdr4) {
            if off.saturating_add(info.frame_len as u64) <= sr.file_len()
                && (expected_sr == 0 || info.sample_rate == expected_sr)
            {
                let next = off + info.frame_len as u64;
                // Snapshot up to 64 bytes for Xing/Info/VBRI detection before peeking `next`,
                // keeping StreamReader strictly forward-moving across 64 KiB buffer boundaries.
                let mut xing_head = [0u8; 64];
                let xing_n = if info.layer == 3 {
                    let want = info.frame_len.min(64);
                    let slice = sr.peek_at(off, want).ok()?;
                    let n = slice.len().min(want);
                    xing_head[..n].copy_from_slice(&slice[..n]);
                    n
                } else {
                    0
                };

                let boundary_ok = if in_sync {
                    true
                } else {
                    has_boundary_marker_stream(&mut sr, next)
                };
                if boundary_ok {
                    if info.layer == 3 && is_xing_or_vbri_frame(&xing_head[..xing_n], &info) {
                        off = next;
                        in_sync = true;
                        continue;
                    }
                    if expected_sr == 0 {
                        expected_sr = info.sample_rate;
                    }
                    if let Some((ref mut frames, ref mut stride)) = frames_out {
                        adts::push_bounded_index_entry(frames, stride, frame_count, (off, cum_samples));
                    }
                    frame_count += 1;
                    cum_samples += info.samples_per_frame;
                    off = next;
                    in_sync = true;
                    continue;
                }
            }
        }

        in_sync = false;
        off += 1;
        if frame_count == 0 && off.saturating_sub(start) > 16 * 1024 {
            return None;
        }
    }

    if frame_count == 0 || cum_samples == 0 || expected_sr == 0 {
        return None;
    }
    Some((cum_samples, expected_sr))
}

fn resolve_mp3_seek(
    frames: &[(u64, u64)],
    sample_rate: u32,
    stride: usize,
    target_sec: f64,
) -> Option<(u64, Duration)> {
    if frames.is_empty() || sample_rate == 0 {
        return None;
    }
    let clean_target = if target_sec.is_finite() {
        target_sec.max(0.0)
    } else {
        0.0
    };
    if clean_target <= 0.02 {
        return Some((frames[0].0, Duration::ZERO));
    }

    let max_idx = if stride <= 1 {
        if frames.len() > 45 {
            frames.len() - 38
        } else {
            frames.len().saturating_sub(2)
        }
    } else {
        let tail_entries = (38usize / stride).max(2);
        if frames.len() > tail_entries {
            frames.len() - tail_entries
        } else {
            frames.len().saturating_sub(2)
        }
    };
    let chosen = frames[..=max_idx]
        .partition_point(|&(_, cum_samples)| (cum_samples as f64) / (sample_rate as f64) <= clean_target)
        .saturating_sub(1);
    let warmup_entries = if stride <= 1 { 2 } else { 1 };
    let warmup_idx = chosen.saturating_sub(warmup_entries);
    let (byte_off, samples) = frames[warmup_idx];
    Some((
        byte_off,
        Duration::try_from_secs_f64((samples as f64) / (sample_rate as f64))
            .unwrap_or(Duration::ZERO),
    ))
}

/// Collects `(byte_offset, cum_samples, sample_rate)` for every real audio frame in `data`,
/// skipping leading/mid-stream ID3v2 tags, trailing ID3v1 `TAG`, and `Xing`/`Info`/`VBRI` frames.
#[allow(dead_code)]
pub fn scan_mp3_frames_bytes(data: &[u8]) -> Vec<(u64, u64, u32)> {
    scan_mp3_frames_inner(data).map(|(f, _)| f).unwrap_or_default()
}

#[allow(dead_code)]
pub fn probe_mp3_duration_bytes(data: &[u8]) -> Option<Duration> {
    let (frames, total_samples) = scan_mp3_frames_inner(data)?;
    let sample_rate = frames.first()?.2;
    if total_samples == 0 || sample_rate == 0 {
        return None;
    }
    Duration::try_from_secs_f64((total_samples as f64) / (sample_rate as f64)).ok()
}

pub fn probe_mp3_duration(path: &Path) -> Option<Duration> {
    let (total_samples, sample_rate) = scan_mp3_stream(path, None)?;
    if total_samples == 0 || sample_rate == 0 {
        return None;
    }
    Duration::try_from_secs_f64((total_samples as f64) / (sample_rate as f64)).ok()
}

/// Scans MP3 frames in `data` and returns `(byte_offset, actual_timestamp)` for `target_sec`,
/// keeping a ~1.0s tail margin (`38` frames when `frames.len() > 45`) and backing up 2 warmup
/// frames so MP3 Layer-III `main_data_begin` bit-reservoir decodes cleanly from `OffsetFile`.
#[allow(dead_code)]
pub fn scan_mp3_seek_offset_bytes(data: &[u8], target_sec: f64) -> Option<(u64, Duration)> {
    let frames = scan_mp3_frames_bytes(data);
    let sr = frames.first()?.2;
    let compact: Vec<(u64, u64)> = frames.into_iter().map(|(o, s, _)| (o, s)).collect();
    resolve_mp3_seek(&compact, sr, 1, target_sec)
}

#[allow(dead_code)]
pub fn scan_mp3_seek_offset(path: &Path, target_sec: f64) -> Option<(u64, Duration)> {
    Mp3Index::from_path(path)?.seek_offset(target_sec)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Builds a valid MPEG-1 Layer III frame at 44100 Hz (`bitrate_idx` in `1..=14`), stereo.
    fn make_mpeg1_l3_frame(bitrate_idx: u8, padding: bool) -> Vec<u8> {
        const RATES: [u32; 15] = [
            0, 32_000, 40_000, 48_000, 56_000, 64_000, 80_000, 96_000, 112_000, 128_000, 160_000,
            192_000, 224_000, 256_000, 320_000,
        ];
        let br = RATES[bitrate_idx as usize];
        let pad = usize::from(padding);
        let len = (144 * br as usize / 44_100) + pad;
        let mut frame = vec![0u8; len];
        frame[0] = 0xFF;
        frame[1] = 0xFB; // MPEG 1 (11), Layer III (01), no CRC (1)
        frame[2] = (bitrate_idx << 4) | ((pad as u8) << 1); // sr_idx = 0 (44100 Hz)
        frame[3] = 0x00; // Stereo
        frame
    }

    fn make_xing_frame(bitrate_idx: u8, claimed_frames: u32) -> Vec<u8> {
        let mut frame = make_mpeg1_l3_frame(bitrate_idx, false);
        // MPEG-1 stereo side info is 32 bytes -> Xing tag sits at offset 4 + 32 = 36.
        frame[36..40].copy_from_slice(b"Xing");
        frame[40..44].copy_from_slice(&0x0000_0001u32.to_be_bytes());
        frame[44..48].copy_from_slice(&claimed_frames.to_be_bytes());
        frame
    }

    fn make_id3v2_tag(payload_len: usize, with_footer: bool) -> Vec<u8> {
        let mut tag = vec![0u8; 10 + payload_len + if with_footer { 10 } else { 0 }];
        tag[0..3].copy_from_slice(b"ID3");
        tag[3] = 4;
        tag[4] = 0;
        tag[5] = if with_footer { 0x10 } else { 0x00 };
        tag[6] = ((payload_len >> 21) & 0x7F) as u8;
        tag[7] = ((payload_len >> 14) & 0x7F) as u8;
        tag[8] = ((payload_len >> 7) & 0x7F) as u8;
        tag[9] = (payload_len & 0x7F) as u8;
        tag
    }

    #[test]
    fn parses_mpeg_versions_layers_and_padding() {
        // MPEG-1 Layer III 128kbps 44100Hz -> 417 / 418 bytes, 1152 samples.
        let m1_l3 = parse_mp3_header(&[0xFF, 0xFB, 0x90, 0x00]).unwrap();
        assert_eq!(m1_l3.sample_rate, 44_100);
        assert_eq!(m1_l3.frame_len, 417);
        assert_eq!(m1_l3.samples_per_frame, 1152);
        let m1_l3_pad = parse_mp3_header(&[0xFF, 0xFB, 0x92, 0x00]).unwrap();
        assert_eq!(m1_l3_pad.frame_len, 418);

        // MPEG-2 Layer III 64kbps (idx 8) 22050Hz (sr_idx 0) -> 72 * 64000 / 22050 = 208 bytes, 576 samples.
        let m2_l3 = parse_mp3_header(&[0xFF, 0xF3, 0x80, 0x00]).unwrap();
        assert_eq!(m2_l3.sample_rate, 22_050);
        assert_eq!(m2_l3.frame_len, 208);
        assert_eq!(m2_l3.samples_per_frame, 576);

        // MPEG-2.5 Layer III 32kbps (idx 4) 11025Hz (sr_idx 0) -> 72 * 32000 / 11025 = 208 bytes, 576 samples.
        let m25_l3 = parse_mp3_header(&[0xFF, 0xE3, 0x40, 0x00]).unwrap();
        assert_eq!(m25_l3.sample_rate, 11_025);
        assert_eq!(m25_l3.frame_len, 208);
        assert_eq!(m25_l3.samples_per_frame, 576);

        // MPEG-1 Layer II 192kbps (idx 10) 48000Hz (sr_idx 1) -> 144 * 192000 / 48000 = 576 bytes, 1152 samples.
        let m1_l2 = parse_mp3_header(&[0xFF, 0xFD, 0xA4, 0x00]).unwrap();
        assert_eq!(m1_l2.sample_rate, 48_000);
        assert_eq!(m1_l2.frame_len, 576);
        assert_eq!(m1_l2.samples_per_frame, 1152);

        // MPEG-1 Layer I 128kbps (idx 4) 44100Hz (sr_idx 0) with padding -> ((12*128000/44100)+1)*4 = 140 bytes, 384 samples.
        let m1_l1 = parse_mp3_header(&[0xFF, 0xFF, 0x42, 0x00]).unwrap();
        assert_eq!(m1_l1.sample_rate, 44_100);
        assert_eq!(m1_l1.frame_len, 140);
        assert_eq!(m1_l1.samples_per_frame, 384);

        // Rejects ADTS (layer == 00), reserved version (01), free/bad bitrate, bad sample rate.
        assert!(parse_mp3_header(&[0xFF, 0xF1, 0x50, 0x80]).is_none());
        assert!(parse_mp3_header(&[0xFF, 0xEB, 0x90, 0x00]).is_none());
        assert!(parse_mp3_header(&[0xFF, 0xFB, 0x00, 0x00]).is_none());
        assert!(parse_mp3_header(&[0xFF, 0xFB, 0xF0, 0x00]).is_none());
        assert!(parse_mp3_header(&[0xFF, 0xFB, 0x9C, 0x00]).is_none());
    }

    #[test]
    fn rejects_non_mp3_containers_and_handles_large_id3v2() {
        assert!(!is_mp3_bytes(b"\x00\x00\x00\x20ftypM4A "));
        assert!(!is_mp3_bytes(b"fLaC\x00\x00\x00\x22"));
        assert!(!is_mp3_bytes(b"OggS\x00\x02"));
        assert!(!is_mp3_bytes(b"RIFF\x24\x00\x00\x00WAVE"));
        assert!(!is_mp3_bytes(&[0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42]));
        assert!(!is_mp3_bytes(&[0xFF, 0xF1, 0x50, 0x80, 0x20, 0x1F, 0xFC, 0xFF, 0xF1, 0x50, 0x80]));

        let f1 = make_mpeg1_l3_frame(9, false);
        let mut mp3 = make_id3v2_tag(40_000, true); // > 32 KB cover-art ID3v2 tag with footer
        mp3.extend_from_slice(&f1);
        mp3.extend_from_slice(&f1);

        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_mp3_bigid3_{}.mp3", std::process::id()));
        std::fs::write(&path, &mp3).unwrap();
        assert!(is_mp3(&path));
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn scans_vbr_hls_mp3_with_bogus_xing_midstream_id3_and_seeks_across_track() {
        let mut stream = make_id3v2_tag(64, false);
        // Bogus Segment 0 Xing frame claiming only 383 frames (~10s).
        stream.extend_from_slice(&make_xing_frame(9, 383));

        // Build ~120s of VBR MP3 (4600 frames at 44100 Hz, 1152 samples/frame = 120.163s),
        // split across segments with mid-stream ID3 tags containing fake MP3 sync bytes.
        let mut expected_offsets = Vec::new();
        let mut expected_samples = 0u64;
        for i in 0..4600usize {
            if i == 1500 || i == 3100 {
                let mut mid_id3 = make_id3v2_tag(32, false);
                // Put fake 0xFF 0xFB header bytes inside the ID3 payload to ensure ID3 is skipped cleanly.
                mid_id3[12..16].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]);
                stream.extend_from_slice(&mid_id3);
            }
            let br_idx = match i % 3 {
                0 => 9,  // 128 kbps
                1 => 11, // 192 kbps
                _ => 14, // 320 kbps
            };
            let frame = make_mpeg1_l3_frame(br_idx, i % 5 == 0);
            expected_offsets.push((stream.len() as u64, expected_samples));
            expected_samples += 1152;
            stream.extend_from_slice(&frame);
        }
        // Append 128-byte ID3v1 trailing tag.
        let mut id3v1 = vec![0u8; 128];
        id3v1[0..3].copy_from_slice(b"TAG");
        stream.extend_from_slice(&id3v1);

        assert!(is_mp3_bytes(&stream));
        let frames = scan_mp3_frames_bytes(&stream);
        assert_eq!(frames.len(), 4600);
        assert_eq!(frames[0], (expected_offsets[0].0, 0, 44_100));

        let dur = probe_mp3_duration_bytes(&stream).unwrap();
        let total_sec = (4600.0 * 1152.0) / 44_100.0;
        assert!((dur.as_secs_f64() - total_sec).abs() < 1e-4);

        // Seek near 0 restarts at first real audio frame (after ID3v2 and Xing).
        let (off0, ts0) = scan_mp3_seek_offset_bytes(&stream, 0.0).unwrap();
        assert_eq!(off0, expected_offsets[0].0);
        assert_eq!(ts0, Duration::ZERO);

        // Verify seeks at 10%, 35%, 65%, 85%, 99% land accurately with 2-frame warmup offset.
        for pct in [0.10, 0.35, 0.65, 0.85, 0.99] {
            let target = total_sec * pct;
            let (byte_off, actual_ts) = scan_mp3_seek_offset_bytes(&stream, target).unwrap();
            let chosen_expected = ((target * 44_100.0) / 1152.0).floor() as usize;
            let warmup_expected = chosen_expected.saturating_sub(2);
            assert_eq!(byte_off, expected_offsets[warmup_expected].0);
            let expected_ts = (expected_offsets[warmup_expected].1 as f64) / 44_100.0;
            assert!((actual_ts.as_secs_f64() - expected_ts).abs() < 1e-6);
        }

        // Verify near-EOF / past-EOF seeks clamp to the 38-frame tail margin + 2-frame warmup.
        for eof_target in [total_sec - 0.1, total_sec + 5.0] {
            let (off_eof, ts_eof) = scan_mp3_seek_offset_bytes(&stream, eof_target).unwrap();
            let tail_chosen = 4600 - 38;
            let tail_warmup = tail_chosen - 2;
            assert_eq!(off_eof, expected_offsets[tail_warmup].0);
            assert!(ts_eof.as_secs_f64() < total_sec - 0.9);
        }
    }

    #[test]
    fn works_with_offset_file_for_seek_start() {
        let mut stream = make_id3v2_tag(20, false);
        stream.extend_from_slice(&make_xing_frame(9, 100));
        let frame = make_mpeg1_l3_frame(9, false);
        let mut frame_offsets = Vec::new();
        for _ in 0..80 {
            frame_offsets.push(stream.len() as u64);
            stream.extend_from_slice(&frame);
        }

        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_mp3_off_{}.mp3", std::process::id()));
        std::fs::write(&path, &stream).unwrap();

        let (byte_off, _) = scan_mp3_seek_offset(&path, 1.0).unwrap();
        let mut off_file = adts::OffsetFile::open_at(&path, byte_off).unwrap();
        let mut hdr = [0u8; 4];
        std::io::Read::read_exact(&mut off_file, &mut hdr).unwrap();
        assert!(parse_mp3_header(&hdr).is_some());
        assert_eq!(
            std::io::Seek::seek(&mut off_file, std::io::SeekFrom::Start(0)).unwrap(),
            0
        );
        std::io::Read::read_exact(&mut off_file, &mut hdr).unwrap();
        assert!(parse_mp3_header(&hdr).is_some());

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn streaming_mp3_scan_matches_bytes_across_large_id3_and_vbr_frames() {
        let mut stream = make_id3v2_tag(72_000, true); // > 64 KiB cover art with footer
        stream.extend_from_slice(&make_xing_frame(9, 100));
        for i in 0..800usize {
            if i == 300 || i == 600 {
                let mut mid_id3 = make_id3v2_tag(48, false);
                mid_id3[12..16].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]);
                stream.extend_from_slice(&mid_id3);
            }
            let br_idx = match i % 3 {
                0 => 9,
                1 => 11,
                _ => 14,
            };
            stream.extend_from_slice(&make_mpeg1_l3_frame(br_idx, i % 4 == 0));
        }
        let mut id3v1 = vec![0u8; 128];
        id3v1[0..3].copy_from_slice(b"TAG");
        stream.extend_from_slice(&id3v1);

        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_mp3_stream_{}.mp3", std::process::id()));
        std::fs::write(&path, &stream).unwrap();

        assert_eq!(probe_mp3_duration(&path), probe_mp3_duration_bytes(&stream));
        let idx = Mp3Index::from_path(&path).unwrap();
        for t in [0.0, 1.5, 5.0, 12.3, 19.5, 25.0] {
            let expected = scan_mp3_seek_offset_bytes(&stream, t);
            assert_eq!(scan_mp3_seek_offset(&path, t), expected);
            assert_eq!(idx.seek_offset(t), expected);
        }

        let _ = std::fs::remove_file(&path);
    }
}
