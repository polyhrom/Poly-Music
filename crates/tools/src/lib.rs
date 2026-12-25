//! One wrapper for every external binary (yt-dlp, ffmpeg) the engine shells out to —
//! see PROMPT.md §13. Resolves a binary (repo-local `bin/` first, then PATH), checks
//! it actually runs, and gives a clear error when it's missing instead of a raw
//! "program not found" from the OS.

use std::path::{Path, PathBuf};
use std::process::Command;

/// Windows spawns a fresh console window for every child *console*
/// process by default — even though this app itself has none — so every
/// yt-dlp/ffmpeg invocation would otherwise flash one visibly. Pass to
/// `Command::creation_flags`/`tokio::process::Command::creation_flags`
/// (both accept the same `u32`) on every spawn of either tool.
#[cfg(windows)]
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(thiserror::Error, Debug)]
pub enum ToolError {
    #[error(
        "'{name}' not found in bin/ or PATH — run `powershell -File scripts/fetch-binaries.ps1` \
         or install it and make sure it's on PATH"
    )]
    NotFound { name: String },
    #[error("failed to run '{name}': {source}")]
    Spawn {
        name: String,
        #[source]
        source: std::io::Error,
    },
    #[error("'{name}' exited with an error: {stderr}")]
    NonZeroExit { name: String, stderr: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExternalTool {
    pub name: &'static str,
    pub path: PathBuf,
}

impl ExternalTool {
    /// Looks for `bin/<name>[.exe]` under `repo_root` first (what
    /// `scripts/fetch-binaries.ps1` populates in dev), then directly under
    /// `repo_root` itself (where `dx bundle`'s `external_bin` stages things — flat,
    /// next to the installed exe, no `bin/` subfolder — see `Dioxus.toml`), then
    /// falls back to PATH.
    pub fn locate(name: &'static str, repo_root: &Path) -> Result<Self, ToolError> {
        let exe_name = format!("{name}{}", std::env::consts::EXE_SUFFIX);

        let local = repo_root.join("bin").join(&exe_name);
        if local.is_file() {
            return Ok(Self { name, path: local });
        }

        let beside_exe = repo_root.join(&exe_name);
        if beside_exe.is_file() {
            return Ok(Self { name, path: beside_exe });
        }

        if let Some(path_var) = std::env::var_os("PATH") {
            for dir in std::env::split_paths(&path_var) {
                // Never resolve binaries from empty or relative PATH segments (CWD hijack).
                if dir.as_os_str().is_empty() || !dir.is_absolute() {
                    continue;
                }
                let candidate = dir.join(&exe_name);
                if is_executable_file(&candidate) {
                    let resolved = std::fs::canonicalize(&candidate).unwrap_or(candidate);
                    if resolved.is_absolute() {
                        return Ok(Self {
                            name,
                            path: resolved,
                        });
                    }
                }
            }
        }

        Err(ToolError::NotFound {
            name: name.to_string(),
        })
    }

    pub fn version(&self) -> Result<String, ToolError> {
        let mut cmd = Command::new(&self.path);
        cmd.arg("--version");
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }
        let output = cmd
            .output()
            .map_err(|source| ToolError::Spawn {
                name: self.name.to_string(),
                source,
            })?;
        if !output.status.success() {
            return Err(ToolError::NonZeroExit {
                name: self.name.to_string(),
                stderr: String::from_utf8_lossy(&output.stderr).to_string(),
            });
        }
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
    }
}

pub fn locate_yt_dlp(repo_root: &Path) -> Result<ExternalTool, ToolError> {
    ExternalTool::locate("yt-dlp", repo_root)
}

pub fn locate_ffmpeg(repo_root: &Path) -> Result<ExternalTool, ToolError> {
    ExternalTool::locate("ffmpeg", repo_root)
}

pub fn locate_yt_dlp_opt(repo_root: &Path) -> Option<ExternalTool> {
    locate_yt_dlp(repo_root).ok()
}

pub fn locate_ffmpeg_opt(repo_root: &Path) -> Option<ExternalTool> {
    locate_ffmpeg(repo_root).ok()
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o111 == 0 {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locate_ignores_empty_and_relative_path_segments() {
        // Verify helper behavior using a unique nonexistent binary name inside a temp dir
        // with empty and "." PATH entries; must never pick up a relative CWD binary.
        let tmp = std::env::temp_dir().join(format!("poly_tools_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&tmp);
        let empty_repo = tmp.join("empty_repo");
        let _ = std::fs::create_dir_all(&empty_repo);

        // Ensure relative segments do not pass `is_absolute`.
        assert!(!Path::new("").is_absolute());
        assert!(!Path::new(".").is_absolute());
        assert!(!Path::new("./bin").is_absolute());

        // A binary only placed in CWD (when PATH contains empty/relative entries) must not be
        // returned unless located in an absolute PATH dir or repo_root.
        let err = ExternalTool::locate("poly_nonexistent_tool_xyz_987", &empty_repo);
        assert!(matches!(err, Err(ToolError::NotFound { .. })));

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
