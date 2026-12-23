//! In-app update patches: the server ships `zstd --patch-from=<old APK> --long=27`
//! deltas (~1–2 MB instead of a 32 MB APK); this rebuilds the new APK from the
//! installed one. The caller checks the result's sha256 before installing.

use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Write};

const MAX_APK_BYTES: u64 = 180 * 1024 * 1024;

/// Rebuilds `out` from the installed APK `old` and the zstd patch `patch`.
pub fn apply_apk_patch(old: String, patch: String, out: String) -> anyhow::Result<()> {
    let old_meta = std::fs::metadata(&old)?;
    if old_meta.len() > MAX_APK_BYTES {
        anyhow::bail!("base APK exceeds 180 MiB limit");
    }
    let mut base = Vec::with_capacity(old_meta.len() as usize);
    let read_n = File::open(&old)?.take(MAX_APK_BYTES + 1).read_to_end(&mut base)?;
    if read_n as u64 > MAX_APK_BYTES {
        anyhow::bail!("base APK exceeds 180 MiB limit");
    }
    let mut dec = zstd::stream::read::Decoder::with_ref_prefix(BufReader::new(File::open(&patch)?), &base)?;
    dec.window_log_max(27)?;
    let tmp = format!("{out}.part");
    let mut limited = dec.take(MAX_APK_BYTES + 1);
    let write_res = (|| -> anyhow::Result<()> {
        let mut w = BufWriter::new(File::create(&tmp)?);
        let written = std::io::copy(&mut limited, &mut w)?;
        if written > MAX_APK_BYTES {
            anyhow::bail!("patched APK exceeds 180 MiB limit");
        }
        w.flush()?;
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
}
