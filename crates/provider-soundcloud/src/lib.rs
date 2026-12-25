//! Built-in `Provider` for SoundCloud, backed by high-speed pooled API stream resolution
//! and fast FFmpeg streaming, with yt-dlp as fallback.
pub mod adts;

use std::io::Read;
use std::path::Path;
use std::sync::LazyLock;
use std::time::Duration;

use async_trait::async_trait;
use lofty::config::ParseOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::probe::Probe;
use polyhrome_shared::{
    DownloadOptions, DownloadResult, Provider, ProviderError, SearchCandidate, StreamInfo,
    TargetCodec,
};
use polyhrome_tools::ExternalTool;
use serde::Deserialize;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;

mod native;

pub use native::{artist_profile, collection, comment_times, suggest, trending};

/// SoundCloud's own "related tracks" — the wave's next step.
pub async fn related_tracks(permalink: &str) -> Result<Vec<polyhrome_shared::SearchCandidate>, ProviderError> {
    native::related(permalink).await
}

/// SoundCloud's own search (api-v2), no service needed — what the Flutter app uses.
pub async fn search_tracks(query: &str) -> Result<Vec<polyhrome_shared::SearchCandidate>, ProviderError> {
    native::search(query).await
}

/// A playable stream for a track: (signed URL, is it an HLS playlist).
pub async fn stream_source(permalink: &str) -> Result<(String, bool), ProviderError> {
    let (url, kind) = native::stream(permalink).await?;
    Ok((url, kind != native::StreamKind::Progressive))
}

/// Client strictly for local `yt-music-api` HTTP calls (no redirects, no proxy).
static LOCAL_API_CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(10))
        .build()
        .expect("provider-soundcloud LOCAL_API_CLIENT")
});

const MAX_LOCAL_API_JSON_BYTES: usize = 4 * 1024 * 1024;
const MAX_HTTP_DOWNLOAD_BYTES: u64 = 256 * 1024 * 1024;
const YTDLP_META_TIMEOUT: Duration = Duration::from_secs(45);
const YTDLP_SEARCH_TIMEOUT: Duration = Duration::from_secs(30);
const DOWNLOAD_CMD_TIMEOUT: Duration = Duration::from_secs(300);
const PREVIEW_CMD_TIMEOUT: Duration = Duration::from_secs(60);

async fn read_json_limited<T: serde::de::DeserializeOwned>(
    mut resp: reqwest::Response,
    max_bytes: usize,
) -> Option<T> {
    if let Some(len) = resp.content_length() {
        if len > max_bytes as u64 {
            return None;
        }
    }
    let mut buf = Vec::with_capacity(
        resp.content_length()
            .map(|n| (n as usize).min(max_bytes).min(64 * 1024))
            .unwrap_or(8 * 1024),
    );
    while let Some(chunk) = resp.chunk().await.ok()? {
        if buf.len().saturating_add(chunk.len()) > max_bytes {
            return None;
        }
        buf.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&buf).ok()
}

pub(crate) fn valid_soundcloud_url(id: &str) -> bool {
    if id.is_empty() || id.len() > 512 || id.starts_with('-') {
        return false;
    }
    if id.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        return false;
    }
    let Ok(u) = reqwest::Url::parse(id) else {
        return false;
    };
    if u.scheme() != "https" || !u.username().is_empty() || u.password().is_some() || u.port().is_some() {
        return false;
    }
    let Some(host) = u.host_str() else {
        return false;
    };
    matches!(
        host.to_ascii_lowercase().as_str(),
        "soundcloud.com" | "m.soundcloud.com" | "on.soundcloud.com"
    )
}

fn valid_soundcloud_external_id(id: &str) -> bool {
    valid_soundcloud_url(id)
        || (!id.is_empty() && id.len() <= 20 && id.bytes().all(|b| b.is_ascii_digit()))
}

fn safe_ffmpeg_https_url(u: &str) -> bool {
    native::is_sc_cdn_url(u)
}

fn is_audio_extension(ext: &str) -> bool {
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "mp3" | "m4a" | "opus" | "flac" | "aac" | "ogg" | "wav" | "webm"
    )
}

async fn find_downloaded_audio_file(
    temp_dir: &Path,
    preferred_ext: &str,
) -> Result<std::path::PathBuf, ProviderError> {
    let mut entries = tokio::fs::read_dir(temp_dir)
        .await
        .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
    let mut fallback: Option<std::path::PathBuf> = None;
    while let Some(entry) = entries
        .next_entry()
        .await
        .map_err(|e| ProviderError::ExternalTool(e.to_string()))?
    {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            continue;
        };
        if ext.eq_ignore_ascii_case(preferred_ext) {
            return Ok(path);
        }
        if fallback.is_none() && is_audio_extension(ext) {
            fallback = Some(path);
        }
    }
    fallback.ok_or_else(|| {
        ProviderError::ExternalTool("yt-dlp reported success but produced no audio file".into())
    })
}

#[derive(Clone, PartialEq)]
pub struct SoundcloudProvider {
    yt_dlp: Option<ExternalTool>,
    ffmpeg: Option<ExternalTool>,
}

impl SoundcloudProvider {
    fn api_base_url(&self) -> String {
        std::env::var("POLYHROME_SC_API_URL")
            .unwrap_or_else(|_| format!("{}/api/v1/soundcloud", polyhrome_shared::api_base()))
    }

    fn command(&self) -> Result<Command, ProviderError> {
        let yt_dlp = self.yt_dlp.as_ref().ok_or_else(|| {
            // Android has no yt-dlp: the service address is the actionable part.
            ProviderError::Network(format!(
                "сервис yt-music-api недоступен ({}); запусти его на ПК в той же сети \
                 или укажи адрес в настройках",
                polyhrome_shared::api_base()
            ))
        })?;
        let mut cmd = Command::new(&yt_dlp.path);
        cmd.kill_on_drop(true);
        cmd.env("PYTHONUTF8", "1").env("PYTHONIOENCODING", "utf-8");
        cmd.args(["--extractor-args", "soundcloud:skip=comments,description"]);
        #[cfg(windows)]
        cmd.creation_flags(polyhrome_tools::CREATE_NO_WINDOW);
        Ok(cmd)
    }

