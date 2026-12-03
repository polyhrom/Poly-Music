//! Fast ADTS (`.aac`) frame-offset scanner and windowed `File` wrapper.
//!
//! SoundCloud HLS AAC streams are remuxed into raw ADTS `.aac` files, for which
//! Symphonia's `AdtsReader` returns `SeekError::NotSupported`. Scanning 7-byte
//! `0xFFFx` ADTS frame headers lets us jump to any timestamp in < 0.2ms with
//! zero audio decoding, and `OffsetFile` translates `SeekFrom::Start(0)` to
//! the target frame byte offset so `rodio::Decoder::new`'s format probe rewinds
//! cleanly to that frame instead of byte `0`.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::time::Duration;

const ADTS_SAMPLE_RATES: [u32; 13] = [
    96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000,
    7_350,
];

/// File slice wrapper exposing `[base .. file_len]` as `[0 .. len]`.
pub struct OffsetFile {
    inner: File,
    base: u64,
    len: u64,
    pos: u64,
}

impl OffsetFile {
    pub fn open_at(path: &Path, base: u64) -> std::io::Result<Self> {
        let mut inner = File::open(path)?;
        let file_len = inner.metadata()?.len();
        let clamped_base = base.min(file_len);
        inner.seek(SeekFrom::Start(clamped_base))?;
        Ok(Self {
            inner,
            base: clamped_base,
            len: file_len - clamped_base,
            pos: 0,
        })
    }
}

impl Read for OffsetFile {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.pos = self.pos.saturating_add(n as u64);
        Ok(n)
    }
}

impl Seek for OffsetFile {
    fn seek(&mut self, style: SeekFrom) -> std::io::Result<u64> {
        let target_i64 = match style {
            SeekFrom::Start(off) => off as i128,
            SeekFrom::Current(delta) => (self.pos as i128) + (delta as i128),
            SeekFrom::End(delta) => (self.len as i128) + (delta as i128),
        };
        if target_i64 < 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid seek before OffsetFile start",
            ));
        }
        let next_pos = (target_i64 as u64).min(self.len);
        self.inner.seek(SeekFrom::Start(self.base + next_pos))?;
        self.pos = next_pos;
        Ok(next_pos)
    }
}

impl symphonia::core::io::MediaSource for OffsetFile {
    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        Some(self.len)
    }
}

#[inline]
fn synchsafe_u28(b: &[u8]) -> usize {
    (((b[0] & 0x7F) as usize) << 21)
        | (((b[1] & 0x7F) as usize) << 14)
        | (((b[2] & 0x7F) as usize) << 7)
        | ((b[3] & 0x7F) as usize)
}

/// Returns the full declared byte length of a leading ID3v2 tag (header + body + optional footer),
/// or `None` if `data` does not start with a valid ID3v2 header.
pub(crate) fn id3v2_declared_len(data: &[u8]) -> Option<usize> {
    if data.len() >= 10
        && &data[0..3] == b"ID3"
        && data[3] != 0xFF
        && data[4] != 0xFF
        && data[6..10].iter().all(|&b| (b & 0x80) == 0)
    {
        let size = synchsafe_u28(&data[6..10]);
        let has_footer = (data[5] & 0x10) != 0;
        Some(10 + size + if has_footer { 10 } else { 0 })
    } else {
        None
    }
}

pub(crate) fn skip_leading_id3v2(data: &[u8]) -> usize {
    let mut off = 0usize;
    while let Some(len) = id3v2_declared_len(&data[off..]) {
        let next = off.saturating_add(len).min(data.len());
        if next == off {
            break;
        }
        off = next;
    }
    off
}

/// Reads up to `max_bytes` starting immediately after any leading ID3v2 tags, seeking directly past
/// large embedded tags (such as cover art > 32 KB) before format probing.
pub(crate) fn read_after_id3v2(path: &Path, max_bytes: usize) -> Option<Vec<u8>> {
    let mut f = File::open(path).ok()?;
    let file_len = f.metadata().ok()?.len();
    let mut pos = 0u64;
    for _ in 0..8 {
        if pos + 10 > file_len {
            break;
        }
        let mut hdr = [0u8; 10];
        f.seek(SeekFrom::Start(pos)).ok()?;
        if f.read_exact(&mut hdr).is_err() {
            return None;
        }
        if let Some(tag_len) = id3v2_declared_len(&hdr) {
            pos = pos.saturating_add(tag_len as u64);
            if pos >= file_len {
                return None;
            }
        } else {
            break;
        }
    }
    f.seek(SeekFrom::Start(pos)).ok()?;
    let to_read = (file_len - pos).min(max_bytes as u64) as usize;
    let mut buf = vec![0u8; to_read];
    let n = f.read(&mut buf).ok()?;
    buf.truncate(n);
    Some(buf)
}

