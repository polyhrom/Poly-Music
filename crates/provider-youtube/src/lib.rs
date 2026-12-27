//! Built-in `Provider` for YouTube.
//!
//! Three paths to the same data, tried in the order that fits the platform:
//! * `innertube` — YouTube's own keyless API, straight from the device. The only path
//!   that exists on Android, where there is no yt-dlp and no local service.
//! * yt-music-api — the local Python service; on the desktop it is the fast path and
//!   handles age-gated/awkward videos through yt-dlp's full extractor.
//! * yt-dlp/ffmpeg CLI — desktop last resort.
//!
//! Implemented against the exact same `Provider` trait a third-party plugin source will use.

mod innertube;
pub use innertube::HeatPoint;

/// music.youtube.com song search (InnerTube) — what the Flutter app uses.
pub async fn search_music(query: &str) -> Result<Vec<polyhrome_shared::SearchCandidate>, polyhrome_shared::ProviderError> {
    innertube::search(&HTTP_CLIENT, query, 20).await
}

/// music.youtube.com song search in the US catalog (fallback when RU hides a track).
pub async fn search_music_us(query: &str) -> Result<Vec<polyhrome_shared::SearchCandidate>, polyhrome_shared::ProviderError> {
    innertube::search_us(&HTTP_CLIENT, query, 20).await
}

/// music.youtube.com video search in the US catalog (fallback for OSTs, slowed/reverb, unofficial uploads).
pub async fn search_videos(query: &str) -> Result<Vec<polyhrome_shared::SearchCandidate>, polyhrome_shared::ProviderError> {
    innertube::search_videos(&HTTP_CLIENT, query, 20).await
}

/// A playable audio stream: (URL, the User-Agent the media request must carry, container ext).
/// Caps the audio bitrate picked for streams (kbit/s, 0 = best).
pub fn set_max_audio_kbps(kbps: u32) {
    innertube::MAX_AUDIO_KBPS.store(kbps, std::sync::atomic::Ordering::Relaxed);
}

pub async fn stream_source(video_id: &str) -> Result<(String, String, String), polyhrome_shared::ProviderError> {
    if !valid_video_id(video_id) {
        return Err(ProviderError::NotFound(video_id.to_string()));
    }
    let s = innertube::audio_stream(&HTTP_CLIENT, video_id).await?;
    Ok((s.url, s.user_agent, s.ext.to_string()))
}

/// Same as [`stream_source`], plus YouTube's `loudnessDb` metadata when present.
pub async fn stream_source_with_loudness(video_id: &str) -> Result<(String, String, String, Option<f64>), polyhrome_shared::ProviderError> {
    if !valid_video_id(video_id) {
        return Err(ProviderError::NotFound(video_id.to_string()));
    }
    let s = innertube::audio_stream(&HTTP_CLIENT, video_id).await?;
    Ok((s.url, s.user_agent, s.ext.to_string(), s.loudness_db))
}

/// The artist's YouTube Music page (name, picture, subscribers, songs).
pub async fn artist_profile(name: &str) -> Result<polyhrome_shared::ArtistProfile, polyhrome_shared::ProviderError> {
    innertube::artist_profile(&HTTP_CLIENT, name).await
}

/// Per-client check of which InnerTube clients this network lets through.
pub async fn diagnose_clients(video_id: &str) -> Vec<(String, String)> {
    if !valid_video_id(video_id) {
        return Vec::new();
    }
    innertube::diagnose(&HTTP_CLIENT, video_id).await
}

/// YouTube's "most replayed" graph for a video (empty when it has none).
pub async fn most_replayed(video_id: &str) -> Result<Vec<HeatPoint>, ProviderError> {
    if !valid_video_id(video_id) {
        return Err(ProviderError::NotFound(video_id.to_string()));
    }
    innertube::most_replayed(&HTTP_CLIENT, video_id).await
}

/// YouTube Music's "related" (radio) tracks for a video — what the Flutter app uses.
pub async fn radio(video_id: &str) -> Result<Vec<polyhrome_shared::SearchCandidate>, ProviderError> {
    if !valid_video_id(video_id) {
        return Err(ProviderError::NotFound(video_id.to_string()));
    }
    innertube::radio(&HTTP_CLIENT, video_id, 35).await
}

use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use async_trait::async_trait;
use lofty::config::ParseOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::probe::Probe;
use polyhrome_shared::net_guard::{
    host_matches_domain, is_public_domain_name, resolve_public_addrs_blocking,
};
use polyhrome_shared::{
    DownloadOptions, DownloadResult, Provider, ProviderError, SearchCandidate, StreamInfo,
    TargetCodec,
};
use polyhrome_tools::ExternalTool;
use serde::Deserialize;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;

const YT_API_AND_CDN_DOMAINS: &[&str] = &[
    "youtube.com",
    "youtu.be",
    "googlevideo.com",
    "ytimg.com",
    "googleusercontent.com",
    "ggpht.com",
    "gstatic.com",
    "googleapis.com",
];
const YT_FFMPEG_CDN_DOMAINS: &[&str] = &[
    "googlevideo.com",
    "ytimg.com",
    "googleusercontent.com",
    "ggpht.com",
];
const MAX_LOCAL_API_JSON_BYTES: usize = 4 * 1024 * 1024;
const MAX_HTTP_DOWNLOAD_BYTES: u64 = 256 * 1024 * 1024;

static DNS_SEM: LazyLock<Arc<tokio::sync::Semaphore>> =
    LazyLock::new(|| Arc::new(tokio::sync::Semaphore::new(16)));

struct SafePublicDnsResolver;

