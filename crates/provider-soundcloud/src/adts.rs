//! SoundCloud's AAC streams are HLS of fragmented MP4 (an init segment + `moof`/`mdat`
//! fragments). Players opened on one plain URL expect one continuous file, so the
//! fragments are rewritten here as an ADTS stream: every AAC frame with a 7-byte
//! header. Concatenated ADTS plays (and seeks by bitrate) like an MP3 does, and a
//! cached copy is an ordinary `.aac` file.

/// What every ADTS header repeats: from the init segment's `esds`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Remux {
    /// MPEG-4 audio object type (2 = AAC LC); HE-AAC is written as LC + implicit SBR.
    object_type: u8,
    freq_index: u8,
    channels: u8,
    /// `trex` default sample size, for fragments whose `trun` lists none.
    default_size: u32,
}

const MAX_MP4_DEPTH: usize = 16;
const MAX_TRUN_SAMPLES: usize = 65_536;

fn be32(b: &[u8], at: usize) -> Option<u32> {
    let end = at.checked_add(4)?;
    Some(u32::from_be_bytes(b.get(at..end)?.try_into().ok()?))
}

/// The boxes at this level: (type, box start, payload start, end).
fn boxes(b: &[u8], mut at: usize, end: usize) -> Vec<([u8; 4], usize, usize, usize)> {
    let end = end.min(b.len());
    let mut out = Vec::new();
    while let Some(hdr_end) = at.checked_add(8) {
        if hdr_end > end {
            break;
        }
        let Some(size) = be32(b, at) else { break };
        let kind: [u8; 4] = b[at + 4..hdr_end].try_into().unwrap_or([0; 4]);
        let (head, size) = match size {
            1 => {
                let Some(ext_end) = at.checked_add(16).filter(|&e| e <= end) else {
                    break;
                };
                let raw = u64::from_be_bytes(b[hdr_end..ext_end].try_into().unwrap_or([0; 8]));
                let Ok(sz) = usize::try_from(raw) else { break };
                (16usize, sz)
            }
            0 => (8usize, end - at),
            s => (8usize, s as usize),
        };
        if size < head {
            break;
        }
        let Some(box_end) = at.checked_add(size) else { break };
        if box_end > end {
            break;
        }
        let Some(payload_start) = at.checked_add(head) else { break };
        out.push((kind, at, payload_start, box_end));
        at = box_end;
    }
    out
}

/// Depth-first: the first box of `kind` anywhere under [at, end).
fn find(b: &[u8], at: usize, end: usize, kind: &[u8; 4]) -> Option<(usize, usize)> {
    find_depth(b, at, end, kind, 0)
}

fn find_depth(b: &[u8], at: usize, end: usize, kind: &[u8; 4], depth: usize) -> Option<(usize, usize)> {
    if depth > MAX_MP4_DEPTH || at > end || end > b.len() {
        return None;
    }
    for (k, _bs, s, e) in boxes(b, at, end) {
        if &k == kind {
            return Some((s, e));
        }
        // Containers worth descending into (sample entries have a fixed header first).
        let inner = match &k {
            b"moov" | b"trak" | b"mdia" | b"minf" | b"stbl" | b"mvex" | b"moof" | b"traf" => Some(s),
            b"stsd" => s.checked_add(8),
            b"mp4a" => s.checked_add(28),
            _ => None,
        };
        if let Some(i) = inner.and_then(|i| find_depth(b, i, e, kind, depth + 1)) {
            return Some(i);
        }
    }
    None
}

/// An MPEG-4 descriptor: (tag, payload start, end).
fn descriptor(b: &[u8], at: usize) -> Option<(u8, usize, usize)> {
    let tag = *b.get(at)?;
    let mut len = 0usize;
    let mut i = at.checked_add(1)?;
    for _ in 0..4 {
        let c = *b.get(i)?;
        i = i.checked_add(1)?;
        len = (len << 7) | (c & 0x7f) as usize;
        if c & 0x80 == 0 {
            break;
        }
    }
    let end = i.checked_add(len)?;
    (end <= b.len()).then_some((tag, i, end))
}