    /// On the phone there is no service or yt-dlp, so SoundCloud's own API goes
    /// first; on the desktop the service stays in front and native is the fallback.
    const fn native_first() -> bool {
        cfg!(target_os = "android")
    }

    /// Native api-v2 download into the output dir (ADTS `.aac` for HLS AAC, `.mp3` for MPEG).
    async fn native_download(&self, external_id: &str, options: &DownloadOptions) -> Result<DownloadResult, ProviderError> {
        let temp_dir = create_temp_download_dir(&options.output_dir).await?;
        let temp_file = temp_dir.join("track.part");
        let audio_format = match native::download_to(external_id, &temp_file, options.preview_seconds).await {
            Ok(ext) => ext,
            Err(e) => {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(e);
            }
        };
        finalize_download(&temp_dir, &temp_file, &options.output_dir, audio_format).await
    }

    pub fn new(repo_root: &Path) -> Result<Self, ProviderError> {
        let yt_dlp = polyhrome_tools::locate_yt_dlp_opt(repo_root);
        let ffmpeg = polyhrome_tools::locate_ffmpeg_opt(repo_root);
        Ok(Self { yt_dlp, ffmpeg })
    }

    /// Fast stream download and transcode via ffmpeg directly on the audio stream URL / HLS playlist.
    ///
    /// `options.target_codec == None` means "keep the source codec": ffmpeg remuxes with
    /// `-c:a copy`, which is bit-exact (SoundCloud's progressive stream is already an
    /// MP3, so re-encoding it would only add a second generation of loss) and skips the
    /// encoder entirely. Explicit user downloads still get the codec they asked for.
    async fn download_via_ffmpeg_stream(
        &self,
        stream_url: &str,
        thumbnail_url: Option<&str>,
        source_ext: Option<&str>,
        options: &DownloadOptions,
    ) -> Result<DownloadResult, ProviderError> {
        // A copy is only taken when the bitstream can go into a container the player's
        // decoder actually opens; otherwise fall back to a high-bitrate re-encode.
        let copy_target = match options.target_codec {
            None => copy_container(source_ext),
            Some(_) => None,
        };
        let copy_source = copy_target.is_some();
        let audio_format = match options.target_codec {
            Some(TargetCodec::Opus) => "opus",
            Some(TargetCodec::M4a) => "m4a",
            Some(TargetCodec::Mp3) => "mp3",
            Some(TargetCodec::Flac) => "flac",
            None => copy_target.unwrap_or("mp3"),
        };
        let quality_kbps = match options.target_bitrate_kbps {
            Some(kbps) if audio_format != "flac" => format!("{kbps}k"),
            _ => "192k".to_string(),
        };

        if !safe_ffmpeg_https_url(stream_url) {
            return Err(ProviderError::ExternalTool(
                "недопустимый URL аудиопотока для ffmpeg".into(),
            ));
        }
        let safe_thumb = thumbnail_url.filter(|u| safe_ffmpeg_https_url(u));

        let temp_dir = create_temp_download_dir(&options.output_dir).await?;

        let temp_file = temp_dir.join(format!("track.{audio_format}"));

        let ffmpeg = self.ffmpeg.as_ref().ok_or_else(|| {
            ProviderError::ExternalTool("ffmpeg недоступен на этой платформе".into())
        })?;
        let mut cmd = Command::new(&ffmpeg.path);
        cmd.kill_on_drop(true);
        cmd.arg("-y");
        #[cfg(windows)]
        cmd.creation_flags(polyhrome_tools::CREATE_NO_WINDOW);

        cmd.args([
            "-probesize",
            "32768",
            "-analyzeduration",
            "0",
            "-fflags",
            "+nobuffer+fastseek",
            "-protocol_whitelist",
            "https,tls,tcp",
        ]);

        let embed_cover = safe_thumb.is_some() && options.preview_seconds.is_none() && !copy_source;
        if let Some(secs) = options.preview_seconds {
            cmd.args(["-ss", "0", "-i", stream_url, "-t", &secs.to_string()]);
        } else if let Some(thumb) = safe_thumb.filter(|_| embed_cover) {
            cmd.args([
                "-i",
                stream_url,
                "-protocol_whitelist",
                "https,tls,tcp",
                "-i",
                thumb,
                "-map",
                "0:a",
                "-map",
                "1:v",
            ]);
        } else {
            cmd.args(["-i", stream_url]);
        }
        cmd.args(["-threads", "4"]);

        if copy_source {
            // Lossless remux — no encoder runs at all.
            cmd.args(["-c:a", "copy"]);
        } else {
            match audio_format {
                "mp3" => {
                    // No explicit bitrate ("авто") means quality-first: LAME V2 averages
                    // ~190 kbps and beats a fixed CBR of the same size.
                    match options.target_bitrate_kbps {
                        Some(_) => cmd.args(["-c:a", "libmp3lame", "-b:a", &quality_kbps]),
                        None => cmd.args(["-c:a", "libmp3lame", "-q:a", "2"]),
                    };
                    if embed_cover {
                        cmd.args([
                            "-c:v",
                            "mjpeg",
                            "-id3v2_version",
                            "3",
                            "-metadata:s:v",
                            "title=Album cover",
                            "-metadata:s:v",
                            "comment=Cover (front)",
                        ]);
                    }
                }
                "opus" => {
                    cmd.args(["-c:a", "libopus", "-b:a", &quality_kbps]);
                }
                "flac" => {
                    cmd.args(["-c:a", "flac"]);
                }
                "m4a" => {
                    cmd.args(["-c:a", "aac", "-b:a", &quality_kbps]);
                }
                _ => {
                    cmd.args(["-c:a", "libmp3lame", "-b:a", &quality_kbps]);
                }
            }
        }
        cmd.arg(&temp_file);

        let timeout = if options.preview_seconds.is_some() {
            PREVIEW_CMD_TIMEOUT
        } else {
            DOWNLOAD_CMD_TIMEOUT
        };
        let output = match tokio::time::timeout(timeout, cmd.output()).await {
            Ok(Ok(out)) => out,
            Ok(Err(e)) => {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(ProviderError::ExternalTool(e.to_string()));
            }
            Err(_) => {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(ProviderError::ExternalTool(
                    "ffmpeg stream download timed out".into(),
                ));
            }
        };

        if !output.status.success() {
            let _ = tokio::fs::remove_dir_all(&temp_dir).await;
            return Err(ProviderError::ExternalTool(format!(
                "ffmpeg stream download failed: {}",
                String::from_utf8_lossy(&output.stderr)
            )));
        }
        finalize_download(&temp_dir, &temp_file, &options.output_dir, audio_format).await
    }