impl reqwest::dns::Resolve for SafePublicDnsResolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().to_ascii_lowercase();
        Box::pin(async move {
            let permit = tokio::time::timeout(
                Duration::from_secs(3),
                Arc::clone(&DNS_SEM).acquire_owned(),
            )
            .await
            .map_err(|_| {
                Box::new(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "DNS semaphore timed out",
                )) as Box<dyn std::error::Error + Send + Sync>
            })?
            .map_err(|_| {
                Box::new(std::io::Error::other("DNS semaphore closed"))
                    as Box<dyn std::error::Error + Send + Sync>
            })?;
            let resolved = tokio::time::timeout(
                Duration::from_secs(3),
                tokio::task::spawn_blocking(move || {
                    let _p = permit;
                    resolve_public_addrs_blocking(&host)
                }),
            )
            .await
            .map_err(|_| {
                Box::new(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "DNS lookup timed out",
                )) as Box<dyn std::error::Error + Send + Sync>
            })?
            .map_err(|e| {
                Box::new(std::io::Error::other(e.to_string()))
                    as Box<dyn std::error::Error + Send + Sync>
            })?
            .map_err(|e| Box::new(e) as Box<dyn std::error::Error + Send + Sync>)?;
            let addrs: reqwest::dns::Addrs = Box::new(resolved.into_iter());
            Ok(addrs)
        })
    }
}

pub(crate) fn https_url_matches_domains(u: &str, domains: &[&str]) -> bool {
    if u.is_empty() || u.len() > 4096 || u.starts_with('-') || !u.starts_with("https://") {
        return false;
    }
    if u.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        return false;
    }
    let Ok(parsed) = reqwest::Url::parse(u) else {
        return false;
    };
    if parsed.scheme() != "https" || !parsed.username().is_empty() || parsed.password().is_some() {
        return false;
    }
    if parsed.port().is_some_and(|p| p != 443) {
        return false;
    }
    let Some(host) = parsed.host_str() else {
        return false;
    };
    if host.starts_with('[') || !is_public_domain_name(host) {
        return false;
    }
    domains.iter().any(|d| host_matches_domain(host, d))
}

pub(crate) fn is_yt_stream_cdn_url(u: &str) -> bool {
    https_url_matches_domains(u, &["googlevideo.com"])
}

pub(crate) fn is_yt_thumb_cdn_url(u: &str) -> bool {
    https_url_matches_domains(
        u,
        &["ytimg.com", "googleusercontent.com", "ggpht.com", "youtube.com"],
    )
}

fn yt_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects");
        }
        if !https_url_matches_domains(attempt.url().as_str(), YT_API_AND_CDN_DOMAINS) {
            return attempt.error("blocked YouTube redirect host");
        }
        attempt.follow()
    })
}

/// Client strictly for local `yt-music-api` HTTP calls (no redirects, no proxy).
static LOCAL_API_CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(10))
        .build()
        .expect("provider-youtube LOCAL_API_CLIENT")
});

static HTTP_CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(10))
        .redirect(yt_redirect_policy())
        .dns_resolver(Arc::new(SafePublicDnsResolver))
        .build()
        .expect("provider-youtube HTTP_CLIENT")
});

/// Separate client for media bodies: a whole track is megabytes over a phone's
/// connection, so it must not share the 10-second metadata timeout.
static MEDIA_CLIENT: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .read_timeout(Duration::from_secs(30))
        .timeout(Duration::from_secs(180))
        .redirect(yt_redirect_policy())
        .dns_resolver(Arc::new(SafePublicDnsResolver))
        .build()
        .expect("provider-youtube MEDIA_CLIENT")
});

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

const YTDLP_META_TIMEOUT: Duration = Duration::from_secs(45);
const YTDLP_SEARCH_TIMEOUT: Duration = Duration::from_secs(30);
const DOWNLOAD_CMD_TIMEOUT: Duration = Duration::from_secs(300);
const PREVIEW_CMD_TIMEOUT: Duration = Duration::from_secs(60);

/// googlevideo hands out URLs bound to the client that asked for them; media requests
/// have to look like they come from the same one (see `innertube`).
const MEDIA_USER_AGENT: &str =
    "com.google.ios.youtube/20.03.02 (RealityDevice14,1; U; visionOS 1.0.21N305; en_US)";

#[derive(Clone, PartialEq)]
pub struct YoutubeProvider {
    yt_dlp: Option<ExternalTool>,
    ffmpeg: Option<ExternalTool>,
}

impl YoutubeProvider {
    fn api_base_url(&self) -> String {
        std::env::var("POLYHROME_YT_API_URL")
            .unwrap_or_else(|_| format!("{}/api/v1", polyhrome_shared::api_base()))
    }

    /// Does the device-native InnerTube path go first?
    ///
    /// On Android it is the *only* path — there is no yt-dlp binary and no local
    /// service, and the whole point is that the phone works on its own. On the desktop
    /// the service (backed by yt-dlp's full extractor, cookies and all) stays in front,
    /// because it copes with age-gated and region-locked videos that plain InnerTube
    /// refuses; native then serves as the fallback when the service is not running.
    const fn native_first() -> bool {
        cfg!(target_os = "android")
    }