impl Remux {
    /// From the init segment (`ftyp` + `moov`). None = not AAC in MP4.
    pub fn new(init: &[u8]) -> Option<Remux> {
        let (s, e) = find(init, 0, init.len(), b"esds")?;
        // esds is a full box: version + flags, then the ES descriptor (tag 3).
        let (tag, es, es_end) = descriptor(&init[..e], s.checked_add(4)?)?;
        if tag != 3 {
            return None;
        }
        let es_slice = init.get(..es_end)?;
        let flags = *es_slice.get(es.checked_add(2)?)?;
        let mut at = es.checked_add(3)?;
        if flags & 0x80 != 0 {
            at = at.checked_add(2)?; // dependsOn_ES_ID
        }
        if flags & 0x40 != 0 {
            let url_len = *es_slice.get(at)? as usize;
            at = at.checked_add(1)?.checked_add(url_len)?; // URL
        }
        if flags & 0x20 != 0 {
            at = at.checked_add(2)?; // OCR_ES_ID
        }
        if at > es_end {
            return None;
        }
        let (tag, dc, dc_end) = descriptor(es_slice, at)?;
        if tag != 4 {
            return None;
        }
        // DecoderConfig: objectType, streamType, bufferSize(3), max/avg bitrate (4+4).
        let (tag, asc, asc_end) = descriptor(init.get(..dc_end)?, dc.checked_add(13)?)?;
        if tag != 5 {
            return None;
        }
        let asc_slice = init.get(..asc_end)?;
        let a = *asc_slice.get(asc)?;
        let c = *asc_slice.get(asc.checked_add(1)?)?;
        let mut object_type = a >> 3;
        let freq_index = ((a & 7) << 1) | (c >> 7);
        let channels = (c >> 3) & 0xf;
        if object_type == 5 || object_type == 29 {
            object_type = 2; // HE-AAC: the LC core, SBR is signalled implicitly
        }
        if !(1..=4).contains(&object_type) || freq_index > 12 || channels == 0 || channels > 7 {
            return None;
        }
        let default_size = find(init, 0, init.len(), b"trex")
            .and_then(|(s, e)| be32(&init[..e], s.checked_add(16)?))
            .unwrap_or(0);
        Some(Remux { object_type, freq_index, channels, default_size })
    }

    fn header(&self, frame: usize) -> [u8; 7] {
        let len = frame + 7;
        [
            0xff,
            0xf1, // MPEG-4, layer 0, no CRC
            ((self.object_type - 1) << 6) | (self.freq_index << 2) | (self.channels >> 2),
            ((self.channels & 3) << 6) | (len >> 11) as u8,
            (len >> 3) as u8,
            (((len & 7) as u8) << 5) | 0x1f,
            0xfc,
        ]
    }