    /// Direct HTTP download path for platforms without ffmpeg/yt-dlp (e.g. Android).
    /// Fetches a directly-decodable stream (m4a or mp3) via reqwest and writes it to disk.
    async fn download_via_http(
        &self,
        stream: &ApiStreamResponse,
        options: &DownloadOptions,
    ) -> Result<DownloadResult, ProviderError> {
        let (stream_url, audio_format) = select_http_stream_format(stream, options)?;
        if !native::is_sc_cdn_url(stream_url) {
            return Err(ProviderError::Network(
                "недопустимый URL медиапотока SoundCloud".to_string(),
            ));
        }

        let temp_dir = create_temp_download_dir(&options.output_dir).await?;

        let temp_file = temp_dir.join(format!("track.{audio_format}"));

        let mut response = native::MEDIA_CLIENT
            .get(stream_url)
            .send()
            .await
            .map_err(|e| ProviderError::Network(e.to_string()))?;

        if !response.status().is_success() {
            let _ = tokio::fs::remove_dir_all(&temp_dir).await;
            return Err(ProviderError::Network(format!(
                "HTTP stream download failed with status {}",
                response.status()
            )));
        }

        let mut file = tokio::fs::File::create(&temp_file)
            .await
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;

        use tokio::io::AsyncWriteExt;
        let mut written = 0u64;
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| ProviderError::Network(e.to_string()))?
        {
            if written.saturating_add(chunk.len() as u64) > MAX_HTTP_DOWNLOAD_BYTES {
                drop(file);
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(ProviderError::Network(
                    "поток превышает максимальный размер загрузки".to_string(),
                ));
            }
            file.write_all(&chunk)
                .await
                .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            written += chunk.len() as u64;
        }
        file.flush()
            .await
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        drop(file);

        // Note: Cover art and tag embedding skipped on direct HTTP download without ffmpeg;
        // the player UI falls back to the track's thumbnail URL instead.
        finalize_download(&temp_dir, &temp_file, &options.output_dir, audio_format).await
    }
}

// --- API Data Structures ---

#[allow(dead_code)]
#[derive(Debug, Deserialize)]
struct ApiArtist {
    name: String,
    #[serde(default)]
    id: Option<String>,
}

#[allow(dead_code)]
#[derive(Debug, Deserialize)]
struct ApiThumbnail {
    url: String,
}

#[allow(dead_code)]
#[derive(Debug, Deserialize)]
struct ApiSearchResult {
    #[serde(default)]
    result_type: String,
    id: Option<String>,
    title: String,
    #[serde(default)]
    artists: Vec<ApiArtist>,
    #[serde(default)]
    duration: Option<String>,
    #[serde(default)]
    thumbnails: Vec<ApiThumbnail>,
}

#[allow(dead_code)]
#[derive(Debug, Deserialize, Clone)]
struct AudioFormat {
    #[serde(default)]
    format_id: String,
    #[serde(default)]
    ext: String,
    #[serde(default)]
    bitrate_kbps: Option<f64>,
    #[serde(default)]
    codec: Option<String>,
    #[serde(default)]
    filesize_approx_bytes: Option<u64>,
    #[serde(default)]
    url: String,
}

#[allow(dead_code)]
#[derive(Debug, Deserialize, Clone)]
struct ApiStreamResponse {
    best_audio_url: String,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    artist: Option<String>,
    #[serde(default)]
    thumbnail_url: Option<String>,
    #[serde(default)]
    best_audio_ext: Option<String>,
    #[serde(default)]
    best_audio_codec: Option<String>,
    #[serde(default)]
    best_audio_bitrate_kbps: Option<f64>,
    #[serde(default)]
    formats: Vec<AudioFormat>,
}

