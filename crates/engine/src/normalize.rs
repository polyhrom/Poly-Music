//! Loudness normalization (Stage 6) — opt-in per track, not run automatically on
//! download/scan (ffmpeg has to decode the whole file, which would make those slower).
//! v1 is a simple mean-volume match via ffmpeg's `volumedetect` filter, not true LUFS —
//! good enough to stop a quiet rip and a loud one from being jarringly different.

use std::path::Path;
use std::process::Command;

use polyhrome_tools::ExternalTool;

use crate::EngineError;

/// Target average loudness in dBFS. ffmpeg's `volumedetect` reports `mean_volume` in
/// the same scale, so `gain_db = TARGET_MEAN_DB - mean_volume` roughly equalizes it.
const TARGET_MEAN_DB: f64 = -18.0;
/// Keep the correction inside a range that can't make a track distorted or inaudible
/// even if `volumedetect`'s reading is off for an unusual file (near-silent intro, etc).
const MAX_GAIN_DB: f64 = 12.0;

pub fn analyze_gain(ffmpeg: &ExternalTool, file_path: &Path) -> Result<f64, EngineError> {
    let null_sink = if cfg!(windows) { "NUL" } else { "/dev/null" };
    let mut cmd = Command::new(&ffmpeg.path);
    cmd.args(["-hide_banner", "-nostats", "-i"])
        .arg(file_path)
        .args(["-af", "volumedetect", "-f", "null", null_sink]);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(polyhrome_tools::CREATE_NO_WINDOW);
    }
    let output = cmd
        .output()
        .map_err(|e| EngineError::Normalize(format!("не удалось запустить ffmpeg: {e}")))?;

    let stderr = String::from_utf8_lossy(&output.stderr);
    let mean_volume = parse_mean_volume(&stderr)
        .ok_or_else(|| EngineError::Normalize("ffmpeg не вернул mean_volume".to_string()))?;

    let gain = (TARGET_MEAN_DB - mean_volume).clamp(-MAX_GAIN_DB, MAX_GAIN_DB);
    Ok(gain)
}

/// Looks for ffmpeg's `[Parsed_volumedetect_0 @ ...] mean_volume: -18.3 dB` line.
fn parse_mean_volume(ffmpeg_stderr: &str) -> Option<f64> {
    for line in ffmpeg_stderr.lines() {
        let Some(rest) = line.split("mean_volume:").nth(1) else {
            continue;
        };
        let number = rest.trim().trim_end_matches("dB").trim();
        if let Ok(value) = number.parse::<f64>() {
            return Some(value);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_mean_volume_from_typical_ffmpeg_output() {
        let stderr = "[Parsed_volumedetect_0 @ 0x0] n_samples: 123\n\
                       [Parsed_volumedetect_0 @ 0x0] mean_volume: -21.4 dB\n\
                       [Parsed_volumedetect_0 @ 0x0] max_volume: -3.1 dB\n";
        assert_eq!(parse_mean_volume(stderr), Some(-21.4));
    }

    #[test]
    fn returns_none_without_a_mean_volume_line() {
        assert_eq!(parse_mean_volume("no useful output here"), None);
    }
}