    /// The AAC frames of a media segment (`moof` + `mdat` pairs, maybe `styp`/`sidx`
    /// too): (byte offset in `seg`, size). The offsets need the whole segment; the sizes
    /// only its `moof`, so the first few KB give the segment's ADTS length. None = no
    /// complete `moof` in `seg`.
    fn frames(&self, seg: &[u8]) -> Option<Vec<(usize, usize)>> {
        let mut out = Vec::new();
        let mut any = false;
        let top = boxes(seg, 0, seg.len());
        for (i, &(kind, moof_start, moof_s, moof_e)) in top.iter().enumerate() {
            if &kind != b"moof" {
                continue;
            }
            any = true;
            // The mdat right after this moof: where samples sit without a data offset.
            // Beyond a partial buffer it isn't listed; then offsets are unknown (MAX).
            let mdat = top[i + 1..].iter().find(|b| &b.0 == b"mdat").map(|b| b.2).unwrap_or(usize::MAX);
            for (k, _traf_start, ts, te) in boxes(seg, moof_s, moof_e) {
                if &k != b"traf" {
                    continue;
                }
                let mut default_size = self.default_size;
                let mut base = None;
                if let Some((s, tfhd_e)) = find(seg, ts, te, b"tfhd") {
                    let fl = be32(seg, s).unwrap_or(0) & 0xff_ffff;
                    let mut at = s.checked_add(8)?; // version/flags + track_ID
                    if fl & 0x01 != 0 {
                        if at.checked_add(8).is_some_and(|e| e <= tfhd_e) {
                            base = be32(seg, at + 4).map(|lo| lo as usize); // 64-bit; low half suffices
                        }
                        at = at.checked_add(8)?;
                    }
                    if fl & 0x02 != 0 {
                        at = at.checked_add(4)?;
                    }
                    if fl & 0x08 != 0 {
                        at = at.checked_add(4)?;
                    }
                    if fl & 0x10 != 0 && at.checked_add(4).is_some_and(|e| e <= tfhd_e) {
                        default_size = be32(seg, at).unwrap_or(default_size);
                    }
                }
                let Some((s, trun_e)) = find(seg, ts, te, b"trun") else { continue };
                let fl = be32(seg, s).unwrap_or(0) & 0xff_ffff;
                let count = be32(seg, s.checked_add(4)?).unwrap_or(0) as usize;
                if count > MAX_TRUN_SAMPLES {
                    return None;
                }
                let mut at = s.checked_add(8)?;
                if at > trun_e {
                    return None;
                }
                let mut data = mdat;
                if fl & 0x01 != 0 {
                    if at.checked_add(4)? > trun_e {
                        return None;
                    }
                    let off = be32(seg, at).unwrap_or(0) as i32 as i64;
                    let anchor = i64::try_from(base.unwrap_or(moof_start)).ok()?;
                    data = anchor.saturating_add(off).max(0) as usize;
                    at = at.checked_add(4)?;
                }
                if fl & 0x04 != 0 {
                    at = at.checked_add(4)?;
                    if at > trun_e {
                        return None;
                    }
                }
                let per_sample: usize =
                    usize::from(fl & 0x100 != 0) * 4
                    + usize::from(fl & 0x200 != 0) * 4
                    + usize::from(fl & 0x400 != 0) * 4
                    + usize::from(fl & 0x800 != 0) * 4;
                if per_sample > 0 {
                    let needed = count.checked_mul(per_sample)?;
                    if at.checked_add(needed)? > trun_e {
                        return None;
                    }
                }
                for _ in 0..count {
                    if out.len() >= MAX_TRUN_SAMPLES {
                        return None;
                    }
                    if fl & 0x100 != 0 {
                        at = at.checked_add(4)?;
                    }
                    let size = if fl & 0x200 != 0 {
                        let v = be32(seg, at)? as usize;
                        at = at.checked_add(4)?;
                        v
                    } else {
                        default_size as usize
                    };
                    if fl & 0x400 != 0 {
                        at = at.checked_add(4)?;
                    }
                    if fl & 0x800 != 0 {
                        at = at.checked_add(4)?;
                    }
                    if size > 0 && size.checked_add(7).is_some_and(|n| n <= 0x1fff) {
                        out.push((data, size));
                    }
                    data = data.saturating_add(size);
                }
            }
        }
        any.then_some(out)
    }

    /// One media segment as ADTS.
    pub fn segment(&self, seg: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(seg.len().saturating_add(seg.len() / 40));
        for (at, size) in self.frames(seg).unwrap_or_default() {
            let Some(frame) = at.checked_add(size).and_then(|e| seg.get(at..e)) else { break };
            out.extend_from_slice(&self.header(size));
            out.extend_from_slice(frame);
        }
        out
    }

    /// How many ADTS bytes [segment] will make of this segment, from its first bytes
    /// (enough to hold the `moof`). None = `head` doesn't hold a whole `moof` yet.
    pub fn segment_len(&self, head: &[u8]) -> Option<usize> {
        self.frames(head)?
            .iter()
            .try_fold(0usize, |acc, (_, s)| s.checked_add(7).and_then(|n| acc.checked_add(n)))
    }
}

const MAX_PLAYLIST_SEGMENTS: usize = 2048;