/// Parses an ADTS 7-byte header returning `(sample_rate, frame_len_bytes, samples_per_frame)`.
#[inline]
fn parse_adts_header(h: &[u8]) -> Option<(u32, usize, u64)> {
    if h.len() < 7 {
        return None;
    }
    // Syncword `0xFFF` + MPEG layer bits `(h[1] & 0x06) == 0x00` (distinct from MP3 layer != 00!).
    if h[0] != 0xFF || (h[1] & 0xF0) != 0xF0 || (h[1] & 0x06) != 0x00 {
        return None;
    }
    let sr_idx = ((h[2] >> 2) & 0x0F) as usize;
    let sr = *ADTS_SAMPLE_RATES.get(sr_idx)?;
    let frame_len = (((h[3] & 0x03) as usize) << 11)
        | ((h[4] as usize) << 3)
        | (((h[5] >> 5) & 0x07) as usize);
    if frame_len < 7 {
        return None;
    }
    let blocks = (h[6] & 0x03) as u64 + 1;
    Some((sr, frame_len, blocks * 1024))
}

/// True when the file contains raw ADTS AAC frames (checked via layer `00` and next-frame syncword).
pub fn is_adts(path: &Path) -> bool {
    let Some(head) = read_after_id3v2(path, 32 * 1024) else {
        return false;
    };
    is_adts_bytes(&head)
}

pub fn is_adts_bytes(data: &[u8]) -> bool {
    let start = skip_leading_id3v2(data);
    if start + 7 > data.len() {
        return false;
    }
    let Some((_, frame_len, _)) = parse_adts_header(&data[start..]) else {
        return false;
    };
    let next = start + frame_len;
    if next + 7 <= data.len() {
        parse_adts_header(&data[next..]).is_some()
    } else {
        next == data.len()
    }
}

fn scan_adts_frames_bytes(data: &[u8]) -> Option<(Vec<(u64, u64)>, u64, u32)> {
    let start = skip_leading_id3v2(data);
    let mut off = start;
    let mut frames: Vec<(u64, u64)> = Vec::new();
    let mut sample_rate = 0u32;
    let mut cum_samples = 0u64;

    while off + 7 <= data.len() {
        if let Some((sr, frame_len, spf)) = parse_adts_header(&data[off..]) {
            if off + frame_len > data.len() {
                break;
            }
            if sample_rate == 0 {
                sample_rate = sr;
            }
            frames.push((off as u64, cum_samples));
            cum_samples += spf;
            off += frame_len;
        } else if let Some(tag_len) = id3v2_declared_len(&data[off..]) {
            let next = off.saturating_add(tag_len).min(data.len());
            if next == off {
                break;
            }
            off = next;
        } else {
            // Resync by advancing to the next potential 0xFF sync byte if garbage/padding exists.
            off += 1;
            if frames.is_empty() && off.saturating_sub(start) > 4096 {
                return None;
            }
        }
    }

    if frames.is_empty() || sample_rate == 0 {
        return None;
    }
    Some((frames, cum_samples, sample_rate))
}

pub fn probe_adts_duration_bytes(data: &[u8]) -> Option<Duration> {
    let (_, total_samples, sample_rate) = scan_adts_frames_bytes(data)?;
    if total_samples == 0 || sample_rate == 0 {
        return None;
    }
    Some(Duration::from_secs_f64((total_samples as f64) / (sample_rate as f64)))
}

pub fn probe_adts_duration(path: &Path) -> Option<Duration> {
    let data = std::fs::read(path).ok()?;
    probe_adts_duration_bytes(&data)
}

/// Scans ADTS frame headers in `data` and returns `(byte_offset, actual_timestamp)` for `target_sec`,
/// keeping a ~1.25s tail margin (`55` frames) when possible so near-EOF seeks do not drain immediately.
pub fn scan_adts_seek_offset_bytes(data: &[u8], target_sec: f64) -> Option<(u64, Duration)> {
    let (frames, _, sample_rate) = scan_adts_frames_bytes(data)?;

    let clean_target = if target_sec.is_finite() {
        target_sec.max(0.0)
    } else {
        0.0
    };
    if clean_target <= 0.02 {
        return Some((frames[0].0, Duration::ZERO));
    }

    let max_idx = if frames.len() > 55 {
        frames.len() - 55
    } else {
        frames.len().saturating_sub(2)
    };
    let chosen = frames[..=max_idx]
        .partition_point(|&(_, s)| (s as f64) / (sample_rate as f64) <= clean_target)
        .saturating_sub(1);
    let (byte_off, samples) = frames[chosen];
    Some((
        byte_off,
        Duration::from_secs_f64((samples as f64) / (sample_rate as f64)),
    ))
}