    /// InnerTube's answer, shaped like the service's `/stream` response so every
    /// existing download path can consume it unchanged.
    async fn native_stream(&self, external_id: &str) -> Result<ApiStreamResponse, ProviderError> {
        if !valid_video_id(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let stream = innertube::audio_stream(&HTTP_CLIENT, external_id).await?;
        if stream.url.is_empty() {
            return Err(ProviderError::NotFound(format!(
                "{external_id}: InnerTube returned no stream url"
            )));
        }
        Ok(ApiStreamResponse {
            media_user_agent: Some(stream.user_agent.clone()),
            best_audio_url: stream.url.clone(),
            title: stream.title.clone(),
            artist: stream.artist.clone(),
            thumbnail_url: stream.thumbnail_url.clone(),
            best_audio_ext: Some(stream.ext.to_string()),
            best_audio_codec: Some(stream.codec.clone()),
            best_audio_bitrate_kbps: stream.bitrate_kbps,
            formats: vec![AudioFormat {
                format_id: "innertube".to_string(),
                ext: stream.ext.to_string(),
                bitrate_kbps: stream.bitrate_kbps,
                codec: Some(stream.codec),
                filesize_approx_bytes: stream.content_length,
                url: stream.url,
            }],
        })
    }

    /// Song search through the local yt-music-api. `None` covers every way it can be
    /// unavailable — not running, wrong address, unexpected payload — because the
    /// caller's next fallback is the same in all of them.
    async fn service_search(&self, query: &str) -> Option<Vec<SearchCandidate>> {
        let api_url = format!("{}/search", self.api_base_url());
        let response = LOCAL_API_CLIENT
            .get(&api_url)
            .query(&[("q", query), ("filter", "songs"), ("limit", "20")])
            .send()
            .await
            .ok()?;
        if !response.status().is_success() {
            return None;
        }
        let items: Vec<ApiSearchResult> =
            read_json_limited(response, MAX_LOCAL_API_JSON_BYTES).await?;
        let candidates: Vec<SearchCandidate> = items
            .into_iter()
            .filter_map(|item| {
                let external_id = item.id?;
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
                Some(SearchCandidate {
                    external_id,
                    provider_id: "youtube".to_string(),
                    title: item.title,
                    artist: artist.clone(),
                    duration_sec: item.duration.as_deref().and_then(parse_duration_str),
                    channel_or_uploader: artist,
                    is_live: false,
                    thumbnail_url: item
                        .thumbnails
                        .last()
                        .map(|t| t.url.clone())
                        .filter(|u| is_yt_thumb_cdn_url(u)),
                    bitrate_kbps: None,
                    codec: None,
                    description: None,
                })
            })
            .collect();
        (!candidates.is_empty()).then_some(candidates)
    }

    /// `/tracks/{id}/stream` from the local yt-music-api; `None` if it is not there.
    async fn service_stream(&self, external_id: &str) -> Option<ApiStreamResponse> {
        if !valid_video_id(external_id) {
            return None;
        }
        let api_url = format!("{}/tracks/{external_id}/stream", self.api_base_url());
        let response = LOCAL_API_CLIENT.get(&api_url).send().await.ok()?;
        if !response.status().is_success() {
            return None;
        }
        let stream: ApiStreamResponse =
            read_json_limited(response, MAX_LOCAL_API_JSON_BYTES).await?;
        (is_yt_stream_cdn_url(&stream.best_audio_url)).then_some(stream)
    }

    /// Auto-starts yt-music-api only when explicitly opted-in via `POLYHROME_AUTO_SPAWN_YT_API=1`.
    pub fn try_spawn_api_daemon(&self) {
        #[cfg(not(target_os = "android"))]
        {
            let opt_in = std::env::var("POLYHROME_AUTO_SPAWN_YT_API")
                .map(|v| matches!(v.trim(), "1" | "true" | "TRUE" | "yes" | "YES"))
                .unwrap_or(false);
            if !opt_in {
                return;
            }
            let base = self.api_base_url();
            let is_loopback = base.contains("127.0.0.1") || base.contains("localhost");
            if !is_loopback {
                return;
            }

            if std::net::TcpStream::connect_timeout(
                &std::net::SocketAddr::from(([127, 0, 0, 1], 8000)),
                std::time::Duration::from_millis(150),
            )
            .is_ok()
            {
                return;
            }

            let user_profile = std::env::var("USERPROFILE").unwrap_or_default();
            let api_dir = PathBuf::from(&user_profile)
                .join("projects")
                .join("yt-music-api");
            let python_exe = api_dir.join("venv").join("Scripts").join("python.exe");
            let run_script = api_dir.join("run.py");

            if python_exe.is_file() && run_script.is_file() {
                let mut cmd = std::process::Command::new(&python_exe);
                cmd.args(["run.py", "--port", "8000"])
                    .current_dir(&api_dir);
                #[cfg(windows)]
                {
                    use std::os::windows::process::CommandExt;
                    cmd.creation_flags(polyhrome_tools::CREATE_NO_WINDOW);
                }
                let _ = cmd.spawn();
            }
        }
    }

    /// yt-dlp is a Python program; on Windows its stdout defaults to legacy codepage.
    /// We also pass mobile client extractor arguments to bypass YouTube bot detection.
    fn command(&self) -> Result<Command, ProviderError> {
        let yt_dlp = self.yt_dlp.as_ref().ok_or_else(|| {
            // There is no yt-dlp on Android, so every request has to go through
            // yt-music-api. Saying "yt-dlp недоступен" there hides the only thing the
            // user can act on: the service address.
            ProviderError::Network(format!(
                "сервис yt-music-api недоступен ({}); запусти его на ПК в той же сети \
                 или укажи адрес в настройках",
                self.api_base_url().trim_end_matches("/api/v1")
            ))
        })?;
        let mut cmd = Command::new(&yt_dlp.path);
        cmd.kill_on_drop(true);
        cmd.env("PYTHONUTF8", "1").env("PYTHONIOENCODING", "utf-8");
        cmd.args(["--extractor-args", "youtube:player_client=ios,android,mweb"]);
        #[cfg(windows)]
        cmd.creation_flags(polyhrome_tools::CREATE_NO_WINDOW);
        Ok(cmd)
    }

    async fn run_with_cookie_retry(
        &self,
        args: &[String],
        timeout: Duration,
    ) -> Result<std::process::Output, ProviderError> {
        let str_args: Vec<&str> = args.iter().map(String::as_str).collect();
        let mut cmd = self.command()?;
        cmd.args(&str_args);
        let output = tokio::time::timeout(timeout, cmd.output())
            .await
            .map_err(|_| ProviderError::ExternalTool("yt-dlp timed out".to_string()))?
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        if output.status.success() {
            return Ok(output);
        }

        let stderr = String::from_utf8_lossy(&output.stderr).to_lowercase();
        if !(stderr.contains("sign in") || stderr.contains("cookies")) {
            return Ok(output);
        }

        let mut last = output;
        for browser in ["chrome", "firefox", "edge"] {
            let mut retry_cmd = self.command()?;
            retry_cmd
                .args(["--cookies-from-browser", browser])
                .args(&str_args);
            let retry = tokio::time::timeout(timeout, retry_cmd.output())
                .await
                .map_err(|_| ProviderError::ExternalTool("yt-dlp timed out".to_string()))?
                .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            if retry.status.success() {
                return Ok(retry);
            }
            last = retry;
        }
        Ok(last)
    }

    pub fn new(repo_root: &Path) -> Result<Self, ProviderError> {
        let yt_dlp = polyhrome_tools::locate_yt_dlp_opt(repo_root);
        let ffmpeg = polyhrome_tools::locate_ffmpeg_opt(repo_root);
        let provider = Self { yt_dlp, ffmpeg };
        provider.try_spawn_api_daemon();
        Ok(provider)
    }

    /// Fast stream download and transcode via ffmpeg directly on the audio CDN URL.
    /// This bypasses yt-dlp initialization, Python startup, and full-file downloads.
    ///
    /// `options.target_codec == None` means "keep the source codec": ffmpeg remuxes
    /// with `-c:a copy`, which is both bit-exact (no generation loss on top of the
    /// CDN's already-lossy audio) and much cheaper than any encoder. The playback
    /// cache uses that; explicit user downloads still get the codec they asked for.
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

        // Fast input stream probe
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

        // Cover art is muxed in only when re-encoding a full track: `-c:a copy` plus a
        // second (image) input would need a stream map that not every container accepts,
        // and the preview clip deliberately carries no artwork (the UI falls back to the
        // thumbnail URL instead).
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
                    "ffmpeg stream download timed out".to_string(),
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

        let temp_dir = create_temp_download_dir(&options.output_dir).await?;

        let temp_file = temp_dir.join(format!("track.{audio_format}"));

        let mut file = tokio::fs::File::create(&temp_file)
            .await
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;

        let ua = stream.media_user_agent.as_deref().unwrap_or(MEDIA_USER_AGENT);
        if let Err(e) = fetch_ranged(stream_url, ua, &mut file).await {
            drop(file);
            let _ = tokio::fs::remove_dir_all(&temp_dir).await;
            return Err(e);
        }
        drop(file);

        // Note: Cover art and tag embedding skipped on direct HTTP download without ffmpeg;
        // the player UI falls back to the track's thumbnail URL instead.
        finalize_download(&temp_dir, &temp_file, &options.output_dir, audio_format).await
    }