/// An HLS media playlist: (the `EXT-X-MAP` init segment if any, the segment URLs),
/// relative entries resolved strictly via RFC 3986 URL resolution against the playlist URL.
pub fn playlist(m3u8: &str, url: &str) -> (Option<String>, Vec<String>) {
    let Ok(base) = reqwest::Url::parse(url) else {
        return (None, Vec::new());
    };
    let resolve = |l: &str| base.join(l).ok().map(|u| u.to_string());
    let mut init = None;
    let mut segs = Vec::new();
    for l in m3u8.lines().map(str::trim) {
        if let Some(rest) = l.strip_prefix("#EXT-X-MAP:") {
            if let Some(u) = rest.split("URI=\"").nth(1).and_then(|r| r.split('"').next()) {
                init = resolve(u);
            }
        } else if !l.is_empty() && !l.starts_with('#') {
            if segs.len() >= MAX_PLAYLIST_SEGMENTS {
                break;
            }
            if let Some(resolved) = resolve(l) {
                segs.push(resolved);
            }
        }
    }
    (init, segs)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn playlist_with_init() {
        let m = "#EXTM3U
#EXT-X-MAP:URI=\"https://x.cloud/a/init.mp4\"
#EXTINF:10,
https://x.cloud/a/1.m4s
#EXTINF:10,
2.m4s
#EXT-X-ENDLIST
";
        let (init, segs) = playlist(m, "https://x.cloud/a/list.m3u8?sig=1");
        assert_eq!(init.as_deref(), Some("https://x.cloud/a/init.mp4"));
        assert_eq!(segs, vec!["https://x.cloud/a/1.m4s".to_string(), "https://x.cloud/a/2.m4s".to_string()]);
        // Pathless base URL must not allow authority hijack via relative entries.
        let (_, safe_segs) = playlist("#EXTM3U\n127.0.0.1:8093/x\n", "https://x.cloud?q=1");
        assert_eq!(safe_segs, vec!["https://x.cloud/127.0.0.1:8093/x".to_string()]);
    }

    fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut v = ((body.len() + 8) as u32).to_be_bytes().to_vec();
        v.extend_from_slice(kind);
        v.extend_from_slice(body);
        v
    }

    /// moof(traf(tfhd, trun with sizes + data offset)) + mdat of `frames`.
    fn fragment(frames: &[&[u8]]) -> Vec<u8> {
        let tfhd = bx(b"tfhd", &[0, 0, 0, 0, 0, 0, 0, 1]);
        let mut trun_body = vec![0, 0, 0x02, 0x01]; // data offset + sample sizes
        trun_body.extend_from_slice(&(frames.len() as u32).to_be_bytes());
        trun_body.extend_from_slice(&[0; 4]); // offset, patched below
        for f in frames {
            trun_body.extend_from_slice(&(f.len() as u32).to_be_bytes());
        }
        let off_at = trun_body.len() - 4 * frames.len() - 4;
        let build = |trun_body: &[u8]| bx(b"moof", &bx(b"traf", &[tfhd.clone(), bx(b"trun", trun_body)].concat()));
        let moof_len = build(&trun_body).len();
        trun_body[off_at..off_at + 4].copy_from_slice(&((moof_len + 8) as u32).to_be_bytes());
        let mut seg = build(&trun_body);
        seg.extend(bx(b"mdat", &frames.concat()));
        seg
    }

    #[test]
    fn segment_len_from_head_matches_output() {
        let r = Remux { object_type: 2, freq_index: 4, channels: 2, default_size: 0 };
        let a = [1u8; 300];
        let b = [2u8; 250];
        let seg = fragment(&[&a, &b, &a]);
        let out = r.segment(&seg);
        assert_eq!(out.len(), 850 + 3 * 7);
        assert_eq!(&out[7..307], &a[..]);
        // The moof alone (mdat cut off) is enough for the length.
        let head = &seg[..seg.len() - 400];
        assert_eq!(r.segment_len(head), Some(out.len()));
        assert_eq!(r.segment_len(&seg[..20]), None);
    }

    #[test]
    fn adts_header_lc_44k_stereo() {
        let r = Remux { object_type: 2, freq_index: 4, channels: 2, default_size: 0 };
        // 100-byte frame → frame length 107.
        assert_eq!(r.header(100), [0xff, 0xf1, 0x50, 0x80, 0x0d, 0x7f, 0xfc]);
    }

    #[test]
    fn malformed_trun_huge_count_and_truncated_entries_rejected() {
        // 1. Huge sample count with default_size > 0 and no per-sample sizes (previously ~68 GB OOM).
        let r = Remux { object_type: 2, freq_index: 4, channels: 2, default_size: 128 };
        let tfhd = bx(b"tfhd", &[0, 0, 0, 0, 0, 0, 0, 1]);
        let mut trun_body = vec![0, 0, 0x00, 0x00]; // flags = 0 (no per-sample fields)
        trun_body.extend_from_slice(&u32::MAX.to_be_bytes());
        let seg = bx(b"moof", &bx(b"traf", &[tfhd.clone(), bx(b"trun", &trun_body)].concat()));
        assert_eq!(r.frames(&seg), None);
        assert_eq!(r.segment_len(&seg), None);
        assert!(r.segment(&seg).is_empty());

        // 2. Per-sample sizes flag set (0x200) with count exceeding available trun bytes.
        let mut trun_trunc = vec![0, 0, 0x02, 0x00];
        trun_trunc.extend_from_slice(&100u32.to_be_bytes());
        trun_trunc.extend_from_slice(&16u32.to_be_bytes()); // only 1 entry instead of 100
        let seg_trunc = bx(b"moof", &bx(b"traf", &[tfhd, bx(b"trun", &trun_trunc)].concat()));
        assert_eq!(r.frames(&seg_trunc), None);
    }

    #[test]
    fn boxes_extended_size_overflow_and_recursion_limit() {
        // 64-bit extended box size = u64::MAX must NOT panic or loop.
        let mut evil = Vec::new();
        evil.extend_from_slice(&1u32.to_be_bytes());
        evil.extend_from_slice(b"moof");
        evil.extend_from_slice(&u64::MAX.to_be_bytes());
        assert!(boxes(&evil, 0, evil.len()).is_empty());

        // Deeply nested moov (> 16 levels) stops safely without stack overflow.
        let mut nested = bx(b"esds", &[0, 0, 0, 0]);
        for _ in 0..24 {
            nested = bx(b"moov", &nested);
        }
        assert_eq!(find(&nested, 0, nested.len(), b"esds"), None);

        // 64-bit extended-header moof records true box start offset (0, not payload - 8 = 8).
        let a = [7u8; 40];
        let tfhd = bx(b"tfhd", &[0, 0, 0, 0, 0, 0, 0, 1]);
        let mut trun_body = vec![0, 0, 0x02, 0x01]; // data_offset + sample_size
        trun_body.extend_from_slice(&1u32.to_be_bytes());
        trun_body.extend_from_slice(&[0; 4]);
        trun_body.extend_from_slice(&(a.len() as u32).to_be_bytes());
        let traf = bx(b"traf", &[tfhd, bx(b"trun", &trun_body)].concat());
        let moof_total = 16 + traf.len();
        // Patch data_offset = moof_total + 8 (start of mdat payload relative to moof_start = 0).
        let mut trun_body2 = trun_body;
        trun_body2[8..12].copy_from_slice(&((moof_total + 8) as u32).to_be_bytes());
        let traf2 = bx(
            b"traf",
            &[bx(b"tfhd", &[0, 0, 0, 0, 0, 0, 0, 1]), bx(b"trun", &trun_body2)].concat(),
        );
        let mut ext_moof = Vec::new();
        ext_moof.extend_from_slice(&1u32.to_be_bytes());
        ext_moof.extend_from_slice(b"moof");
        ext_moof.extend_from_slice(&(moof_total as u64).to_be_bytes());
        ext_moof.extend_from_slice(&traf2);
        ext_moof.extend_from_slice(&bx(b"mdat", &a));

        let r = Remux { object_type: 2, freq_index: 4, channels: 2, default_size: 0 };
        let out = r.segment(&ext_moof);
        assert_eq!(out.len(), a.len() + 7);
        assert_eq!(&out[7..], &a[..]);
    }

    #[test]
    fn remux_new_rejects_truncated_esds_and_asc_descriptors() {
        // Truncated ASC (tag 5, len 1 instead of 2) followed by valid trailing bytes outside ASC.
        // Without scoping to asc_end, Remux::new would read byte 1 from trailing padding!
        let mut esds_body = vec![0, 0, 0, 0]; // version + flags
        // Tag 3 (ES_Descr), len = 3 + 2 + 13 + 3 = 21
        let asc = [0x05u8, 0x01, 0x12]; // len=1 only (missing 2nd ASC byte)
        let mut dc = vec![0x04u8, (13 + asc.len()) as u8];
        dc.extend_from_slice(&[0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        dc.extend_from_slice(&asc);
        let mut es = vec![0x03u8, (3 + dc.len()) as u8, 0, 0, 0];
        es.extend_from_slice(&dc);
        esds_body.extend_from_slice(&es);
        // Trailing bytes inside esds box after ES_Descr that would form valid ASC 0x12, 0x10 if unscoped
        esds_body.extend_from_slice(&[0x10, 0x10, 0x10]);
        let init = bx(b"moov", &bx(b"esds", &esds_body));
        assert_eq!(Remux::new(&init), None);

        // Truncated ES_Descr (len=1, missing flags byte at es+2) with trailing bytes after es_end.
        let mut trunc_es = vec![0, 0, 0, 0, 0x03, 0x01, 0x00];
        trunc_es.extend_from_slice(&[0x00, 0x00, 0x04, 0x00]);
        let init2 = bx(b"moov", &bx(b"esds", &trunc_es));
        assert_eq!(Remux::new(&init2), None);
    }
}