fn select_http_stream_format<'a>(
    stream: &'a ApiStreamResponse,
    options: &DownloadOptions,
) -> Result<(&'a str, &'static str), ProviderError> {
    let is_m4a = |ext: &str| ext.eq_ignore_ascii_case("m4a") || ext.eq_ignore_ascii_case("mp4");
    let is_mp3 = |ext: &str| ext.eq_ignore_ascii_case("mp3") || ext.eq_ignore_ascii_case("mpga");

    // If best_audio_ext is already m4a/mp3 and no specific bitrate constraint is set,
    // use best_audio_url directly (only when pinned to SoundCloud's CDN).
    if options.target_bitrate_kbps.is_none() && native::is_sc_cdn_url(&stream.best_audio_url) {
        if let Some(ext) = stream.best_audio_ext.as_deref() {
            if is_m4a(ext) {
                return Ok((&stream.best_audio_url, "m4a"));
            }
            if is_mp3(ext) {
                return Ok((&stream.best_audio_url, "mp3"));
            }
        }
    }

    struct Candidate<'b> {
        url: &'b str,
        ext: &'static str,
        tier: u8,
        bitrate_kbps: Option<f64>,
    }

    let mut candidates: Vec<Candidate<'a>> = Vec::new();

    let mut classify = |url: &'a str, ext_opt: Option<&str>, codec_opt: Option<&str>, bitrate_kbps: Option<f64>| {
        if !native::is_sc_cdn_url(url) {
            return;
        }
        let ext_str = ext_opt.unwrap_or("");
        let codec_str = codec_opt.unwrap_or("").to_ascii_lowercase();

        if is_m4a(ext_str) {
            candidates.push(Candidate { url, ext: "m4a", tier: 0, bitrate_kbps });
        } else if is_mp3(ext_str) {
            candidates.push(Candidate { url, ext: "mp3", tier: 1, bitrate_kbps });
        } else if codec_str.starts_with("mp4a") || codec_str.contains("aac") {
            candidates.push(Candidate { url, ext: "m4a", tier: 2, bitrate_kbps });
        } else if codec_str.contains("mp3") || codec_str.contains("mpeg") {
            candidates.push(Candidate { url, ext: "mp3", tier: 3, bitrate_kbps });
        }
    };

    if !stream.best_audio_url.is_empty() {
        classify(
            &stream.best_audio_url,
            stream.best_audio_ext.as_deref(),
            stream.best_audio_codec.as_deref(),
            stream.best_audio_bitrate_kbps,
        );
    }

    for f in &stream.formats {
        classify(&f.url, Some(&f.ext), f.codec.as_deref(), f.bitrate_kbps);
    }

    if candidates.is_empty() {
        return Err(ProviderError::ExternalTool(
            "источник предоставляет только opus/webm аудио; для воспроизведения требуется ffmpeg".into(),
        ));
    }

    let best_tier = candidates.iter().map(|c| c.tier).min().unwrap();
    let tier_candidates: Vec<&Candidate<'a>> = candidates.iter().filter(|c| c.tier == best_tier).collect();

    let chosen = match options.target_bitrate_kbps {
        Some(target) => {
            let target_f = target as f64;
            tier_candidates
                .into_iter()
                .min_by(|a, b| {
                    let diff_a = (a.bitrate_kbps.unwrap_or(0.0) - target_f).abs();
                    let diff_b = (b.bitrate_kbps.unwrap_or(0.0) - target_f).abs();
                    diff_a.partial_cmp(&diff_b).unwrap_or(std::cmp::Ordering::Equal)
                })
                .unwrap()
        }
        None => {
            tier_candidates
                .into_iter()
                .max_by(|a, b| {
                    let br_a = a.bitrate_kbps.unwrap_or(0.0);
                    let br_b = b.bitrate_kbps.unwrap_or(0.0);
                    br_a.partial_cmp(&br_b).unwrap_or(std::cmp::Ordering::Equal)
                })
                .unwrap()
        }
    };

    Ok((chosen.url, chosen.ext))
}

/// Creates a scratch download directory, falling back to `<output_dir>/.polyhrome-tmp/<uuid>`
/// when `std::env::temp_dir()` is not writable (e.g. `/data/local/tmp` inside Android sandbox).
async fn create_temp_download_dir(output_dir: &str) -> Result<std::path::PathBuf, ProviderError> {
    let id = uuid::Uuid::new_v4().to_string();
    let sys_temp = std::env::temp_dir().join("polyhrome-downloads").join(&id);
    if tokio::fs::create_dir_all(&sys_temp).await.is_ok() {
        return Ok(sys_temp);
    }
    let fallback = Path::new(output_dir).join(".polyhrome-tmp").join(&id);
    tokio::fs::create_dir_all(&fallback)
        .await
        .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
    Ok(fallback)
}

/// Moves `src` to `dst`, falling back to `copy` + atomic sibling rename + `remove_file`
/// when `src` and `dst` live on different volumes (`EXDEV` / `ERROR_NOT_SAME_DEVICE`).
async fn move_downloaded_file(src: &Path, dst: &Path) -> Result<(), ProviderError> {
    if tokio::fs::rename(src, dst).await.is_ok() {
        return Ok(());
    }
    let stage = dst.with_extension(format!(
        "{}.part",
        dst.extension().and_then(|e| e.to_str()).unwrap_or("audio")
    ));
    if let Err(e) = tokio::fs::copy(src, &stage).await {
        let _ = tokio::fs::remove_file(&stage).await;
        return Err(ProviderError::ExternalTool(e.to_string()));
    }
    if let Err(e) = tokio::fs::rename(&stage, dst).await {
        let _ = tokio::fs::remove_file(&stage).await;
        return Err(ProviderError::ExternalTool(e.to_string()));
    }
    let _ = tokio::fs::remove_file(src).await;
    Ok(())
}

/// Parses 7/9-byte ADTS frame headers to compute `(bitrate_kbps, duration_sec)` when
/// `lofty` cannot read a raw/tagless ADTS `.aac` stream.
fn adts_stream_stats(path: &Path) -> Option<(Option<i32>, f64)> {
    const RATES: [u32; 13] = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
    ];
    let bytes = std::fs::read(path).ok()?;
    let mut pos = 0usize;
    let mut frames = 0u64;
    let mut sample_rate = 0u32;
    while pos + 7 <= bytes.len() {
        if bytes[pos] != 0xFF || (bytes[pos + 1] & 0xF6) != 0xF0 {
            break;
        }
        let sr_idx = ((bytes[pos + 2] >> 2) & 0x0F) as usize;
        let sr = *RATES.get(sr_idx)?;
        let frame_len = (((bytes[pos + 3] & 0x03) as usize) << 11)
            | ((bytes[pos + 4] as usize) << 3)
            | (((bytes[pos + 5] >> 5) & 0x07) as usize);
        if frame_len < 7 || pos + frame_len > bytes.len() {
            break;
        }
        sample_rate = sr;
        frames += 1;
        pos += frame_len;
    }
    if frames == 0 || sample_rate == 0 {
        return None;
    }
    let duration_sec = (frames as f64 * 1024.0) / sample_rate as f64;
    let bitrate_kbps = (duration_sec > 0.0)
        .then(|| ((pos as f64 * 8.0) / (duration_sec * 1000.0)).round() as i32);
    Some((bitrate_kbps, duration_sec))
}