    /// Algorithmic radio / related tracks for a video.
    ///
    /// Returns an empty list rather than an error when nothing answers: radio drives
    /// "Моя волна", which degrades to the local library's own recommendations.
    pub async fn get_radio(&self, video_id: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
        if !valid_video_id(video_id) {
            return Ok(Vec::new());
        }
        if Self::native_first() {
            if let Ok(candidates) = innertube::radio(&HTTP_CLIENT, video_id, 25).await {
                if !candidates.is_empty() {
                    return Ok(candidates);
                }
            }
        }
        let mut urls = vec![format!("{}/tracks/{video_id}/radio", self.api_base_url())];
        if self.api_base_url().contains(":8000") {
            urls.push(format!("http://127.0.0.1:8010/api/v1/tracks/{video_id}/radio"));
        }
        for api_url in urls {
            if let Ok(resp) = LOCAL_API_CLIENT.get(&api_url).send().await {
                if resp.status().is_success() {
                    if let Some(items) =
                        read_json_limited::<Vec<ApiRadioTrack>>(resp, MAX_LOCAL_API_JSON_BYTES).await
                    {
                        let candidates: Vec<SearchCandidate> = items
                            .into_iter()
                            .map(|item| {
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
                                // The service often returns radio items without thumbnails;
                                // every video has the standard ytimg one.
                                let thumbnail_url = item
                                    .thumbnails
                                    .last()
                                    .map(|t| t.url.clone())
                                    .filter(|u| is_yt_thumb_cdn_url(u))
                                    .or_else(|| Some(format!("https://i.ytimg.com/vi/{}/mqdefault.jpg", item.video_id)));
                                SearchCandidate {
                                    external_id: item.video_id,
                                    provider_id: "youtube".to_string(),
                                    title: item.title,
                                    artist: artist.clone(),
                                    duration_sec,
                                    channel_or_uploader: artist,
                                    is_live: false,
                                    thumbnail_url,
                                    bitrate_kbps: None,
                                    codec: None,
                                    description: None,
                                }
                            })
                            .collect();
                        if !candidates.is_empty() {
                            return Ok(candidates);
                        }
                    }
                }
            }
        }
        if !Self::native_first() {
            if let Ok(candidates) = innertube::radio(&HTTP_CLIENT, video_id, 25).await {
                if !candidates.is_empty() {
                    return Ok(candidates);
                }
            }
        }
        Ok(Vec::new())
    }
}

