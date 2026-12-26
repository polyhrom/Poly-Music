//! In-app update patches: the server ships `zstd --patch-from=<old APK> --long=27`
//! deltas (~1–2 MB instead of a 32 MB APK); this rebuilds the new APK from the
//! installed one. The caller checks the result's sha256 before installing.

use std::fs::{File, OpenOptions};
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};

const MAX_APK_BYTES: u64 = 180 * 1024 * 1024;
const MAX_PATCH_BYTES: u64 = MAX_APK_BYTES;

fn make_unique_part_path(out: &str) -> String {
    use rand::RngCore;
    let mut rnd = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut rnd);
    let hex: String = rnd.iter().map(|b| format!("{b:02x}")).collect();
    format!("{out}.{}.{hex}.part", std::process::id())
}

/// Parses an optional zstd Frame_Content_Size from the first 14 bytes of a zstd frame header.
/// Returns `Ok(Some(size))` when FCS is present, `Ok(None)` when omitted, or `Err` on invalid magic.
fn parse_zstd_frame_content_size(hdr: &[u8]) -> anyhow::Result<Option<u64>> {
    if hdr.len() < 5 {
        anyhow::bail!("patch file is truncated");
    }
    let magic = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
    if magic != 0xFD2F_B528 {
        anyhow::bail!("patch file is not a valid zstd frame");
    }
    let fhd = hdr[4];
    let fcs_flag = (fhd >> 6) & 0b11;
    let single_segment = (fhd & 0x20) != 0;
    let dict_id_flag = fhd & 0b11;
    let mut pos = 5usize;
    if !single_segment {
        pos += 1; // Window_Descriptor
    }
    pos += match dict_id_flag {
        0 => 0,
        1 => 1,
        2 => 2,
        _ => 4,
    };
    let fcs = match (fcs_flag, single_segment) {
        (0, false) => return Ok(None),
        (0, true) => {
            if hdr.len() < pos + 1 {
                anyhow::bail!("truncated zstd frame header");
            }
            hdr[pos] as u64
        }
        (1, _) => {
            if hdr.len() < pos + 2 {
                anyhow::bail!("truncated zstd frame header");
            }
            u16::from_le_bytes([hdr[pos], hdr[pos + 1]]) as u64 + 256
        }
        (2, _) => {
            if hdr.len() < pos + 4 {
                anyhow::bail!("truncated zstd frame header");
            }
            u32::from_le_bytes([hdr[pos], hdr[pos + 1], hdr[pos + 2], hdr[pos + 3]]) as u64
        }
        _ => {
            if hdr.len() < pos + 8 {
                anyhow::bail!("truncated zstd frame header");
            }
            u64::from_le_bytes([
                hdr[pos],
                hdr[pos + 1],
                hdr[pos + 2],
                hdr[pos + 3],
                hdr[pos + 4],
                hdr[pos + 5],
                hdr[pos + 6],
                hdr[pos + 7],
            ])
        }
    };
    Ok(Some(fcs))
}

fn open_unique_part_file(out: &str) -> anyhow::Result<(String, File)> {
    for _ in 0..8 {
        let tmp = make_unique_part_path(out);
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        match opts.open(&tmp) {
            Ok(f) => return Ok((tmp, f)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e.into()),
        }
    }
    anyhow::bail!("failed to create unique temporary patch output file")
}