async fn finalize_download(
    temp_dir: &Path,
    temp_file: &Path,
    output_dir: &str,
    audio_format: &str,
) -> Result<DownloadResult, ProviderError> {
    let file_name = format!("{}.{audio_format}", uuid::Uuid::new_v4());
    let final_path = Path::new(output_dir).join(&file_name);
    if let Some(parent) = final_path.parent() {
        tokio::fs::create_dir_all(parent)
            .await
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
    }
    if let Err(e) = move_downloaded_file(temp_file, &final_path).await {
        let _ = tokio::fs::remove_dir_all(temp_dir).await;
        return Err(e);
    }
    let _ = tokio::fs::remove_dir_all(temp_dir).await;

    let file_hash =
        hash_file(&final_path).map_err(|e| ProviderError::ExternalTool(e.to_string()))?;

    let (codec, bitrate_kbps, duration_sec) = match Probe::open(&final_path)
        .and_then(|p| p.options(ParseOptions::new().read_tags(false).read_cover_art(false)).read())
    {
        Ok(tagged) => {
            let properties = tagged.properties();
            let mut dur = properties.duration().as_secs_f64();
            let mut br = properties.audio_bitrate().map(|b| b as i32);
            if dur <= 0.0 && audio_format.eq_ignore_ascii_case("aac") {
                if let Some((adts_br, adts_dur)) = adts_stream_stats(&final_path) {
                    dur = adts_dur;
                    br = br.or(adts_br);
                }
            }
            (format!("{:?}", tagged.file_type()), br, dur)
        }
        Err(_) if audio_format.eq_ignore_ascii_case("aac") => {
            if let Some((br, dur)) = adts_stream_stats(&final_path) {
                ("Aac".to_string(), br, dur)
            } else {
                return Err(ProviderError::ExternalTool(
                    "скачанный AAC-поток повреждён или не содержит ADTS-фреймов".into(),
                ));
            }
        }
        Err(e) => return Err(ProviderError::ExternalTool(e.to_string())),
    };

    Ok(DownloadResult {
        file_path: final_path.to_string_lossy().to_string(),
        file_hash,
        codec,
        bitrate_kbps,
        duration_sec,
    })
}

/// Container that a stream of this codec can be remuxed into with `-c:a copy` *and*
/// that the player's decoder opens. `None` means there's no lossless route, so the
/// caller must re-encode.
///
/// SoundCloud's progressive streams are MP3 (`audio/mpeg`); its HLS ones are AAC,
/// which goes into ADTS (`.aac`) rather than `.m4a` — rodio 0.19's MP4 reader panics
/// probing gapless metadata, while raw ADTS decodes fine.
fn copy_container(source_ext: Option<&str>) -> Option<&'static str> {
    let raw = source_ext.unwrap_or("").to_ascii_lowercase();
    if raw.contains("mpeg") || raw.contains("mp3") {
        return Some("mp3");
    }
    if raw.contains("mp4a") || raw.contains("aac") {
        return Some("aac");
    }
    match raw.as_str() {
        "mp4" | "m4a" => Some("aac"),
        "flac" => Some("flac"),
        "wav" => Some("wav"),
        _ => None,
    }
}

/// Container to report for a stream URL, for callers that just need a codec label.
fn normalize_container(source_ext: Option<&str>) -> &'static str {
    copy_container(source_ext).unwrap_or("unknown")
}

#[derive(Debug, Deserialize)]
struct ScEntry {
    title: String,
    #[serde(default)]
    artist: Option<String>,
    #[serde(default)]
    uploader: Option<String>,
    #[serde(default)]
    duration: Option<f64>,
    webpage_url: String,
    #[serde(default)]
    thumbnails: Vec<Thumbnail>,
    #[serde(default)]
    description: Option<String>,
}

#[derive(Debug, Deserialize)]
struct Thumbnail {
    url: String,
}

fn parse_duration_str(s: &str) -> Option<f64> {
    let parts: Vec<&str> = s.split(':').collect();
    let total = match parts.len() {
        1 => parts[0].parse::<f64>().ok()?,
        2 => {
            let m = parts[0].parse::<f64>().ok()?;
            let s = parts[1].parse::<f64>().ok()?;
            if !m.is_finite() || !s.is_finite() || m < 0.0 || s < 0.0 {
                return None;
            }
            m * 60.0 + s
        }
        3 => {
            let h = parts[0].parse::<f64>().ok()?;
            let m = parts[1].parse::<f64>().ok()?;
            let s = parts[2].parse::<f64>().ok()?;
            if !h.is_finite() || !m.is_finite() || !s.is_finite() || h < 0.0 || m < 0.0 || s < 0.0 {
                return None;
            }
            h * 3600.0 + m * 60.0 + s
        }
        _ => return None,
    };
    (total.is_finite() && total >= 0.0).then_some(total)
}

fn entry_to_candidate(e: ScEntry) -> SearchCandidate {
    let artist = e.artist.or(e.uploader);
    SearchCandidate {
        external_id: e.webpage_url,
        provider_id: "soundcloud".to_string(),
        title: e.title,
        artist: artist.clone(),
        duration_sec: e.duration,
        channel_or_uploader: artist,
        is_live: false,
        thumbnail_url: e.thumbnails.last().map(|t| t.url.clone()),
        bitrate_kbps: None,
        codec: None,
        description: e.description,
    }
}

#[async_trait(?Send)]
impl Provider for SoundcloudProvider {
    fn id(&self) -> &str {
        "soundcloud"
    }

    fn display_name(&self) -> &str {
        "SoundCloud"
    }

