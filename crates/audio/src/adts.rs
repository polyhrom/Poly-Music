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
        let remaining = self.len.saturating_sub(self.pos);
        if remaining == 0 || buf.is_empty() {
            return Ok(0);
        }
        let max_read = (buf.len() as u64).min(remaining) as usize;
        let n = self.inner.read(&mut buf[..max_read])?;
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

/// Fixed-capacity sliding buffered reader over a `File` for streaming frame-header scans
/// without reading the entire audio file into RAM.
pub(crate) struct StreamReader {
    file: File,
    file_len: u64,
    file_pos: u64,
    buf: Vec<u8>,
    buf_start: u64,
    buf_len: usize,
}

impl StreamReader {
    const CAP: usize = 64 * 1024;

    pub(crate) fn open(path: &Path) -> std::io::Result<Self> {
        let file = File::open(path)?;
        let file_len = file.metadata()?.len();
        let cap = file_len.clamp(1, Self::CAP as u64) as usize;
        Ok(Self {
            file,
            file_len,
            file_pos: 0,
            buf: vec![0u8; cap],
            buf_start: 0,
            buf_len: 0,
        })
    }

    #[inline]
    pub(crate) fn file_len(&self) -> u64 {
        self.file_len
    }

    /// Returns a slice of at least `need.min(file_len - off)` bytes starting at `off`,
    /// or `&[]` if `off >= file_len`.
    pub(crate) fn peek_at(&mut self, off: u64, need: usize) -> std::io::Result<&[u8]> {
        if off >= self.file_len || need == 0 {
            return Ok(&[]);
        }
        let cap = self.buf.len();
        let want = (self.file_len - off).min(need.min(cap) as u64) as usize;
        let buf_end = self.buf_start.saturating_add(self.buf_len as u64);

        if off >= self.buf_start && off.saturating_add(want as u64) <= buf_end {
            let start = (off - self.buf_start) as usize;
            return Ok(&self.buf[start..self.buf_len]);
        }

        if off >= self.buf_start && off < buf_end {
            let shift = (off - self.buf_start) as usize;
            let keep = self.buf_len - shift;
            self.buf.copy_within(shift..self.buf_len, 0);
            self.buf_start = off;
            self.buf_len = keep;
        } else {
            self.buf_start = off;
            self.buf_len = 0;
        }

        let read_pos = self.buf_start.saturating_add(self.buf_len as u64);
        if self.file_pos != read_pos {
            self.file.seek(SeekFrom::Start(read_pos))?;
            self.file_pos = read_pos;
        }

        while self.buf_len < want {
            let n = self.file.read(&mut self.buf[self.buf_len..])?;
            if n == 0 {
                self.file_len = self.buf_start.saturating_add(self.buf_len as u64);
                break;
            }
            self.buf_len += n;
            self.file_pos = self.file_pos.saturating_add(n as u64);
        }
        Ok(&self.buf[..self.buf_len])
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

/// Returns the byte offset immediately after any leading ID3v2 tags (up to 8 chained tags),
/// or `0` if the file has no valid leading ID3v2 tag or tags cover the entire file.
pub(crate) fn leading_id3v2_end(path: &Path) -> u64 {
    let Ok(mut f) = File::open(path) else {
        return 0;
    };
    let Ok(meta) = f.metadata() else {
        return 0;
    };
    let file_len = meta.len();
    let mut pos = 0u64;
    for _ in 0..8 {
        if pos.saturating_add(10) > file_len {
            break;
        }
        let mut hdr = [0u8; 10];
        if f.seek(SeekFrom::Start(pos)).is_err() || f.read_exact(&mut hdr).is_err() {
            return 0;
        }
        if let Some(tag_len) = id3v2_declared_len(&hdr) {
            let next = pos.saturating_add(tag_len as u64);
            if next >= file_len {
                return 0;
            }
            pos = next;
        } else {
            break;
        }
    }
    pos
}

/// Hard cap on in-memory seek-index entries (`65_536 * 16 B == 1 MiB`) so huge or crafted
/// 7-byte ADTS / minimal MP3 streams cannot amplify RAM.
pub(crate) const MAX_INDEX_FRAMES: usize = 65_536;

/// Appends `(byte_off, cum_samples)` into a bounded seek index, halving and doubling `stride`
/// whenever `frames.len() >= MAX_INDEX_FRAMES` so entries stay uniformly distributed across
/// the entire stream while strictly capping memory at `<= MAX_INDEX_FRAMES`.
pub(crate) fn push_bounded_index_entry(
    frames: &mut Vec<(u64, u64)>,
    stride: &mut usize,
    frame_index: usize,
    entry: (u64, u64),
) {
    let s = (*stride).max(1);
    if frame_index % s != 0 {
        return;
    }
    if frames.len() >= MAX_INDEX_FRAMES {
        let mut write = 0usize;
        for read in (0..frames.len()).step_by(2) {
            frames[write] = frames[read];
            write += 1;
        }
        frames.truncate(write);
        *stride = s.saturating_mul(2);
        if frame_index % *stride != 0 {
            return;
        }
    }
    frames.push(entry);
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

#[allow(dead_code)]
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

/// Compact in-memory frame-offset index for O(log N) ADTS seeks without re-scanning disk.
#[derive(Debug, Clone)]
pub(crate) struct AdtsIndex {
    frames: Vec<(u64, u64)>,
    sample_rate: u32,
    stride: usize,
}

impl AdtsIndex {
    pub(crate) fn from_path(path: &Path) -> Option<Self> {
        let mut frames = Vec::new();
        let mut stride = 1usize;
        let (_, sample_rate) = scan_adts_stream(path, Some((&mut frames, &mut stride)))?;
        Some(Self {
            frames,
            sample_rate,
            stride,
        })
    }

    pub(crate) fn seek_offset(&self, target_sec: f64) -> Option<(u64, Duration)> {
        resolve_adts_seek(&self.frames, self.sample_rate, self.stride, target_sec)
    }
}

fn scan_adts_stream(
    path: &Path,
    mut frames_out: Option<(&mut Vec<(u64, u64)>, &mut usize)>,
) -> Option<(u64, u32)> {
    let mut sr = StreamReader::open(path).ok()?;
    let mut off = 0u64;
    while off < sr.file_len() {
        let hdr = sr.peek_at(off, 10).ok()?;
        let Some(tag_len) = id3v2_declared_len(hdr) else {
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
    let mut sample_rate = 0u32;
    let mut cum_samples = 0u64;

    while off.saturating_add(7) <= sr.file_len() {
        let hdr = sr.peek_at(off, 10).ok()?;
        if hdr.len() < 7 {
            break;
        }
        if let Some((sr_hz, frame_len, spf)) = parse_adts_header(hdr) {
            if off.saturating_add(frame_len as u64) > sr.file_len() {
                break;
            }
            if sample_rate == 0 {
                sample_rate = sr_hz;
            }
            if let Some((ref mut frames, ref mut stride)) = frames_out {
                push_bounded_index_entry(frames, stride, frame_count, (off, cum_samples));
            }
            frame_count += 1;
            cum_samples += spf;
            off += frame_len as u64;
        } else if let Some(tag_len) = id3v2_declared_len(hdr) {
            let next = off.saturating_add(tag_len as u64).min(sr.file_len());
            if next == off {
                break;
            }
            off = next;
        } else {
            // Resync by advancing to the next potential 0xFF sync byte if garbage/padding exists.
            off += 1;
            if frame_count == 0 && off.saturating_sub(start) > 4096 {
                return None;
            }
        }
    }

    if frame_count == 0 || sample_rate == 0 {
        return None;
    }
    Some((cum_samples, sample_rate))
}

fn resolve_adts_seek(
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

    let tail_entries = if stride <= 1 {
        55usize
    } else {
        (55usize / stride).max(2)
    };
    let max_idx = if frames.len() > tail_entries {
        frames.len() - tail_entries
    } else {
        frames.len().saturating_sub(2)
    };
    let chosen = frames[..=max_idx]
        .partition_point(|&(_, s)| (s as f64) / (sample_rate as f64) <= clean_target)
        .saturating_sub(1);
    let (byte_off, samples) = frames[chosen];
    Some((
        byte_off,
        Duration::try_from_secs_f64((samples as f64) / (sample_rate as f64))
            .unwrap_or(Duration::ZERO),
    ))
}

#[allow(dead_code)]
pub fn probe_adts_duration_bytes(data: &[u8]) -> Option<Duration> {
    let (_, total_samples, sample_rate) = scan_adts_frames_bytes(data)?;
    if total_samples == 0 || sample_rate == 0 {
        return None;
    }
    Duration::try_from_secs_f64((total_samples as f64) / (sample_rate as f64)).ok()
}

pub fn probe_adts_duration(path: &Path) -> Option<Duration> {
    let (total_samples, sample_rate) = scan_adts_stream(path, None)?;
    if total_samples == 0 || sample_rate == 0 {
        return None;
    }
    Duration::try_from_secs_f64((total_samples as f64) / (sample_rate as f64)).ok()
}

/// Scans ADTS frame headers in `data` and returns `(byte_offset, actual_timestamp)` for `target_sec`,
/// keeping a ~1.25s tail margin (`55` frames) when possible so near-EOF seeks do not drain immediately.
#[allow(dead_code)]
pub fn scan_adts_seek_offset_bytes(data: &[u8], target_sec: f64) -> Option<(u64, Duration)> {
    let (frames, _, sample_rate) = scan_adts_frames_bytes(data)?;
    resolve_adts_seek(&frames, sample_rate, 1, target_sec)
}

#[allow(dead_code)]
pub fn scan_adts_seek_offset(path: &Path, target_sec: f64) -> Option<(u64, Duration)> {
    AdtsIndex::from_path(path)?.seek_offset(target_sec)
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

    #[test]
    fn streaming_adts_scan_matches_bytes_across_64k_buffer_boundaries() {
        let f_short = make_adts_frame(193);
        let f_long = make_adts_frame(337);
        let mut stream = Vec::new();
        // Leading ID3v2 tag > 64 KiB so StreamReader must skip past the initial window.
        let big_payload = 70_000usize;
        stream.extend_from_slice(&[
            b'I',
            b'D',
            b'3',
            4,
            0,
            0,
            ((big_payload >> 21) & 0x7F) as u8,
            ((big_payload >> 14) & 0x7F) as u8,
            ((big_payload >> 7) & 0x7F) as u8,
            (big_payload & 0x7F) as u8,
        ]);
        stream.extend_from_slice(&vec![0u8; big_payload]);
        // ~600 frames (~160 KB) crossing multiple 64 KiB buffer slides + mid-stream ID3.
        for i in 0..600usize {
            if i == 250 || i == 480 {
                stream.extend_from_slice(&[b'I', b'D', b'3', 4, 0, 0, 0, 0, 0, 12]);
                stream.extend_from_slice(&[0xFF, 0xF1, 0x50, 0x80, 0x01, 0x1F, 0xFC, 0, 0, 0, 0, 0]);
            }
            if i % 2 == 0 {
                stream.extend_from_slice(&f_short);
            } else {
                stream.extend_from_slice(&f_long);
            }
        }

        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_adts_stream_{}.aac", std::process::id()));
        std::fs::write(&path, &stream).unwrap();

        assert_eq!(probe_adts_duration(&path), probe_adts_duration_bytes(&stream));
        let idx = AdtsIndex::from_path(&path).unwrap();
        for t in [0.0, 0.5, 3.25, 7.9, 12.0, 30.0] {
            let expected = scan_adts_seek_offset_bytes(&stream, t);
            assert_eq!(scan_adts_seek_offset(&path, t), expected);
            assert_eq!(idx.seek_offset(t), expected);
        }

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn offset_file_clamps_reads_when_file_grows() {
        let dir = std::env::temp_dir();
        let path = dir.join(format!("poly_adts_grow_{}.bin", std::process::id()));
        std::fs::write(&path, b"0123456789ABCDEF").unwrap();
        let mut off_f = OffsetFile::open_at(&path, 10).unwrap();
        // Append extra bytes after opening; OffsetFile must not read past its recorded len (6).
        {
            let mut app = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
            app.write_all(b"ZZZZZZZZ").unwrap();
        }
        let mut out = Vec::new();
        off_f.read_to_end(&mut out).unwrap();
        assert_eq!(&out, b"ABCDEF");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn bounded_index_downsamples_large_frame_counts() {
        let mut frames = Vec::new();
        let mut stride = 1usize;
        for i in 0..140_000usize {
            push_bounded_index_entry(&mut frames, &mut stride, i, (i as u64 * 7, i as u64 * 1024));
            assert!(frames.len() <= MAX_INDEX_FRAMES);
        }
        assert!(stride >= 4);
        assert!(!frames.is_empty());
        assert_eq!(frames[0], (0, 0));
    }
}