/// Media-body download in `Range`-limited chunks.
///
/// Not an optimisation — a correctness fix. A single open-ended GET against
/// googlevideo is throttled to roughly playback speed (measured: 31 KB/s, so a 2 MB
/// track takes over a minute), while the same bytes fetched as bounded ranges arrive
/// at ~400 KB/s. yt-dlp does exactly this for the same reason. Servers that ignore
/// `Range` answer 200 with the whole body, which the first iteration then streams to
/// completion.
async fn fetch_ranged(url: &str, user_agent: &str, file: &mut tokio::fs::File) -> Result<(), ProviderError> {
    use tokio::io::AsyncWriteExt;

    if !is_yt_stream_cdn_url(url) {
        return Err(ProviderError::Network(
            "недопустимый URL медиапотока YouTube".to_string(),
        ));
    }

    const CHUNK: u64 = 1 << 20;

    let mut offset: u64 = 0;
    let mut total: Option<u64> = None;

    loop {
        if offset >= MAX_HTTP_DOWNLOAD_BYTES {
            return Err(ProviderError::Network(
                "поток превышает максимальный размер загрузки".to_string(),
            ));
        }
        let end = offset + CHUNK - 1;
        let mut response = MEDIA_CLIENT
            .get(url)
            .header(reqwest::header::USER_AGENT, user_agent)
            .header(reqwest::header::RANGE, format!("bytes={offset}-{end}"))
            .send()
            .await
            .map_err(|e| ProviderError::Network(e.to_string()))?;

        if !response.status().is_success() {
            // 416 after the last full chunk means "you already have everything".
            if response.status() == reqwest::StatusCode::RANGE_NOT_SATISFIABLE && offset > 0 {
                break;
            }
            return Err(ProviderError::Network(format!(
                "HTTP stream download failed with status {}",
                response.status()
            )));
        }

        let ranged = response.status() == reqwest::StatusCode::PARTIAL_CONTENT;
        if total.is_none() {
            total = content_range_total(&response).or_else(|| response.content_length());
        }

        let mut written = 0u64;
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| ProviderError::Network(e.to_string()))?
        {
            if offset.saturating_add(written).saturating_add(chunk.len() as u64)
                > MAX_HTTP_DOWNLOAD_BYTES
            {
                return Err(ProviderError::Network(
                    "поток превышает максимальный размер загрузки".to_string(),
                ));
            }
            file.write_all(&chunk)
                .await
                .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            written += chunk.len() as u64;
        }

        offset += written;

        // Whole body already delivered, or the range landed past the end.
        if !ranged || written == 0 {
            break;
        }
        if total.is_some_and(|t| offset >= t) {
            break;
        }
    }

    file.flush()
        .await
        .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;

    if offset == 0 {
        return Err(ProviderError::Network(
            "stream download produced no bytes".to_string(),
        ));
    }
    Ok(())
}

/// Total size out of `Content-Range: bytes 0-1048575/2123971`.
fn content_range_total(response: &reqwest::Response) -> Option<u64> {
    response
        .headers()
        .get(reqwest::header::CONTENT_RANGE)?
        .to_str()
        .ok()?
        .rsplit('/')
        .next()?
        .trim()
        .parse()
        .ok()
}

/// Device-native song search. Keeps the failure reason in `err` so the caller can
/// report it after the remaining paths are exhausted instead of losing it.
async fn native_search(
    query: &str,
    err: &mut Option<ProviderError>,
) -> Option<Vec<SearchCandidate>> {
    match innertube::search(&HTTP_CLIENT, query, 20).await {
        Ok(candidates) if !candidates.is_empty() => Some(candidates),
        Ok(_) => None,
        Err(e) => {
            *err = Some(e);
            None
        }
    }
}

// --- API and yt-dlp Data Structures ---