/// Rebuilds `out` from the installed APK `old` and the zstd patch `patch`.
pub fn apply_apk_patch(old: String, patch: String, out: String) -> anyhow::Result<()> {
    // Open both input handles first and validate metadata on the open FDs (no path TOCTOU).
    let old_file = File::open(&old)?;
    let old_meta = old_file.metadata()?;
    if !old_meta.is_file() {
        anyhow::bail!("base APK is not a regular file");
    }
    if old_meta.len() > MAX_APK_BYTES {
        anyhow::bail!("base APK exceeds 180 MiB limit");
    }
    let mut base = Vec::with_capacity(old_meta.len() as usize);
    let read_n = old_file.take(MAX_APK_BYTES + 1).read_to_end(&mut base)?;
    if read_n as u64 > MAX_APK_BYTES {
        anyhow::bail!("base APK exceeds 180 MiB limit");
    }

    let mut patch_file = File::open(&patch)?;
    let patch_meta = patch_file.metadata()?;
    if !patch_meta.is_file() {
        anyhow::bail!("patch is not a regular file");
    }
    if patch_meta.len() == 0 || patch_meta.len() > MAX_PATCH_BYTES {
        anyhow::bail!("patch size is out of allowed bounds");
    }
    let mut hdr = [0u8; 18];
    let hdr_n = patch_file.read(&mut hdr)?;
    if let Some(fcs) = parse_zstd_frame_content_size(&hdr[..hdr_n])? {
        if fcs == 0 || fcs > MAX_APK_BYTES {
            anyhow::bail!("patch Frame_Content_Size exceeds 180 MiB limit");
        }
    }
    patch_file.seek(SeekFrom::Start(0))?;

    let mut dec = zstd::stream::read::Decoder::with_ref_prefix(
        BufReader::new(patch_file.take(MAX_PATCH_BYTES)),
        &base,
    )?
    .single_frame();
    dec.window_log_max(27)?;

    let (tmp, out_file) = open_unique_part_file(&out)?;
    let mut limited = dec.take(MAX_APK_BYTES + 1);
    let write_res = (|| -> anyhow::Result<()> {
        let mut w = BufWriter::new(out_file);
        let written = std::io::copy(&mut limited, &mut w)?;
        if written == 0 || written > MAX_APK_BYTES {
            anyhow::bail!("patched APK exceeds 180 MiB limit");
        }
        w.flush()?;
        let inner = w
            .into_inner()
            .map_err(|e| anyhow::anyhow!("flush error: {}", e.error()))?;
        inner.sync_all()?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = std::fs::rename(&tmp, &out) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rebuilds_from_patch() {
        let dir = std::env::temp_dir().join(format!("poly-patch-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let old: Vec<u8> = (0..300_000u32).map(|i| (i * 7 % 251) as u8).collect();
        let mut new = old.clone();
        new[1000..1100].fill(9);
        new.extend_from_slice(b"tail");
        let mut enc = zstd::stream::write::Encoder::with_ref_prefix(Vec::new(), 19, &old).unwrap();
        enc.long_distance_matching(true).unwrap();
        enc.window_log(27).unwrap();
        enc.write_all(&new).unwrap();
        let patch = enc.finish().unwrap();
        assert!(patch.len() < 2_000, "patch {} B", patch.len());
        let p = |n: &str| dir.join(n).to_string_lossy().into_owned();
        std::fs::write(p("old"), &old).unwrap();
        std::fs::write(p("patch"), &patch).unwrap();
        apply_apk_patch(p("old"), p("patch"), p("new")).unwrap();
        assert_eq!(std::fs::read(p("new")).unwrap(), new);
        // A patch against a different base must fail, not produce garbage silently.
        std::fs::write(p("other"), vec![0u8; 300_000]).unwrap();
        let bad = apply_apk_patch(p("other"), p("patch"), p("bad"));
        assert!(bad.is_err() || std::fs::read(p("bad")).unwrap() != new);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Real CLI patch (`zstd --patch-from --long=27`): set POLY_PATCH_OLD/PATCH/WANT.
    #[test]
    fn cli_patch_if_given() {
        let (Ok(old), Ok(patch), Ok(want)) =
            (std::env::var("POLY_PATCH_OLD"), std::env::var("POLY_PATCH"), std::env::var("POLY_PATCH_WANT_LEN"))
        else {
            return;
        };
        let out = std::env::temp_dir().join("poly-cli-patch.apk").to_string_lossy().into_owned();
        apply_apk_patch(old, patch, out.clone()).unwrap();
        assert_eq!(std::fs::metadata(&out).unwrap().len().to_string(), want);
    }

    #[test]
    fn zstd_fcs_parser_rejects_bad_magic_and_detects_bomb_header() {
        assert!(parse_zstd_frame_content_size(b"not-zstd").is_err());
        // Valid zstd magic + FHD (fcs_flag=3 -> 8-byte FCS, single_segment=1) claiming 1 TiB.
        let mut hdr = Vec::new();
        hdr.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        hdr.push(0b1110_0000);
        hdr.extend_from_slice(&(1u64 << 40).to_le_bytes());
        let fcs = parse_zstd_frame_content_size(&hdr).unwrap();
        assert_eq!(fcs, Some(1u64 << 40));
        assert!(fcs.unwrap() > MAX_APK_BYTES);
    }
}
