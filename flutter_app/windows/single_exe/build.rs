use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn find_rc_exe() -> Option<PathBuf> {
    let kits_bin = PathBuf::from(r"C:\Program Files (x86)\Windows Kits\10\bin");
    if let Ok(entries) = fs::read_dir(&kits_bin) {
        let mut versions: Vec<PathBuf> = entries
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.is_dir())
            .collect();
        versions.sort();
        versions.reverse();
        for v in versions {
            let candidate = v.join("x64").join("rc.exe");
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn main() {
    println!("cargo:rerun-if-changed=stub.rc");
    println!("cargo:rerun-if-changed=../runner/resources/app_icon.ico");

    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }

    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR missing"));
    let res_path = out_dir.join("stub.res");
    let rc_exe = find_rc_exe().unwrap_or_else(|| PathBuf::from("rc.exe"));

    let status = Command::new(&rc_exe)
        .args(["/nologo", "/fo"])
        .arg(&res_path)
        .arg("stub.rc")
        .status()
        .unwrap_or_else(|e| panic!("failed to run {}: {e}", rc_exe.display()));

    assert!(status.success(), "rc.exe failed with status {status}");
    println!("cargo:rustc-link-arg-bin=poly_stub={}", res_path.display());
    println!("cargo:rustc-link-arg-bin=poly_stub=/DEPENDENTLOADFLAG:0x800");
}