pub fn scan_adts_seek_offset(path: &Path, target_sec: f64) -> Option<(u64, Duration)> {
    let data = std::fs::read(path).ok()?;
    scan_adts_seek_offset_bytes(&data, target_sec)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn make_adts_frame(frame_len: usize) -> Vec<u8> {
        let mut frame = vec![0u8; frame_len];
        // Syncword 0xFFF, MPEG-4 (ID=0), layer=00, no CRC (1): 0xFF, 0xF1
        frame[0] = 0xFF;
        frame[1] = 0xF1;
        // profile=AAC-LC (01 -> bits 7..6), sr_idx=4 (44100 Hz -> 0100 -> bits 5..2), ch=2
        frame[2] = (1 << 6) | (4 << 2);
        frame[3] = (2 << 6) | (((frame_len >> 11) & 0x03) as u8);
        frame[4] = ((frame_len >> 3) & 0xFF) as u8;
        frame[5] = (((frame_len & 0x07) << 5) as u8) | 0x1F;
        frame[6] = 0xFC; // 1 raw_data_block (1024 samples)
        frame
    }

    #[test]
    fn distinguishes_adts_from_mp3_and_skips_id3() {
        let f1 = make_adts_frame(200);
        let mut stream = Vec::new();
        for _ in 0..80 {
            stream.extend_from_slice(&f1);
        }
        assert!(is_adts_bytes(&stream));

        // Prefix with a 20-byte ID3v2 tag.
        let mut with_id3 = vec![b'I', b'D', b'3', 4, 0, 0, 0, 0, 0, 10];
        with_id3.extend_from_slice(&[0u8; 10]);
        with_id3.extend_from_slice(&stream);
        assert!(is_adts_bytes(&with_id3));

        // MP3 syncword `0xFF 0xFB` has layer bits `01` (not `00`) -> must NOT be ADTS.
        let mp3 = vec![0xFF, 0xFB, 0x90, 0x00, 0, 0, 0, 0, 0xFF, 0xFB, 0x90, 0x00, 0, 0, 0, 0];
        assert!(!is_adts_bytes(&mp3));
    }

    #[test]
    fn scan_adts_clamps_near_end_seeks() {
        let f1 = make_adts_frame(128);
        let mut stream = Vec::new();
        // 120 frames at 44100 Hz (1024 samples each) ≈ 2.786s
        for _ in 0..120 {
            stream.extend_from_slice(&f1);
        }
        let (off0, ts0) = scan_adts_seek_offset_bytes(&stream, 0.0).unwrap();
        assert_eq!(off0, 0);
        assert_eq!(ts0, Duration::ZERO);

        let (off_end, ts_end) = scan_adts_seek_offset_bytes(&stream, 10.0).unwrap();
        // Should clamp to len - 55 = frame index 65 -> 65 * 128 bytes
        assert_eq!(off_end, 65 * 128);
        let total_sec = (120.0 * 1024.0) / 44100.0;
        assert!(ts_end.as_secs_f64() < total_sec - 1.0);
    }

    #[test]
    fn offset_file_maps_start_zero_to_base() {
        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_adts_off_{}.bin", std::process::id()));
        {
            let mut f = File::create(&path).unwrap();
            f.write_all(b"0123456789ABCDEF").unwrap();
        }
        let mut off_f = OffsetFile::open_at(&path, 10).unwrap();
        let mut buf = [0u8; 4];
        off_f.read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"ABCD");
        assert_eq!(off_f.seek(SeekFrom::Start(0)).unwrap(), 0);
        off_f.read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"ABCD");
        assert_eq!(off_f.seek(SeekFrom::End(-2)).unwrap(), 4);
        let mut tail = [0u8; 2];
        off_f.read_exact(&mut tail).unwrap();
        assert_eq!(&tail, b"EF");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn probes_adts_duration_with_leading_and_midstream_id3() {
        let f1 = make_adts_frame(160);
        let mut stream = Vec::new();
        // Leading ID3v2 tag (10 + 16 = 26 bytes).
        stream.extend_from_slice(&[b'I', b'D', b'3', 4, 0, 0, 0, 0, 0, 16]);
        stream.extend_from_slice(&[0u8; 16]);
        for _ in 0..100 {
            stream.extend_from_slice(&f1);
        }
        // Mid-stream HLS segment ID3v2 tag containing fake ADTS sync bytes inside payload.
        stream.extend_from_slice(&[b'I', b'D', b'3', 4, 0, 0, 0, 0, 0, 20]);
        stream.extend_from_slice(&[0xFF, 0xF1, 0x50, 0x80, 0x01, 0x1F, 0xFC]);
        stream.extend_from_slice(&[0u8; 13]);
        for _ in 0..100 {
            stream.extend_from_slice(&f1);
        }

        let dur = probe_adts_duration_bytes(&stream).unwrap();
        let expected = (200.0 * 1024.0) / 44_100.0;
        assert!((dur.as_secs_f64() - expected).abs() < 1e-4);

        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_adts_dur_{}.aac", std::process::id()));
        std::fs::write(&path, &stream).unwrap();
        assert!(is_adts(&path));
        let file_dur = probe_adts_duration(&path).unwrap();
        assert!((file_dur.as_secs_f64() - expected).abs() < 1e-4);
        let _ = std::fs::remove_file(&path);
    }
}