    async fn search(
        &self,
        query: &str,
        on_batch: &mut dyn FnMut(Vec<SearchCandidate>),
    ) -> Result<(), ProviderError> {
        let mut native_err = None;
        if Self::native_first() {
            match native::search(query).await {
                Ok(found) if !found.is_empty() => {
                    on_batch(found);
                    return Ok(());
                }
                Ok(_) => return Ok(()),
                Err(e) => native_err = Some(e),
            }
        }

        // 1. Try fast API search
        let api_url = format!("{}/search", self.api_base_url());
        let api_res = LOCAL_API_CLIENT
            .get(&api_url)
            .query(&[("q", query), ("limit", "20")])
            .send()
            .await;

        if let Ok(resp) = api_res {
            if resp.status().is_success() {
                if let Some(items) =
                    read_json_limited::<Vec<ApiSearchResult>>(resp, MAX_LOCAL_API_JSON_BYTES).await
                {
                    let candidates: Vec<SearchCandidate> = items
                        .into_iter()
                        .filter_map(|item| {
                            let external_id = item.id?;
                            if !valid_soundcloud_external_id(&external_id) {
                                return None;
                            }
                            let artist = if item.artists.is_empty() {
                                None
                            } else {
                                Some(
                                    item.artists
                                        .iter()
                                        .map(|a| a.name.as_str())
                                        .collect::<Vec<_>>()
                                        .join(", "),
                                )
                            };
                            let duration_sec = item.duration.as_deref().and_then(parse_duration_str);
                            let thumbnail_url = item
                                .thumbnails
                                .first()
                                .map(|t| t.url.clone())
                                .filter(|u| native::is_sc_cdn_url(u));
                            Some(SearchCandidate {
                                external_id,
                                provider_id: "soundcloud".to_string(),
                                title: item.title,
                                artist: artist.clone(),
                                duration_sec,
                                channel_or_uploader: artist,
                                is_live: false,
                                thumbnail_url,
                                bitrate_kbps: None,
                                codec: None,
                                description: None,
                            })
                        })
                        .collect();

                    if !candidates.is_empty() {
                        on_batch(candidates);
                        return Ok(());
                    }
                }
            }
        }

        if !Self::native_first() {
            if let Ok(found) = native::search(query).await {
                if !found.is_empty() {
                    on_batch(found);
                    return Ok(());
                }
            }
        }
        if self.yt_dlp.is_none() {
            return match native_err {
                Some(e) => Err(e),
                None => Ok(()),
            };
        }

        // 2. Fallback to CLI yt-dlp
        let search_spec = format!("scsearch20:{query}");
        let mut child = self
            .command()?
            .args(["--flat-playlist", "-j", "--no-warnings", "--", &search_spec])
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;

        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::ExternalTool("no stdout from yt-dlp".to_string()))?;