#[allow(dead_code)]
#[derive(Debug, Deserialize)]
struct ApiArtist {
    name: String,
    #[serde(default)]
    id: Option<String>,
}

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
#[derive(Debug, Deserialize)]
struct ApiRadioTrack {
    video_id: String,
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
    /// Set for device-native streams: the User-Agent the URL is bound to.
    #[serde(default)]
    media_user_agent: Option<String>,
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
    // use best_audio_url directly (only when pinned to YouTube's media CDN).
    if options.target_bitrate_kbps.is_none() && is_yt_stream_cdn_url(&stream.best_audio_url) {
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
        if !is_yt_stream_cdn_url(url) {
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

async fn inspect_downloaded_file(final_path: PathBuf) -> Result<DownloadResult, ProviderError> {
    tokio::task::spawn_blocking(move || {
        let file_hash =
            hash_file(&final_path).map_err(|e| ProviderError::ExternalTool(e.to_string()))?;

        let opts = ParseOptions::new().read_tags(false).read_cover_art(false);
        let tagged = Probe::open(&final_path)
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?
            .options(opts)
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
    })
    .await
    .map_err(|e| ProviderError::ExternalTool(format!("metadata task panicked: {e}")))?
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

    inspect_downloaded_file(final_path).await
}

/// Container that a stream of this codec can be remuxed into with `-c:a copy` *and*
/// that the player's decoder opens. `None` means there's no lossless route, so the
/// caller must re-encode.
///
/// AAC goes into ADTS (`.aac`), not `.m4a`: rodio 0.19's MP4 reader panics probing
/// gapless metadata, while the raw ADTS stream decodes fine (verified against both).
/// Opus/WebM have no decoder in the playback stack at all, hence `None`.
fn copy_container(source_ext: Option<&str>) -> Option<&'static str> {
    let raw = source_ext.unwrap_or("").to_ascii_lowercase();
    if raw.contains("mp4a") || raw.contains("aac") {
        return Some("aac");
    }
    if raw.contains("mpeg") || raw.contains("mp3") {
        return Some("mp3");
    }
    match raw.as_str() {
        "mp4" | "m4a" => Some("aac"),
        "mpga" => Some("mp3"),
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
struct YtDlpEntry {
    id: String,
    title: String,
    #[serde(default)]
    channel: Option<String>,
    #[serde(default)]
    uploader: Option<String>,
    #[serde(default)]
    duration: Option<f64>,
    #[serde(default)]
    live_status: Option<String>,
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

fn entry_to_candidate(e: YtDlpEntry) -> SearchCandidate {
    let artist = e.channel.or(e.uploader);
    SearchCandidate {
        external_id: e.id,
        provider_id: "youtube".to_string(),
        title: e.title,
        artist: artist.clone(),
        duration_sec: e.duration,
        channel_or_uploader: artist,
        is_live: matches!(e.live_status.as_deref(), Some("is_live") | Some("is_upcoming")),
        thumbnail_url: e.thumbnails.last().map(|t| t.url.clone()),
        bitrate_kbps: None,
        codec: None,
        description: e.description,
    }
}

fn valid_video_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

fn safe_ffmpeg_https_url(u: &str) -> bool {
    https_url_matches_domains(u, YT_FFMPEG_CDN_DOMAINS)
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
) -> Result<PathBuf, ProviderError> {
    let mut entries = tokio::fs::read_dir(temp_dir)
        .await
        .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
    let mut fallback: Option<PathBuf> = None;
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

fn video_url(external_id: &str) -> String {
    format!("https://www.youtube.com/watch?v={external_id}")
}

#[async_trait(?Send)]
impl Provider for YoutubeProvider {
    fn id(&self) -> &str {
        "youtube"
    }

    fn display_name(&self) -> &str {
        "YouTube"
    }

    async fn radio(&self, external_id: &str) -> Result<Vec<SearchCandidate>, ProviderError> {
        self.get_radio(external_id).await
    }

    async fn search(
        &self,
        query: &str,
        on_batch: &mut dyn FnMut(Vec<SearchCandidate>),
    ) -> Result<(), ProviderError> {
        // Order depends on the platform — see `native_first`.
        let mut native_err: Option<ProviderError> = None;

        if Self::native_first() {
            if let Some(candidates) = native_search(query, &mut native_err).await {
                on_batch(candidates);
                return Ok(());
            }
        }

        if let Some(candidates) = self.service_search(query).await {
            on_batch(candidates);
            return Ok(());
        }

        if !Self::native_first() {
            if let Some(candidates) = native_search(query, &mut native_err).await {
                on_batch(candidates);
                return Ok(());
            }
        }

        // Nothing left to try where there is no yt-dlp (Android): report why the
        // device-native attempt failed rather than the absent binary.
        if self.yt_dlp.is_none() {
            return Err(native_err.unwrap_or_else(|| {
                ProviderError::NotFound(format!("по запросу «{query}» ничего не найдено"))
            }));
        }

        // Desktop last resort: yt-dlp's own search.
        let search_spec = format!("ytsearch20:{query}");
        let mut child = self
            .command()?
            .args(["--flat-playlist", "-j", "--no-warnings", &search_spec])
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
                if let Ok(entry) = serde_json::from_str::<YtDlpEntry>(&line) {
                    on_batch(vec![entry_to_candidate(entry)]);
                }
            }

            let status = child
                .wait()
                .await
                .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
            if !status.success() {
                return Err(ProviderError::ExternalTool(format!(
                    "yt-dlp search exited with {status}"
                )));
            }
            Ok(())
        })
        .await
        .map_err(|_| ProviderError::ExternalTool("yt-dlp search timed out".to_string()))?
    }

    async fn resolve(&self, external_id: &str) -> Result<SearchCandidate, ProviderError> {
        if !valid_video_id(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        // Device-native metadata first on the phone: pasting a link has to work with no
        // service and no yt-dlp around.
        if Self::native_first() {
            if let Ok(stream) = innertube::audio_stream(&HTTP_CLIENT, external_id).await {
                if let Some(title) = stream.title.clone() {
                    return Ok(SearchCandidate {
                        external_id: external_id.to_string(),
                        provider_id: "youtube".to_string(),
                        title,
                        artist: stream.artist.clone(),
                        duration_sec: stream.duration_sec,
                        channel_or_uploader: stream.artist,
                        is_live: false,
                        thumbnail_url: stream.thumbnail_url,
                        bitrate_kbps: stream.bitrate_kbps.map(|b| b.round() as i32),
                        codec: Some(stream.codec),
                        description: None,
                    });
                }
            }
        }

        let api_url = format!("{}/tracks/{external_id}", self.api_base_url());
        if valid_video_id(external_id) {
            if let Ok(resp) = LOCAL_API_CLIENT.get(&api_url).send().await {
                if resp.status().is_success() {
                    if let Some(item) =
                        read_json_limited::<ApiSearchResult>(resp, MAX_LOCAL_API_JSON_BYTES).await
                    {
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
                            .last()
                            .map(|t| t.url.clone())
                            .filter(|u| is_yt_thumb_cdn_url(u));
                        return Ok(SearchCandidate {
                            external_id: external_id.to_string(),
                            provider_id: "youtube".to_string(),
                            title: item.title,
                            artist: artist.clone(),
                            duration_sec,
                            channel_or_uploader: artist,
                            is_live: false,
                            thumbnail_url,
                            bitrate_kbps: None,
                            codec: None,
                            description: None,
                        });
                    }
                }
            }
        }

        // 2. Fallback to yt-dlp
        let mut cmd = self.command()?;
        cmd.args(["-j", "--no-warnings", "--", &video_url(external_id)]);
        let output = tokio::time::timeout(YTDLP_META_TIMEOUT, cmd.output())
            .await
            .map_err(|_| ProviderError::ExternalTool("yt-dlp resolve timed out".to_string()))?
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        if !output.status.success() {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let entry: YtDlpEntry = serde_json::from_slice(&output.stdout)
            .map_err(|e| ProviderError::ExternalTool(e.to_string()))?;
        Ok(entry_to_candidate(entry))
    }

    async fn get_stream_url(&self, external_id: &str) -> Result<StreamInfo, ProviderError> {
        if !valid_video_id(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let as_info = |stream: ApiStreamResponse| StreamInfo {
            codec: normalize_container(
                stream
                    .best_audio_ext
                    .as_deref()
                    .or(stream.best_audio_codec.as_deref()),
            )
            .to_string(),
            bitrate_kbps: stream
                .best_audio_bitrate_kbps
                .map(|b| b.round() as i32)
                .or(Some(128)),
            url: stream.best_audio_url,
            expires_at: None,
        };

        let mut native_err: Option<ProviderError> = None;
        if Self::native_first() {
            match self.native_stream(external_id).await {
                Ok(stream) => return Ok(as_info(stream)),
                Err(e) => native_err = Some(e),
            }
        }

        if let Some(stream) = self.service_stream(external_id).await {
            return Ok(as_info(stream));
        }

        if !Self::native_first() {
            match self.native_stream(external_id).await {
                Ok(stream) => return Ok(as_info(stream)),
                Err(e) => native_err = Some(e),
            }
        }

        if self.yt_dlp.is_none() {
            return Err(native_err
                .unwrap_or_else(|| ProviderError::NotFound(external_id.to_string())));
        }

        // 2. Fallback to yt-dlp
        let args = vec![
            "-f".to_string(),
            "bestaudio".to_string(),
            "-g".to_string(),
            "--no-warnings".to_string(),
            "--".to_string(),
            video_url(external_id),
        ];
        let output = self.run_with_cookie_retry(&args, YTDLP_META_TIMEOUT).await?;
        if !output.status.success() {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        let url = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if !is_yt_stream_cdn_url(&url) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        Ok(StreamInfo {
            url,
            codec: "unknown".to_string(),
            bitrate_kbps: None,
            expires_at: None,
        })
    }

    async fn download(
        &self,
        external_id: &str,
        options: &DownloadOptions,
    ) -> Result<DownloadResult, ProviderError> {
        if !valid_video_id(external_id) {
            return Err(ProviderError::NotFound(external_id.to_string()));
        }
        // Stream metadata: device-native InnerTube and the local service, in whichever
        // order this platform prefers.
        // Why each strategy failed — reported instead of a generic "nothing worked",
        // which on the phone hid every real cause (blocked network, unavailable video…).
        let mut stream_err: Option<ProviderError> = None;
        let mut stream_res = if Self::native_first() {
            match self.native_stream(external_id).await {
                Ok(s) => Some(s),
                Err(e) => {
                    stream_err = Some(e);
                    None
                }
            }
        } else {
            None
        };
        if stream_res.is_none() {
            stream_res = self.service_stream(external_id).await;
        }
        if stream_res.is_none() && !Self::native_first() {
            stream_res = self.native_stream(external_id).await.ok();
        }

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
        let mut http_err: Option<ProviderError> = None;
        if let Some(res) = &stream_res {
            match self.download_via_http(res, options).await {
                Ok(dl) => return Ok(dl),
                Err(e) => http_err = Some(e),
            }
        }

        // 3. yt-dlp CLI fallback if self.yt_dlp.is_some()
        if self.yt_dlp.is_some() {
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

        let mut args = vec![
            "-x".to_string(),
            "--audio-format".to_string(),
            audio_format.to_string(),
            "--audio-quality".to_string(),
            quality_arg,
            "--embed-metadata".to_string(),
        ];
        if audio_format != "opus" {
            args.push("--embed-thumbnail".to_string());
        }
        if let Some(secs) = options.preview_seconds {
            args.push("--download-sections".to_string());
            args.push(format!("*0-{secs}"));
        }
        args.extend([
            "--ffmpeg-location".to_string(),
            ffmpeg_dir,
            "-o".to_string(),
            temp_template,
            "--print".to_string(),
            "after_move:filepath".to_string(),
            "--no-warnings".to_string(),
            "--".to_string(),
            video_url(external_id),
        ]);
        let timeout = if options.preview_seconds.is_some() {
            PREVIEW_CMD_TIMEOUT
        } else {
            DOWNLOAD_CMD_TIMEOUT
        };
        let output = match self.run_with_cookie_retry(&args, timeout).await {
            Ok(out) => out,
            Err(e) => {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
                return Err(e);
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

        inspect_downloaded_file(final_path).await
        } else {
            // 4. All download strategies exhausted
            Err(match (stream_res.is_some(), stream_err, http_err) {
                // The video itself is gone/blocked: say so as NotFound.
                (false, Some(e @ ProviderError::NotFound(_)), _) => e,
                (_, _, Some(e)) => ProviderError::Network(format!("поток не скачался: {e}")),
                (_, Some(e), None) => e,
                _ => ProviderError::ExternalTool(
                    "не удалось загрузить трек: нет ни прямого потока, ни yt-dlp".into(),
                ),
            })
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
        let res = YoutubeProvider::new(&temp);
        let _ = std::fs::remove_dir_all(&temp);
        assert!(res.is_ok());
    }

    #[test]
    fn format_selection_prefers_m4a_then_mp3() {
        let options = DownloadOptions {
            target_codec: None,
            target_bitrate_kbps: None,
            output_dir: ".".to_string(),
            file_name_template: None,
            preview_seconds: None,
        };

        let stream = ApiStreamResponse {
            media_user_agent: None,
            best_audio_url: "https://rr1---sn.googlevideo.com/opus".to_string(),
            title: None,
            artist: None,
            thumbnail_url: None,
            best_audio_ext: Some("opus".to_string()),
            best_audio_codec: Some("opus".to_string()),
            best_audio_bitrate_kbps: Some(160.0),
            formats: vec![
                AudioFormat {
                    format_id: "251".into(),
                    ext: "webm".into(),
                    bitrate_kbps: Some(160.0),
                    codec: Some("opus".into()),
                    filesize_approx_bytes: None,
                    url: "https://rr1---sn.googlevideo.com/webm".into(),
                },
                AudioFormat {
                    format_id: "140".into(),
                    ext: "m4a".into(),
                    bitrate_kbps: Some(128.0),
                    codec: Some("mp4a.40.2".into()),
                    filesize_approx_bytes: None,
                    url: "https://rr1---sn.googlevideo.com/m4a".into(),
                },
                AudioFormat {
                    format_id: "mp3_1".into(),
                    ext: "mp3".into(),
                    bitrate_kbps: Some(192.0),
                    codec: Some("mp3".into()),
                    filesize_approx_bytes: None,
                    url: "https://rr1---sn.googlevideo.com/mp3".into(),
                },
            ],
        };

        let (url, ext) = select_http_stream_format(&stream, &options).expect("format selection");
        assert_eq!(url, "https://rr1---sn.googlevideo.com/m4a");
        assert_eq!(ext, "m4a");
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
            media_user_agent: None,
            best_audio_url: "https://rr1---sn.googlevideo.com/opus".to_string(),
            title: None,
            artist: None,
            thumbnail_url: None,
            best_audio_ext: Some("opus".to_string()),
            best_audio_codec: Some("opus".to_string()),
            best_audio_bitrate_kbps: Some(160.0),
            formats: vec![
                AudioFormat {
                    format_id: "251".into(),
                    ext: "webm".into(),
                    bitrate_kbps: Some(160.0),
                    codec: Some("opus".into()),
                    filesize_approx_bytes: None,
                    url: "https://rr1---sn.googlevideo.com/webm".into(),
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
    fn format_selection_uses_best_audio_url_when_already_decodable() {
        let options = DownloadOptions {
            target_codec: None,
            target_bitrate_kbps: None,
            output_dir: ".".to_string(),
            file_name_template: None,
            preview_seconds: None,
        };

        let stream = ApiStreamResponse {
            media_user_agent: None,
            best_audio_url: "https://rr1---sn.googlevideo.com/best_m4a".to_string(),
            title: None,
            artist: None,
            thumbnail_url: None,
            best_audio_ext: Some("m4a".to_string()),
            best_audio_codec: Some("mp4a.40.2".to_string()),
            best_audio_bitrate_kbps: Some(128.0),
            formats: vec![],
        };

        let (url, ext) = select_http_stream_format(&stream, &options).expect("format selection");
        assert_eq!(url, "https://rr1---sn.googlevideo.com/best_m4a");
        assert_eq!(ext, "m4a");

        // SSRF check: unpinned / loopback / non-443 URLs must be rejected.
        assert!(safe_ffmpeg_https_url("https://rr1---sn.googlevideo.com/videoplayback"));
        assert!(safe_ffmpeg_https_url("https://i.ytimg.com/vi/abc/hqdefault.jpg"));
        assert!(!safe_ffmpeg_https_url("https://127.0.0.1:8443/x"));
        assert!(!safe_ffmpeg_https_url("https://100.64.0.1/x"));
        assert!(!safe_ffmpeg_https_url("https://[::1]/x"));
        assert!(!safe_ffmpeg_https_url("https://rr1---sn.googlevideo.com:8443/x"));
        assert!(!safe_ffmpeg_https_url("https://evil.example/x"));
        assert!(!is_yt_stream_cdn_url("http://rr1---sn.googlevideo.com/x"));
    }

    #[tokio::test]
    async fn get_radio_validates_id_before_network_and_duration_rejects_non_finite() {
        let p = YoutubeProvider::new(Path::new(".")).expect("new");
        let empty = p.get_radio("../../etc/passwd").await.expect("ok empty");
        assert!(empty.is_empty());
        assert_eq!(parse_duration_str("NaN"), None);
        assert_eq!(parse_duration_str("inf"), None);
        assert_eq!(parse_duration_str("1e309:00"), None);
        assert_eq!(parse_duration_str("-5:10"), None);
        assert_eq!(parse_duration_str("3:45"), Some(225.0));
    }
}

/// A public YouTube / YouTube Music playlist: (title, tracks).
pub async fn playlist(playlist_id: &str, limit: usize) -> Result<(String, Vec<SearchCandidate>), ProviderError> {
    innertube::playlist(&HTTP_CLIENT, playlist_id, limit).await
}
