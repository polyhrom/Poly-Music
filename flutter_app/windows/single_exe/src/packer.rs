use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::{Cursor, Write};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

const BUNDLE_MAGIC: &[u8; 8] = b"PLYBND01";
const TRAILER_MAGIC: &[u8; 8] = b"POLYSFX1";
const ZSTD_LEVEL: i32 = 19;

fn should_skip_file(path: &Path) -> bool {
    let Some(ext) = path.extension().and_then(|s| s.to_str()) else {
        return false;
    };
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "pdb" | "exp" | "lib" | "ilk"
    )
}

fn collect_dir(
    root: &Path,
    dir: &Path,
    entries: &mut BTreeMap<String, Vec<u8>>,
) -> Result<(), Box<dyn std::error::Error>> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let meta = entry.metadata()?;
        if meta.is_dir() {
            collect_dir(root, &path, entries)?;
        } else if meta.is_file() {
            if should_skip_file(&path) {
                continue;
            }
            let rel = path.strip_prefix(root)?;
            let rel_str = rel
                .iter()
                .map(|c| c.to_string_lossy())
                .collect::<Vec<_>>()
                .join("/");
            let data = fs::read(&path)?;
            entries.insert(rel_str, data);
        }
    }
    Ok(())
}

fn collect_vc_redist(
    vc_dir: &Path,
    entries: &mut BTreeMap<String, Vec<u8>>,
) -> Result<usize, Box<dyn std::error::Error>> {
    let mut added = 0usize;
    for entry in fs::read_dir(vc_dir)? {
        let entry = entry?;
        let path = entry.path();
        if !entry.metadata()?.is_file() {
            continue;
        }
        let is_dll = path
            .extension()
            .and_then(|s| s.to_str())
            .map(|ext| ext.eq_ignore_ascii_case("dll"))
            .unwrap_or(false);
        if !is_dll {
            continue;
        }
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if !entries.contains_key(name) {
            entries.insert(name.to_string(), fs::read(&path)?);
            added += 1;
        }
    }
    Ok(added)
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = env::args().collect();
    if args.len() < 4 || args.len() > 5 {
        eprintln!(
            "Usage: {} <stub_exe> <release_dir> <out_exe> [vc_redist_dir]",
            args.first().map(String::as_str).unwrap_or("poly_packer")
        );
        std::process::exit(2);
    }

    let stub_path = PathBuf::from(&args[1]);
    let release_dir = PathBuf::from(&args[2]);
    let out_exe = PathBuf::from(&args[3]);
    let vc_redist_dir = args.get(4).map(PathBuf::from);

    let stub_bytes = fs::read(&stub_path)?;
    let mut entries = BTreeMap::<String, Vec<u8>>::new();
    collect_dir(&release_dir, &release_dir, &mut entries)?;

    let mut vc_added = 0usize;
    if let Some(vc_dir) = vc_redist_dir {
        if vc_dir.is_dir() {
            vc_added = collect_vc_redist(&vc_dir, &mut entries)?;
        }
    }

    let total_raw: usize = entries.values().map(|v| v.len()).sum();
    let mut raw_bundle = Vec::with_capacity(total_raw + entries.len() * 64 + 16);
    raw_bundle.extend_from_slice(BUNDLE_MAGIC);
    let count: u32 = entries
        .len()
        .try_into()
        .map_err(|_| "too many files in bundle")?;
    raw_bundle.extend_from_slice(&count.to_le_bytes());

    for (rel_path, data) in &entries {
        let path_bytes = rel_path.as_bytes();
        let path_len: u32 = path_bytes
            .len()
            .try_into()
            .map_err(|_| "relative path too long")?;
        let data_len: u64 = data.len() as u64;
        raw_bundle.extend_from_slice(&path_len.to_le_bytes());
        raw_bundle.extend_from_slice(path_bytes);
        raw_bundle.extend_from_slice(&data_len.to_le_bytes());
        raw_bundle.extend_from_slice(data);
    }

    let compressed = zstd::stream::encode_all(Cursor::new(&raw_bundle), ZSTD_LEVEL)?;
    let sha256: [u8; 32] = Sha256::digest(&compressed).into();

    if let Some(parent) = out_exe.parent() {
        fs::create_dir_all(parent)?;
    }

    let tmp_out = out_exe.with_extension("exe.tmp");
    {
        let mut f = fs::File::create(&tmp_out)?;
        f.write_all(&stub_bytes)?;
        f.write_all(&compressed)?;
        f.write_all(&(stub_bytes.len() as u64).to_le_bytes())?;
        f.write_all(&(compressed.len() as u64).to_le_bytes())?;
        f.write_all(&sha256)?;
        f.write_all(TRAILER_MAGIC)?;
        f.flush()?;
    }

    if out_exe.exists() {
        let _ = fs::remove_file(&out_exe);
    }
    fs::rename(&tmp_out, &out_exe)?;

    let final_size = stub_bytes.len() + compressed.len() + 56;
    println!(
        "Packed {} files ({} VC++ CRT DLLs) -> {} | raw {:.2} MB -> compressed {:.2} MB | PolyMusic.exe {:.2} MB",
        entries.len(),
        vc_added,
        out_exe.display(),
        total_raw as f64 / (1024.0 * 1024.0),
        compressed.len() as f64 / (1024.0 * 1024.0),
        final_size as f64 / (1024.0 * 1024.0),
    );
    Ok(())
}