        tokio::time::timeout(YTDLP_SEARCH_TIMEOUT, async move {
            let mut lines = BufReader::new(stdout).lines();

            while let Some(line) = lines
                .next_line()
                .await
                .map_err(|e| ProviderError::ExternalTool(e.to_string()))?
            {
                if line.trim().is_empty() {
                    continue;
                }
                if let Ok(entry) = serde_json::from_str::<ScEntry>(&line) {
                    on_batch(vec![entry_to_candidate(entry)]);
                }
            }

            let status = child
                .wait()
                .await
                .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            if !status.success() {
                return Err(ProviderError::ExternalTool(format!(
                    "yt-dlp SoundCloud search exited with {status}"
                )));
            }
            Ok(())
        })
        .await
        .map_err(|_| ProviderError::ExternalTool("yt-dlp SoundCloud search timed out".into()))?
    }

    async fn radio(&self, external_id: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
        native::related(external_id).await
    }

    async fn resolve(&self, external_id: &str) -> Result<SearchCandidate, ProviderError> {
        if !valid_soundcloud_external_id(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        if Self::native_first() || self.yt_dlp.is_none() {
            if let Ok(c) = native::resolve(external_id).await {
                return Ok(c);
            }
        }
        // 1. Try fast API resolution
        if valid_soundcloud_url(external_id) {
            let api_url = format!("{}/stream", self.api_base_url());
            if let Ok(resp) = LOCAL_API_CLIENT.get(&api_url).query(&[("url", external_id)]).send().await {
                if resp.status().is_success() {
                    if let Some(stream_res) =
                        read_json_limited::<ApiStreamResponse>(resp, MAX_LOCAL_API_JSON_BYTES).await
                    {
                        return Ok(SearchCandidate {
                            external_id: external_id.to_string(),
                            provider_id: "soundcloud".to_string(),
                            title: stream_res.title.unwrap_or_else(|| "SoundCloud Track".to_string()),
                            artist: stream_res.artist.clone(),
                            duration_sec: None,
                            channel_or_uploader: stream_res.artist,
                            is_live: false,
                            thumbnail_url: stream_res
                                .thumbnail_url
                                .filter(|u| native::is_sc_cdn_url(u)),
                            bitrate_kbps: Some(128),
                            codec: Some("mp3".to_string()),
                            description: None,
                        });
                    }
                }
            }
        }

        // 2. Fallback to CLI yt-dlp
        if !valid_soundcloud_url(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let mut cmd = self.command()?;
        cmd.args(["-j", "--no-warnings", "--", external_id]);
        let output = tokio::time::timeout(YTDLP_META_TIMEOUT, cmd.output())
            .await
            .map_err(|_| ProviderError::ExternalTool("yt-dlp resolve timed out".into()))?
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        if !output.status.success() {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let entry: ScEntry = serde_json::from_slice(&output.stdout)
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        Ok(entry_to_candidate(entry))
    }

    async fn get_stream_url(&self, external_id: &str) -> Result<StreamInfo, ProviderError> {
        if !valid_soundcloud_external_id(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        // 1. Try fast API resolution
        if valid_soundcloud_url(external_id) {
            let api_url = format!("{}/stream", self.api_base_url());
            if let Ok(resp) = LOCAL_API_CLIENT.get(&api_url).query(&[("url", external_id)]).send().await {
                if resp.status().is_success() {
                    if let Some(stream_res) =
                        read_json_limited::<ApiStreamResponse>(resp, MAX_LOCAL_API_JSON_BYTES).await
                    {
                        if native::is_sc_cdn_url(&stream_res.best_audio_url) {
                            return Ok(StreamInfo {
                                url: stream_res.best_audio_url,
                                codec: normalize_container(
                                    stream_res
                                        .best_audio_ext
                                        .as_deref()
                                        .or(stream_res.best_audio_codec.as_deref()),
                                )
                                .to_string(),
                                bitrate_kbps: Some(128),
                                expires_at: None,
                            });
                        }
                    }
                }
            }
        }

        // 2. Fallback to CLI yt-dlp
        if !valid_soundcloud_url(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let mut cmd = self.command()?;
        cmd.args(["-f", "bestaudio/best", "-g", "--no-warnings", "--", external_id]);
        let output = tokio::time::timeout(YTDLP_META_TIMEOUT, cmd.output())
            .await
            .map_err(|_| ProviderError::ExternalTool("yt-dlp stream timed out".into()))?
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        if !output.status.success() {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let url = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if !native::is_sc_cdn_url(&url) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        Ok(StreamInfo {
            url,
            codec: "mp3".to_string(),
            bitrate_kbps: Some(128),
            expires_at: None,
        })
    }

    async fn download(
        &self,
        external_id: &str,
        options: &DownloadOptions,
    ) -> Result<DownloadResult, ProviderError> {
        if !valid_soundcloud_external_id(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let mut native_err = None;
        if Self::native_first() {
            match self.native_download(external_id, options).await {
                Ok(dl) => return Ok(dl),
                Err(e) => native_err = Some(e),
            }
        }

        // Fetch stream metadata from yt-music-api
        let stream_res: Option<ApiStreamResponse> = if valid_soundcloud_url(external_id) {
            let api_url = format!("{}/stream", self.api_base_url());
            match LOCAL_API_CLIENT.get(&api_url).query(&[("url", external_id)]).send().await {
                Ok(resp) if resp.status().is_success() => {
                    read_json_limited::<ApiStreamResponse>(resp, MAX_LOCAL_API_JSON_BYTES).await
                }
                _ => None,
            }
        } else {
            None
        };

        // 1. ffmpeg fast path if self.ffmpeg.is_some()
        if self.ffmpeg.is_some() {
            if let Some(res) = &stream_res {
                if res.best_audio_url.starts_with("http") {
                    if let Ok(dl) = self
                        .download_via_ffmpeg_stream(
                            &res.best_audio_url,
                            res.thumbnail_url.as_deref(),
                            res.best_audio_ext
                                .as_deref()
                                .or(res.best_audio_codec.as_deref()),
                            options,
                        )
                        .await
                    {
                        return Ok(dl);
                    }
                }
            }
            if let Ok(stream_info) = self.get_stream_url(external_id).await {
                if stream_info.url.starts_with("http") {
                    if let Ok(dl) =
                        self.download_via_ffmpeg_stream(&stream_info.url, None, Some(&stream_info.codec), options).await
                    {
                        return Ok(dl);
                    }
                }
            }
        }

        // 2. download_via_http if the API gave us a stream
        if let Some(res) = &stream_res {
            if let Ok(dl) = self.download_via_http(res, options).await {
                return Ok(dl);
            }
        }
        if !Self::native_first() {
            match self.native_download(external_id, options).await {
                Ok(dl) => return Ok(dl),
                Err(e) => native_err = Some(e),
            }
        }

        // 3. yt-dlp CLI fallback if self.yt_dlp.is_some()
        if self.yt_dlp.is_some() {
            if !valid_soundcloud_url(external_id) {
                return Err(ProviderError::NotFound(external_id.to_string()));
            }
            let ffmpeg = self.ffmpeg.as_ref().ok_or_else(|| {
                ProviderError::ExternalTool("ffmpeg недоступен на этой платформе".into())
            })?;
            let audio_format = match options.target_codec {
                Some(TargetCodec::Opus) => "opus",
                Some(TargetCodec::M4a) => "m4a",
                Some(TargetCodec::Mp3) | None => "mp3",
                Some(TargetCodec::Flac) => "flac",
            };
            let quality_arg = match options.target_bitrate_kbps {
                Some(kbps) if audio_format != "flac" => format!("{kbps}K"),
                _ => "0".to_string(),
            };
            let ffmpeg_dir = ffmpeg
                .path
                .parent()
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_default();

        let temp_dir = create_temp_download_dir(&options.output_dir).await?;
        let temp_template = format!("{}/%(title)s.%(ext)s", temp_dir.to_string_lossy());

        let mut cmd_args: Vec<&str> = vec![
            "-x",
            "--audio-format",
            audio_format,
            "--audio-quality",
            &quality_arg,
            "--embed-metadata",
        ];
        if audio_format != "opus" {
            cmd_args.push("--embed-thumbnail");
        }
        let section_arg;
        if let Some(secs) = options.preview_seconds {
            section_arg = format!("*0-{secs}");
            cmd_args.push("--download-sections");
            cmd_args.push(&section_arg);
        }
        cmd_args.extend([
            "--ffmpeg-location",
            &ffmpeg_dir,
            "-o",
            &temp_template,
            "--no-warnings",
            "--",
            external_id,
        ]);

        let timeout = if options.preview_seconds.is_some() {
            PREVIEW_CMD_TIMEOUT
        } else {
            DOWNLOAD_CMD_TIMEOUT
        };
        let mut cmd = self.command()?;
        cmd.args(&cmd_args);
        let output = match tokio::time::timeout(timeout, cmd.output()).await {
            Ok(Ok(out)) => out,
            Ok(Err(e)) => {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(ProviderError::ExternalTool(e.to_string()));
            }
            Err(_) => {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(ProviderError::ExternalTool("yt-dlp download timed out".into()));
            }
        };

        if !output.status.success() {
            let _ = tokio::fs::remove_dir_all(&temp_dir).await;
            return Err(ProviderError::ExternalTool(format!(
                "yt-dlp download failed: {}",
                String::from_utf8_lossy(&output.stderr)
            )));
        }

        let temp_path = match find_downloaded_audio_file(&temp_dir, audio_format).await {
            Ok(p) => p,
            Err(e) => {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(e);
            }
        };

        let file_name = temp_path
            .file_name()
            .ok_or_else(|| ProviderError::ExternalTool("downloaded file has no name".into()))?;
        let final_path = Path::new(&options.output_dir).join(file_name);
        if let Some(parent) = final_path.parent() {
            tokio::fs::create_dir_all(parent)
                .await
                .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        }
        if let Err(e) = move_downloaded_file(&temp_path, &final_path).await {
            let _ = tokio::fs::remove_dir_all(&temp_dir).await;
            return Err(e);
        }
        let _ = tokio::fs::remove_dir_all(&temp_dir).await;

        let file_hash =
            hash_file(&final_path).map_err(|e| ProviderError::ExternalTool(e.to_string()))?;

        let tagged = Probe::open(&final_path)
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?
            .options(ParseOptions::new().read_tags(false).read_cover_art(false))
            .read()
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        let properties = tagged.properties();

            Ok(DownloadResult {
                file_path: final_path.to_string_lossy().to_string(),
                file_hash,
                codec: format!("{:?}", tagged.file_type()),
                bitrate_kbps: properties.audio_bitrate().map(|b| b as i32),
                duration_sec: properties.duration().as_secs_f64(),
            })
        } else {
            // 4. All download strategies exhausted
            Err(native_err.unwrap_or_else(|| {
                ProviderError::ExternalTool("не удалось загрузить трек с SoundCloud".into())
            }))
        }
    }
}

fn hash_file(path: &Path) -> std::io::Result<String> {
    let mut file = std::fs::File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buffer = [0; 65536];
    loop {
        let n = file.read(&mut buffer)?;
        if n == 0 {
            break;
        }
        hasher.update(&buffer[..n]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_succeeds_without_binaries() {
        let temp = std::env::temp_dir().join(format!("polyhrome-test-{}", uuid::Uuid::new_v4()));
        let _ = std::fs::create_dir_all(&temp);
        let res = SoundcloudProvider::new(&temp);
        let _ = std::fs::remove_dir_all(&temp);
        assert!(res.is_ok());
    }

    #[test]
    fn format_selection_prefers_mp3_when_available() {
        let options = DownloadOptions {
            target_codec: None,
            target_bitrate_kbps: None,
            output_dir: ".".to_string(),
            file_name_template: None,
            preview_seconds: None,
        };

        let stream = ApiStreamResponse {
            best_audio_url: "https://cf-media.sndcdn.com/best_mp3".to_string(),
            title: None,
            artist: None,
            thumbnail_url: None,
            best_audio_ext: Some("mp3".to_string()),
            best_audio_codec: Some("mp3".to_string()),
            best_audio_bitrate_kbps: Some(128.0),
            formats: vec![],
        };

        let (url, ext) = select_http_stream_format(&stream, &options).expect("format selection");
        assert_eq!(url, "https://cf-media.sndcdn.com/best_mp3");
        assert_eq!(ext, "mp3");
    }

    #[test]
    fn format_selection_errors_when_only_opus_webm() {
        let options = DownloadOptions {
            target_codec: None,
            target_bitrate_kbps: None,
            output_dir: ".".to_string(),
            file_name_template: None,
            preview_seconds: None,
        };

        let stream = ApiStreamResponse {
            best_audio_url: "https://cf-media.sndcdn.com/opus".to_string(),
            title: None,
            artist: None,
            thumbnail_url: None,
            best_audio_ext: Some("opus".to_string()),
            best_audio_codec: Some("opus".to_string()),
            best_audio_bitrate_kbps: Some(160.0),
            formats: vec![
                AudioFormat {
                    format_id: "opus_1".into(),
                    ext: "opus".into(),
                    bitrate_kbps: Some(160.0),
                    codec: Some("opus".into()),
                    filesize_approx_bytes: None,
                    url: "https://cf-media.sndcdn.com/opus".into(),
                },
            ],
        };

        let err = select_http_stream_format(&stream, &options).unwrap_err();
        match err {
            ProviderError::ExternalTool(msg) => assert!(msg.contains("opus/webm")),
            other => panic!("expected ExternalTool error, got: {other:?}"),
        }
    }

    #[test]
    fn finalize_download_accepts_raw_adts_aac_and_cleans_temp() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let out_dir = std::env::temp_dir().join(format!("poly-sc-out-{}", uuid::Uuid::new_v4()));
            let out_str = out_dir.to_string_lossy().to_string();
            let temp_dir = create_temp_download_dir(&out_str).await.unwrap();
            let temp_file = temp_dir.join("track.part");

            // Minimal valid 44.1 kHz stereo AAC-LC ADTS frames (header 7B + 1B payload = 8B each).
            // Sync 0xFFF1 (MPEG-4, no CRC), profile=AAC-LC (01), sr_idx=4 (44100), ch=2, len=8.
            let frame: [u8; 8] = [0xFF, 0xF1, 0x50, 0x80, 0x01, 0x1F, 0xFC, 0x21];
            let mut stream = Vec::with_capacity(8 * 45);
            for _ in 0..45 {
                stream.extend_from_slice(&frame);
            }
            tokio::fs::write(&temp_file, &stream).await.unwrap();

            let res = finalize_download(&temp_dir, &temp_file, &out_str, "aac")
                .await
                .expect("raw ADTS .aac must finalize without MP3 lofty error");
            assert!(res.file_path.ends_with(".aac"), "unexpected path: {}", res.file_path);
            assert!(res.duration_sec > 0.5);
            assert!(!temp_dir.exists());

            let _ = tokio::fs::remove_dir_all(&out_dir).await;
        });
    }

    #[test]
    fn valid_soundcloud_url_rejects_cli_option_injection() {
        assert!(valid_soundcloud_url("https://soundcloud.com/lil_peep/ghost-boy"));
        assert!(valid_soundcloud_url("https://m.soundcloud.com/a/b"));
        assert!(!valid_soundcloud_url("--exec=calc"));
        assert!(!valid_soundcloud_url("-f"));
        assert!(!valid_soundcloud_url("http://soundcloud.com/a/b"));
        assert!(!valid_soundcloud_url("https://soundcloud.com:8080/a/b"));
        assert!(!valid_soundcloud_url("https://evil.com/a/b"));
        assert!(safe_ffmpeg_https_url("https://cf-media.sndcdn.com/x.mp3"));
        assert!(!safe_ffmpeg_https_url("https://d123.cloudfront.net/x.mp3"));
        assert!(!safe_ffmpeg_https_url("https://127.0.0.1:8443/x.mp3"));
        assert!(!safe_ffmpeg_https_url("https://cf-media.sndcdn.com:8443/x.mp3"));
        assert!(!safe_ffmpeg_https_url("file:///etc/passwd"));
        assert!(!safe_ffmpeg_https_url("-protocol_whitelist"));
    }
}
