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

fn be32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

/// The boxes at this level: (type, payload start, end).
fn boxes(b: &[u8], mut at: usize, end: usize) -> Vec<([u8; 4], usize, usize)> {
    let mut out = Vec::new();
    while at + 8 <= end {
        let Some(size) = be32(b, at) else { break };
        let kind: [u8; 4] = b[at + 4..at + 8].try_into().unwrap_or([0; 4]);
        let (head, size) = match size {
            1 => match b.get(at + 8..at + 16) {
                Some(s) => (16, u64::from_be_bytes(s.try_into().unwrap_or([0; 8])) as usize),
                None => break,
            },
            0 => (8, end - at),
            s => (8, s as usize),
        };
        if size < head || at + size > end {
            break;
        }
        out.push((kind, at + head, at + size));
        at += size;
    }
    out
}

/// Depth-first: the first box of `kind` anywhere under [at, end).
fn find(b: &[u8], at: usize, end: usize, kind: &[u8; 4]) -> Option<(usize, usize)> {
    for (k, s, e) in boxes(b, at, end) {
        if &k == kind {
            return Some((s, e));
        }
        // Containers worth descending into (sample entries have a fixed header first).
        let inner = match &k {
            b"moov" | b"trak" | b"mdia" | b"minf" | b"stbl" | b"mvex" | b"moof" | b"traf" => Some(s),
            b"stsd" => Some(s + 8),
            b"mp4a" => Some(s + 28),
            _ => None,
        };
        if let Some(i) = inner.and_then(|i| find(b, i, e, kind)) {
            return Some(i);
        }
    }
    None
}

/// An MPEG-4 descriptor: (tag, payload start, end).
fn descriptor(b: &[u8], at: usize) -> Option<(u8, usize, usize)> {
    let tag = *b.get(at)?;
    let mut len = 0usize;
    let mut i = at + 1;
    for _ in 0..4 {
        let c = *b.get(i)?;
        i += 1;
        len = (len << 7) | (c & 0x7f) as usize;
        if c & 0x80 == 0 {
            break;
        }
    }
    (i + len <= b.len()).then_some((tag, i, i + len))
}

impl Remux {
    /// From the init segment (`ftyp` + `moov`). None = not AAC in MP4.
    pub fn new(init: &[u8]) -> Option<Remux> {
        let (s, e) = find(init, 0, init.len(), b"esds")?;
        // esds is a full box: version + flags, then the ES descriptor (tag 3).
        let (tag, es, es_end) = descriptor(&init[..e], s + 4)?;
        if tag != 3 {
            return None;
        }
        let flags = *init.get(es + 2)?;
        let mut at = es + 3;
        if flags & 0x80 != 0 {
            at += 2; // dependsOn_ES_ID
        }
        if flags & 0x40 != 0 {
            at += 1 + *init.get(at)? as usize; // URL
        }
        if flags & 0x20 != 0 {
            at += 2; // OCR_ES_ID
        }
        let (tag, dc, dc_end) = descriptor(&init[..es_end], at)?;
        if tag != 4 {
            return None;
        }
        // DecoderConfig: objectType, streamType, bufferSize(3), max/avg bitrate (4+4).
        let (tag, asc, _) = descriptor(&init[..dc_end], dc + 13)?;
        if tag != 5 {
            return None;
        }
        let a = *init.get(asc)?;
        let c = *init.get(asc + 1)?;
        let mut object_type = a >> 3;
        let freq_index = ((a & 7) << 1) | (c >> 7);
        let channels = (c >> 3) & 0xf;
        if object_type == 5 || object_type == 29 {
            object_type = 2; // HE-AAC: the LC core, SBR is signalled implicitly
        }
        if !(1..=4).contains(&object_type) || freq_index > 12 || channels == 0 || channels > 7 {
            return None;
        }
        let default_size = find(init, 0, init.len(), b"trex").and_then(|(s, _)| be32(init, s + 16)).unwrap_or(0);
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
        for (i, &(kind, moof_s, moof_e)) in top.iter().enumerate() {
            if &kind != b"moof" {
                continue;
            }
            any = true;
            let moof_start = moof_s - 8;
            // The mdat right after this moof: where samples sit without a data offset.
            // Beyond a partial buffer it isn't listed; then offsets are unknown (MAX).
            let mdat = top[i + 1..].iter().find(|b| &b.0 == b"mdat").map(|b| b.1).unwrap_or(usize::MAX);
            for (k, ts, te) in boxes(seg, moof_s, moof_e) {
                if &k != b"traf" {
                    continue;
                }
                let mut default_size = self.default_size;
                let mut base = None;
                if let Some((s, _)) = find(seg, ts, te, b"tfhd") {
                    let fl = be32(seg, s).unwrap_or(0) & 0xff_ffff;
                    let mut at = s + 8; // version/flags + track_ID
                    if fl & 0x01 != 0 {
                        base = be32(seg, at + 4).map(|lo| lo as usize); // 64-bit; low half suffices
                        at += 8;
                    }
                    if fl & 0x02 != 0 {
                        at += 4;
                    }
                    if fl & 0x08 != 0 {
                        at += 4;
                    }
                    if fl & 0x10 != 0 {
                        default_size = be32(seg, at).unwrap_or(default_size);
                    }
                }
                let Some((s, _)) = find(seg, ts, te, b"trun") else { continue };
                let fl = be32(seg, s).unwrap_or(0) & 0xff_ffff;
                let count = be32(seg, s + 4).unwrap_or(0) as usize;
                let mut at = s + 8;
                let mut data = mdat;
                if fl & 0x01 != 0 {
                    let off = be32(seg, at).unwrap_or(0) as i32 as i64;
                    data = (base.unwrap_or(moof_start) as i64 + off).max(0) as usize;
                    at += 4;
                }
                if fl & 0x04 != 0 {
                    at += 4;
                }
                for _ in 0..count {
                    if fl & 0x100 != 0 {
                        at += 4;
                    }
                    let size = if fl & 0x200 != 0 {
                        let v = be32(seg, at).unwrap_or(0) as usize;
                        at += 4;
                        v
                    } else {
                        default_size as usize
                    };
                    if fl & 0x400 != 0 {
                        at += 4;
                    }
                    if fl & 0x800 != 0 {
                        at += 4;
                    }
                    if size > 0 && size + 7 <= 0x1fff {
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
        let mut out = Vec::with_capacity(seg.len() + seg.len() / 40);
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
        Some(self.frames(head)?.iter().map(|(_, s)| s + 7).sum())
    }
}

/// An HLS media playlist: (the `EXT-X-MAP` init segment if any, the segment URLs),
/// relative entries resolved against the playlist's own URL.
pub fn playlist(m3u8: &str, url: &str) -> (Option<String>, Vec<String>) {
    let dir = url.split('?').next().unwrap_or(url).rsplit_once('/').map(|(d, _)| d).unwrap_or(url);
    let abs = |l: &str| if l.starts_with("http") { l.to_string() } else { format!("{dir}/{l}") };
    let mut init = None;
    let mut segs = Vec::new();
    for l in m3u8.lines().map(str::trim) {
        if let Some(rest) = l.strip_prefix("#EXT-X-MAP:") {
            if let Some(u) = rest.split("URI=\"").nth(1).and_then(|r| r.split('"').next()) {
                init = Some(abs(u));
            }
        } else if !l.is_empty() && !l.starts_with('#') {
            segs.push(abs(l));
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
}
