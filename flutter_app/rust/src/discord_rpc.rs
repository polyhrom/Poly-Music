//! Native desktop Discord Rich Presence over local Discord IPC (named pipe on
//! Windows, Unix domain socket on Linux) using only Rust `std` + `serde_json`.
//!
//! Runs lazily on a single dedicated background thread (`poly-discord-rpc`) so
//! Discord IPC I/O can never block the Tokio runtime, audio playback, or UI.
//! On non-desktop targets (Android/iOS/macOS), exposes a clean no-op stub.

#[cfg_attr(
    not(any(target_os = "windows", target_os = "linux")),
    allow(dead_code)
)]
pub const DISCORD_CLIENT_ID: &str = "1585315728670589121";

#[cfg(any(target_os = "windows", target_os = "linux", test))]
const MAX_IPC_FRAME_BYTES: usize = 64 * 1024;
#[cfg(any(target_os = "windows", target_os = "linux", test))]
const MAX_TEXT_CHARS: usize = 128;
#[cfg(any(target_os = "windows", target_os = "linux", test))]
const MAX_ARTWORK_URL_LEN: usize = 512;
#[cfg(any(target_os = "windows", target_os = "linux", test))]
const MAX_BUTTON_URL_LEN: usize = 512;
#[cfg(any(target_os = "windows", target_os = "linux", test))]
const FALLBACK_ART_KEY: &str = "poly_logo";
#[cfg(any(target_os = "windows", target_os = "linux", test))]
const FALLBACK_APP_NAME: &str = "Poly Music";

#[cfg(any(target_os = "windows", target_os = "linux", test))]
const OP_HANDSHAKE: u32 = 0;
#[cfg(any(target_os = "windows", target_os = "linux", test))]
const OP_FRAME: u32 = 1;
#[cfg(any(target_os = "windows", target_os = "linux"))]
const OP_CLOSE: u32 = 2;
#[cfg(any(target_os = "windows", target_os = "linux"))]
const OP_PING: u32 = 3;
#[cfg(any(target_os = "windows", target_os = "linux"))]
const OP_PONG: u32 = 4;

#[cfg_attr(
    not(any(target_os = "windows", target_os = "linux", test)),
    allow(dead_code)
)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RpcUpdate {
    pub enabled: bool,
    pub hide_on_pause: bool,
    pub playing: bool,
    pub title: String,
    pub artist: String,
    pub artwork: Option<String>,
    pub source: String,
    pub id: String,
    pub position_ms: u64,
    pub duration_ms: u64,
}

impl RpcUpdate {
    pub fn from_json_bytes(body: &[u8]) -> Result<Self, &'static str> {
        let val: serde_json::Value =
            serde_json::from_slice(body).map_err(|_| "invalid json")?;
        let obj = val.as_object().ok_or("expected json object")?;
        let enabled = obj
            .get("enabled")
            .and_then(|v| v.as_bool())
            .ok_or("missing boolean 'enabled'")?;
        let hide_on_pause = obj
            .get("hide_on_pause")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let playing = obj
            .get("playing")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let title = obj
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let artist = obj
            .get("artist")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let artwork = obj
            .get("artwork")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        let source = obj
            .get("source")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let parse_u64 = |key: &str| -> u64 {
            obj.get(key)
                .and_then(|v| {
                    v.as_u64()
                        .or_else(|| v.as_i64().map(|n| n.max(0) as u64))
                        .or_else(|| {
                            v.as_f64()
                                .filter(|f| f.is_finite() && *f >= 0.0)
                                .map(|f| f as u64)
                        })
                })
                .unwrap_or(0)
        };
        Ok(Self {
            enabled,
            hide_on_pause,
            playing,
            title,
            artist,
            artwork,
            source,
            id,
            position_ms: parse_u64("position_ms"),
            duration_ms: parse_u64("duration_ms"),
        })
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn clean_single_line(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(256));
    let mut prev_space = false;
    for ch in raw.chars() {
        let mapped = if ch == '\r' || ch == '\n' || ch == '\t' {
            ' '
        } else if ch.is_control() {
            continue;
        } else {
            ch
        };
        if mapped == ' ' {
            if !prev_space && !out.is_empty() {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(mapped);
            prev_space = false;
        }
    }
    while out.ends_with(' ') {
        out.pop();
    }
    out
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn clamp_rpc_text(clean: &str, fallback: &str) -> String {
    if clean.is_empty() {
        return fallback.to_string();
    }
    let count = clean.chars().count();
    if count == 1 {
        let mut s = String::with_capacity(clean.len() + 3);
        s.push_str(clean);
        s.push('\u{200B}');
        return s;
    }
    if count > MAX_TEXT_CHARS {
        let mut s: String = clean.chars().take(MAX_TEXT_CHARS - 1).collect();
        s.push('…');
        return s;
    }
    clean.to_string()
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn is_allowed_rpc_art_host(host: &str) -> bool {
    crate::api::core::is_allowed_art_host(host)
        || crate::api::core::host_is(host, "music.polyhrome.online")
        || crate::api::core::host_is(host, "deezer.com")
        || crate::api::core::host_is(host, "yandex.net")
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn sanitize_artwork_url(raw: Option<&str>) -> String {
    let Some(raw) = raw else {
        return FALLBACK_ART_KEY.to_string();
    };
    let s = raw.trim();
    if s.is_empty() || s.len() > MAX_ARTWORK_URL_LEN {
        return FALLBACK_ART_KEY.to_string();
    }
    if s.chars()
        .any(|c| c.is_control() || c.is_whitespace() || c == '\\')
    {
        return FALLBACK_ART_KEY.to_string();
    }
    let Some(host) = crate::api::core::https_host(s) else {
        return FALLBACK_ART_KEY.to_string();
    };
    let Ok(parsed) = reqwest::Url::parse(s) else {
        return FALLBACK_ART_KEY.to_string();
    };
    if !crate::api::core::is_safe_redirect_url(&parsed) {
        return FALLBACK_ART_KEY.to_string();
    }
    let Some(parsed_host) = parsed.host_str() else {
        return FALLBACK_ART_KEY.to_string();
    };
    let parsed_host = parsed_host.trim_end_matches('.').to_ascii_lowercase();
    if parsed_host != host || !is_allowed_rpc_art_host(&parsed_host) {
        return FALLBACK_ART_KEY.to_string();
    }
    s.to_string()
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn percent_encode_path_segment(s: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(s.len());
    for &b in s.as_bytes() {
        let unreserved =
            b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~');
        if unreserved {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0F) as usize] as char);
        }
    }
    out
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn build_listen_button_url(source: &str, id: &str) -> Option<String> {
    let src = source.trim().to_ascii_lowercase();
    if !matches!(
        src.as_str(),
        "youtube" | "soundcloud" | "spotify" | "bandcamp"
    ) {
        return None;
    }
    let id = id.trim();
    if id.is_empty()
        || id.contains("..")
        || id.contains('\\')
        || id.chars().any(|c| c.is_control())
    {
        return None;
    }
    let encoded_id = percent_encode_path_segment(id);
    if encoded_id.is_empty() {
        return None;
    }
    let url = format!("https://music.polyhrome.online/t/{src}/{encoded_id}");
    if url.len() > MAX_BUTTON_URL_LEN {
        return None;
    }
    Some(url)
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn should_clear_activity(update: &RpcUpdate) -> bool {
    !update.enabled || (!update.playing && update.hide_on_pause)
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
pub(crate) fn build_activity_payload(
    update: &RpcUpdate,
    now_ms: u64,
    pid: u32,
    nonce: &str,
) -> serde_json::Value {
    if should_clear_activity(update) {
        return serde_json::json!({
            "cmd": "SET_ACTIVITY",
            "args": {
                "pid": pid,
                "activity": serde_json::Value::Null
            },
            "nonce": nonce
        });
    }

    let clean_title = clean_single_line(&update.title);
    if clean_title.is_empty() {
        // Idle / stopped state while RPC is enabled & hide_on_pause is false:
        // keep a clean "Слушает Poly Music" card with the Eye-Star logo.
        return serde_json::json!({
            "cmd": "SET_ACTIVITY",
            "args": {
                "pid": pid,
                "activity": {
                    "type": 2,
                    "status_display_type": 0,
                    "details": "На паузе",
                    "assets": {
                        "large_image": FALLBACK_ART_KEY
                    }
                }
            },
            "nonce": nonce
        });
    }

    let clean_artist = clean_single_line(&update.artist);
    let details = clamp_rpc_text(&clean_title, FALLBACK_APP_NAME);
    let state = clamp_rpc_text(&clean_artist, FALLBACK_APP_NAME);

    let large_image = if update.source.trim().eq_ignore_ascii_case("local") {
        FALLBACK_ART_KEY.to_string()
    } else {
        sanitize_artwork_url(update.artwork.as_deref())
    };
    let small_text = if update.playing {
        FALLBACK_APP_NAME
    } else {
        "На паузе · Poly Music"
    };

    let mut activity = serde_json::Map::new();
    activity.insert("type".to_string(), serde_json::json!(2));
    activity.insert("status_display_type".to_string(), serde_json::json!(0));
    activity.insert("details".to_string(), serde_json::json!(details));
    if !clean_artist.is_empty() {
        activity.insert("state".to_string(), serde_json::json!(state));
    }

    if update.playing && update.duration_ms > 0 {
        let pos_ms = update.position_ms.min(update.duration_ms);
        let start_ms = now_ms.saturating_sub(pos_ms);
        let end_ms = start_ms.saturating_add(update.duration_ms);
        // Discord local IPC SET_ACTIVITY expects 10-digit Unix seconds (Discord
        // converts them to ms internally; passing 13-digit ms breaks progress bar).
        let start_sec = start_ms / 1000;
        let end_sec = (end_ms / 1000).max(start_sec);
        activity.insert(
            "timestamps".to_string(),
            serde_json::json!({
                "start": start_sec,
                "end": end_sec
            }),
        );
    }

    // Omit `large_text`: Discord renders `large_text` as a visible 3rd text line
    // directly under `state` in Listening cards, so putting "{artist} — {title}"
    // there duplicates the track and artist names.
    activity.insert(
        "assets".to_string(),
        serde_json::json!({
            "large_image": large_image,
            "small_image": FALLBACK_ART_KEY,
            "small_text": small_text
        }),
    );

    if let Some(button_url) = build_listen_button_url(&update.source, &update.id) {
        activity.insert(
            "buttons".to_string(),
            serde_json::json!([
                {
                    "label": "Слушать в Poly Music",
                    "url": button_url
                }
            ]),
        );
    }

    serde_json::json!({
        "cmd": "SET_ACTIVITY",
        "args": {
            "pid": pid,
            "activity": serde_json::Value::Object(activity)
        },
        "nonce": nonce
    })
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
pub(crate) fn encode_frame(op: u32, payload: &[u8]) -> std::io::Result<Vec<u8>> {
    if payload.len() > MAX_IPC_FRAME_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "discord ipc payload exceeds 64 KiB",
        ));
    }
    let mut buf = Vec::with_capacity(8 + payload.len());
    buf.extend_from_slice(&op.to_le_bytes());
    buf.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    buf.extend_from_slice(payload);
    Ok(buf)
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
pub(crate) fn decode_frame<R: std::io::Read>(reader: &mut R) -> std::io::Result<(u32, String)> {
    let mut hdr = [0u8; 8];
    reader.read_exact(&mut hdr)?;
    let op = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
    let len = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as usize;
    if len > MAX_IPC_FRAME_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "discord ipc frame exceeds 64 KiB",
        ));
    }
    let mut body = vec![0u8; len];
    if len > 0 {
        reader.read_exact(&mut body)?;
    }
    let text = String::from_utf8(body).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "discord ipc frame is not valid utf-8",
        )
    })?;
    Ok((op, text))
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
mod desktop {
    #[cfg(target_os = "linux")]
    use std::io::Write;
    use std::sync::{mpsc, OnceLock};
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

    use super::{
        build_activity_payload, decode_frame, encode_frame, should_clear_activity, RpcUpdate,
        DISCORD_CLIENT_ID, OP_CLOSE, OP_FRAME, OP_HANDSHAKE, OP_PING, OP_PONG,
    };

    const IPC_IO_TIMEOUT: Duration = Duration::from_secs(2);
    const MIN_SEND_INTERVAL: Duration = Duration::from_millis(1500);
    const RECONNECT_INTERVAL: Duration = Duration::from_secs(12);

    static WORKER_TX: OnceLock<mpsc::SyncSender<RpcUpdate>> = OnceLock::new();

    #[cfg(target_os = "windows")]
    #[repr(C)]
    struct Overlapped {
        internal: usize,
        internal_high: usize,
        offset: u32,
        offset_high: u32,
        h_event: *mut core::ffi::c_void,
    }

    #[cfg(target_os = "windows")]
    mod win_pipe {
        use super::Overlapped;
        use core::ffi::c_void;
        use std::io;
        use std::os::windows::io::AsRawHandle;
        use std::time::{Duration, Instant};

        const FILE_TYPE_PIPE: u32 = 0x0003;
        const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
        const TOKEN_QUERY: u32 = 0x0008;
        const TOKEN_USER_CLASS: u32 = 1;
        const WAIT_OBJECT_0: u32 = 0x0000_0000;
        const ERROR_IO_PENDING: u32 = 997;

        #[link(name = "kernel32")]
        extern "system" {
            fn GetFileType(h_file: *mut c_void) -> u32;
            fn GetNamedPipeServerProcessId(pipe: *mut c_void, server_pid: *mut u32) -> i32;
            fn GetCurrentProcess() -> *mut c_void;
            fn OpenProcess(access: u32, inherit: i32, pid: u32) -> *mut c_void;
            fn CreateEventW(
                sec: *mut c_void,
                manual_reset: i32,
                initial_state: i32,
                name: *const u16,
            ) -> *mut c_void;
            fn ReadFile(
                file: *mut c_void,
                buf: *mut u8,
                len: u32,
                read: *mut u32,
                overlapped: *mut Overlapped,
            ) -> i32;
            fn WriteFile(
                file: *mut c_void,
                buf: *const u8,
                len: u32,
                written: *mut u32,
                overlapped: *mut Overlapped,
            ) -> i32;
            fn WaitForSingleObject(handle: *mut c_void, ms: u32) -> u32;
            fn GetOverlappedResult(
                file: *mut c_void,
                overlapped: *const Overlapped,
                transferred: *mut u32,
                wait: i32,
            ) -> i32;
            fn CancelIoEx(file: *mut c_void, overlapped: *const Overlapped) -> i32;
            fn CloseHandle(handle: *mut c_void) -> i32;
            fn GetLastError() -> u32;
        }

        #[link(name = "advapi32")]
        extern "system" {
            fn OpenProcessToken(
                process: *mut c_void,
                desired_access: u32,
                token_handle: *mut *mut c_void,
            ) -> i32;
            fn GetTokenInformation(
                token_handle: *mut c_void,
                info_class: u32,
                info: *mut c_void,
                len: u32,
                return_len: *mut u32,
            ) -> i32;
            fn EqualSid(sid1: *mut c_void, sid2: *mut c_void) -> i32;
        }

        #[repr(C)]
        struct TokenUser {
            sid: *mut c_void,
            attributes: u32,
        }

        struct HandleGuard(*mut c_void);
        impl Drop for HandleGuard {
            fn drop(&mut self) {
                if !self.0.is_null() {
                    unsafe {
                        CloseHandle(self.0);
                    }
                }
            }
        }

        fn process_user_sid_buf(proc_handle: *mut c_void) -> Option<Vec<u8>> {
            let mut token: *mut c_void = core::ptr::null_mut();
            if unsafe { OpenProcessToken(proc_handle, TOKEN_QUERY, &mut token) } == 0
                || token.is_null()
            {
                return None;
            }
            let _tok_guard = HandleGuard(token);
            let mut needed: u32 = 0;
            unsafe {
                GetTokenInformation(
                    token,
                    TOKEN_USER_CLASS,
                    core::ptr::null_mut(),
                    0,
                    &mut needed,
                );
            }
            if needed == 0 || needed > 4096 {
                return None;
            }
            let mut buf = vec![0u8; needed as usize];
            let ok = unsafe {
                GetTokenInformation(
                    token,
                    TOKEN_USER_CLASS,
                    buf.as_mut_ptr() as *mut c_void,
                    needed,
                    &mut needed,
                )
            };
            if ok == 0 {
                return None;
            }
            Some(buf)
        }

        /// Verifies the opened handle is a genuine named pipe owned by the same user SID.
        pub(super) fn verify_pipe_handle_and_owner(file: &std::fs::File) -> bool {
            let handle = file.as_raw_handle();
            if unsafe { GetFileType(handle) } != FILE_TYPE_PIPE {
                return false;
            }
            let mut server_pid: u32 = 0;
            if unsafe { GetNamedPipeServerProcessId(handle, &mut server_pid) } == 0
                || server_pid == 0
            {
                return false;
            }
            let srv_proc = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, server_pid) };
            if srv_proc.is_null() {
                return false;
            }
            let _srv_guard = HandleGuard(srv_proc);
            let Some(srv_buf) = process_user_sid_buf(srv_proc) else {
                return false;
            };
            let Some(cur_buf) = process_user_sid_buf(unsafe { GetCurrentProcess() }) else {
                return false;
            };
            if srv_buf.len() < core::mem::size_of::<TokenUser>()
                || cur_buf.len() < core::mem::size_of::<TokenUser>()
            {
                return false;
            }
            let srv_sid = unsafe { (*(srv_buf.as_ptr() as *const TokenUser)).sid };
            let cur_sid = unsafe { (*(cur_buf.as_ptr() as *const TokenUser)).sid };
            !srv_sid.is_null() && !cur_sid.is_null() && unsafe { EqualSid(srv_sid, cur_sid) } != 0
        }

        fn wait_overlapped(
            handle: *mut c_void,
            ov: &mut Overlapped,
            timeout: Duration,
        ) -> io::Result<usize> {
            let ms = timeout.as_millis().min(u32::MAX as u128) as u32;
            let wait = unsafe { WaitForSingleObject(ov.h_event, ms) };
            if wait != WAIT_OBJECT_0 {
                unsafe {
                    CancelIoEx(handle, ov as *const Overlapped);
                    let mut dummy: u32 = 0;
                    // Wait until the canceled IRP completes before returning so the caller's
                    // buffer / OVERLAPPED struct cannot be touched after drop.
                    let _ = GetOverlappedResult(handle, ov as *const Overlapped, &mut dummy, 1);
                }
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "discord ipc pipe i/o timed out",
                ));
            }
            let mut transferred: u32 = 0;
            if unsafe { GetOverlappedResult(handle, ov as *const Overlapped, &mut transferred, 0) }
                == 0
            {
                return Err(io::Error::last_os_error());
            }
            Ok(transferred as usize)
        }

        pub(super) fn write_all_overlapped(
            file: &std::fs::File,
            mut bytes: &[u8],
            timeout: Duration,
        ) -> io::Result<()> {
            let handle = file.as_raw_handle();
            let deadline = Instant::now() + timeout;
            let ev = unsafe { CreateEventW(core::ptr::null_mut(), 1, 0, core::ptr::null()) };
            if ev.is_null() {
                return Err(io::Error::last_os_error());
            }
            let _ev_guard = HandleGuard(ev);
            while !bytes.is_empty() {
                let rem = deadline
                    .checked_duration_since(Instant::now())
                    .ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "pipe write timed out"))?;
                let mut ov = Overlapped {
                    internal: 0,
                    internal_high: 0,
                    offset: 0,
                    offset_high: 0,
                    h_event: ev,
                };
                let chunk_len = bytes.len().min(u32::MAX as usize) as u32;
                let mut written: u32 = 0;
                let ok = unsafe {
                    WriteFile(handle, bytes.as_ptr(), chunk_len, &mut written, &mut ov)
                };
                let n = if ok != 0 {
                    written as usize
                } else {
                    let err = unsafe { GetLastError() };
                    if err == ERROR_IO_PENDING {
                        wait_overlapped(handle, &mut ov, rem)?
                    } else {
                        return Err(io::Error::from_raw_os_error(err as i32));
                    }
                };
                if n == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "pipe write transferred zero bytes",
                    ));
                }
                bytes = &bytes[n..];
            }
            Ok(())
        }

        pub(super) fn read_chunk_overlapped(
            file: &std::fs::File,
            buf: &mut [u8],
            deadline: Instant,
        ) -> io::Result<usize> {
            if buf.is_empty() {
                return Ok(0);
            }
            let rem = deadline
                .checked_duration_since(Instant::now())
                .ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "pipe read timed out"))?;
            let handle = file.as_raw_handle();
            let ev = unsafe { CreateEventW(core::ptr::null_mut(), 1, 0, core::ptr::null()) };
            if ev.is_null() {
                return Err(io::Error::last_os_error());
            }
            let _ev_guard = HandleGuard(ev);
            let mut ov = Overlapped {
                internal: 0,
                internal_high: 0,
                offset: 0,
                offset_high: 0,
                h_event: ev,
            };
            let to_read = buf.len().min(u32::MAX as usize) as u32;
            let mut read: u32 = 0;
            let ok = unsafe { ReadFile(handle, buf.as_mut_ptr(), to_read, &mut read, &mut ov) };
            if ok != 0 {
                Ok(read as usize)
            } else {
                let err = unsafe { GetLastError() };
                if err == ERROR_IO_PENDING {
                    wait_overlapped(handle, &mut ov, rem)
                } else {
                    Err(io::Error::from_raw_os_error(err as i32))
                }
            }
        }
    }

    #[cfg(target_os = "windows")]
    struct TimedPipeReader<'a> {
        file: &'a mut std::fs::File,
        deadline: Instant,
    }

    #[cfg(target_os = "windows")]
    impl std::io::Read for TimedPipeReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            win_pipe::read_chunk_overlapped(self.file, buf, self.deadline)
        }
    }

    #[cfg(target_os = "windows")]
    struct DiscordIpc {
        pipe: std::fs::File,
    }

    #[cfg(target_os = "windows")]
    impl DiscordIpc {
        fn connect() -> Option<Self> {
            use std::fs::OpenOptions;
            use std::os::windows::fs::OpenOptionsExt;

            // SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS prevents pipe impersonation;
            // FILE_FLAG_OVERLAPPED enables bounded read/write timeouts via CancelIoEx.
            const SECURITY_SQOS_PRESENT_ANONYMOUS: u32 = 0x0010_0000;
            const FILE_FLAG_OVERLAPPED: u32 = 0x4000_0000;

            for slot in 0..10u8 {
                let path = format!(r"\\.\pipe\discord-ipc-{slot}");
                let Ok(pipe) = OpenOptions::new()
                    .read(true)
                    .write(true)
                    .security_qos_flags(SECURITY_SQOS_PRESENT_ANONYMOUS)
                    .custom_flags(FILE_FLAG_OVERLAPPED)
                    .open(&path)
                else {
                    continue;
                };
                if !win_pipe::verify_pipe_handle_and_owner(&pipe) {
                    continue;
                }
                let mut ipc = Self { pipe };
                if ipc.handshake().is_ok() {
                    return Some(ipc);
                }
            }
            None
        }

        fn write_raw(&mut self, bytes: &[u8]) -> std::io::Result<()> {
            win_pipe::write_all_overlapped(&self.pipe, bytes, IPC_IO_TIMEOUT)
        }

        fn read_frame(&mut self) -> std::io::Result<(u32, String)> {
            let mut reader = TimedPipeReader {
                file: &mut self.pipe,
                deadline: Instant::now() + IPC_IO_TIMEOUT,
            };
            decode_frame(&mut reader)
        }
    }

    #[cfg(target_os = "linux")]
    struct DiscordIpc {
        stream: std::os::unix::net::UnixStream,
    }

    #[cfg(target_os = "linux")]
    impl DiscordIpc {
        fn candidate_dirs() -> Vec<std::path::PathBuf> {
            let mut dirs: Vec<std::path::PathBuf> = Vec::new();
            let mut push_unique = |p: std::path::PathBuf| {
                if !p.as_os_str().is_empty() && !dirs.iter().any(|d| d == &p) {
                    dirs.push(p);
                }
            };
            if let Ok(xdg) = std::env::var("XDG_RUNTIME_DIR") {
                if !xdg.is_empty() {
                    let base = std::path::PathBuf::from(xdg);
                    push_unique(base.clone());
                    push_unique(base.join("app").join("com.discordapp.Discord"));
                    push_unique(base.join("snap.discord"));
                }
            }
            for var in ["TMPDIR", "TMP", "TEMP"] {
                if let Ok(val) = std::env::var(var) {
                    if !val.is_empty() {
                        push_unique(std::path::PathBuf::from(val));
                    }
                }
            }
            push_unique(std::path::PathBuf::from("/tmp"));
            dirs
        }

        fn verify_peer_euid(stream: &std::os::unix::net::UnixStream, euid: u32) -> bool {
            use std::os::unix::io::AsRawFd;
            const SOL_SOCKET: i32 = 1;
            const SO_PEERCRED: i32 = 17;
            #[repr(C)]
            struct UCred {
                pid: i32,
                uid: u32,
                gid: u32,
            }
            extern "C" {
                fn getsockopt(
                    sockfd: i32,
                    level: i32,
                    optname: i32,
                    optval: *mut core::ffi::c_void,
                    optlen: *mut u32,
                ) -> i32;
            }
            let mut cred = UCred { pid: 0, uid: u32::MAX, gid: u32::MAX };
            let mut len = core::mem::size_of::<UCred>() as u32;
            let rc = unsafe {
                getsockopt(
                    stream.as_raw_fd(),
                    SOL_SOCKET,
                    SO_PEERCRED,
                    (&mut cred as *mut UCred).cast(),
                    &mut len,
                )
            };
            rc == 0 && len as usize == core::mem::size_of::<UCred>() && cred.uid == euid
        }

        fn connect() -> Option<Self> {
            use std::os::unix::fs::{FileTypeExt, MetadataExt};
            use std::os::unix::net::UnixStream;

            extern "C" {
                fn geteuid() -> u32;
            }
            let euid = unsafe { geteuid() };

            for dir in Self::candidate_dirs() {
                for slot in 0..10u8 {
                    let path = dir.join(format!("discord-ipc-{slot}"));
                    let Ok(meta) = std::fs::symlink_metadata(&path) else {
                        continue;
                    };
                    if !meta.file_type().is_socket() || meta.uid() != euid {
                        continue;
                    }
                    let Ok(stream) = UnixStream::connect(&path) else {
                        continue;
                    };
                    if !Self::verify_peer_euid(&stream, euid) {
                        continue;
                    }
                    if stream.set_read_timeout(Some(IPC_IO_TIMEOUT)).is_err()
                        || stream.set_write_timeout(Some(IPC_IO_TIMEOUT)).is_err()
                    {
                        continue;
                    }
                    let mut ipc = Self { stream };
                    if ipc.handshake().is_ok() {
                        return Some(ipc);
                    }
                }
            }
            None
        }

        fn write_raw(&mut self, bytes: &[u8]) -> std::io::Result<()> {
            self.stream.write_all(bytes)?;
            self.stream.flush()
        }

        fn read_frame(&mut self) -> std::io::Result<(u32, String)> {
            decode_frame(&mut self.stream)
        }
    }

    impl DiscordIpc {
        fn send_frame(&mut self, op: u32, payload: &[u8]) -> std::io::Result<()> {
            let wire = encode_frame(op, payload)?;
            self.write_raw(&wire)
        }

        fn read_reply_frame(&mut self) -> std::io::Result<(u32, String)> {
            for _ in 0..4 {
                let (op, body) = self.read_frame()?;
                match op {
                    OP_FRAME => return Ok((op, body)),
                    OP_PING => {
                        let _ = self.send_frame(OP_PONG, body.as_bytes());
                    }
                    OP_CLOSE => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::BrokenPipe,
                            "discord closed ipc connection",
                        ));
                    }
                    _ => {}
                }
            }
            Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "unexpected discord ipc opcode sequence",
            ))
        }

        fn handshake(&mut self) -> std::io::Result<()> {
            let hs = serde_json::json!({
                "v": 1,
                "client_id": DISCORD_CLIENT_ID
            })
            .to_string();
            self.send_frame(OP_HANDSHAKE, hs.as_bytes())?;
            let (op, body) = self.read_reply_frame()?;
            if op != OP_FRAME {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "discord handshake did not reply with op=1",
                ));
            }
            let parsed: serde_json::Value = serde_json::from_str(&body).map_err(|_| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "discord handshake reply was not valid JSON",
                )
            })?;
            if parsed.get("evt").and_then(|v| v.as_str()) != Some("READY") {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "discord handshake reply did not report evt=READY",
                ));
            }
            Ok(())
        }

        fn set_activity(&mut self, payload: &serde_json::Value) -> std::io::Result<()> {
            let json = payload.to_string();
            self.send_frame(OP_FRAME, json.as_bytes())?;
            let _ = self.read_reply_frame()?;
            Ok(())
        }

        fn close_quietly(&mut self) {
            let _ = self.send_frame(OP_CLOSE, b"{}");
        }
    }

    struct DesiredState {
        update: RpcUpdate,
        received_at: Instant,
    }

    impl DesiredState {
        fn effective_update(&self) -> RpcUpdate {
            let mut u = self.update.clone();
            if u.playing && u.duration_ms > 0 {
                let elapsed_ms = self.received_at.elapsed().as_millis() as u64;
                u.position_ms = u.position_ms.saturating_add(elapsed_ms).min(u.duration_ms);
            }
            u
        }
    }

    fn now_unix_ms() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0)
    }

    fn is_major_change(prev: &RpcUpdate, next: &RpcUpdate) -> bool {
        prev.enabled != next.enabled
            || prev.hide_on_pause != next.hide_on_pause
            || prev.playing != next.playing
            || prev.source != next.source
            || prev.id != next.id
            || prev.title != next.title
            || prev.artist != next.artist
            || prev.artwork != next.artwork
            || should_clear_activity(prev) != should_clear_activity(next)
    }

    fn drain_latest(
        rx: &mpsc::Receiver<RpcUpdate>,
        first: RpcUpdate,
    ) -> DesiredState {
        let mut latest = first;
        while let Ok(newer) = rx.try_recv() {
            latest = newer;
        }
        DesiredState {
            update: latest,
            received_at: Instant::now(),
        }
    }

    fn worker_loop(rx: mpsc::Receiver<RpcUpdate>) {
        let mut conn: Option<DiscordIpc> = None;
        let mut desired: Option<DesiredState> = None;
        let mut last_sent: Option<RpcUpdate> = None;
        let mut last_sent_at: Option<Instant> = None;
        let mut last_probe_at: Option<Instant> = None;
        let mut pending_dirty = false;
        let mut nonce_seq: u64 = 0;
        let pid = std::process::id();

        loop {
            // Drain any already-queued updates so bursts coalesce to the latest state.
            while let Ok(next) = rx.try_recv() {
                desired = Some(DesiredState {
                    update: next,
                    received_at: Instant::now(),
                });
                pending_dirty = true;
            }

            let wait_for = match desired.as_ref() {
                None => None,
                Some(state) => {
                    let clear = should_clear_activity(&state.update);
                    if clear {
                        // Send clear immediately if we have an active connection & hadn't cleared yet.
                        let need_clear = pending_dirty
                            || last_sent
                                .as_ref()
                                .is_some_and(|prev| !should_clear_activity(prev));
                        if need_clear {
                            if let Some(ipc) = conn.as_mut() {
                                nonce_seq = nonce_seq.wrapping_add(1);
                                let nonce = format!("poly-{nonce_seq}");
                                let payload = build_activity_payload(
                                    &state.update,
                                    now_unix_ms(),
                                    pid,
                                    &nonce,
                                );
                                if ipc.set_activity(&payload).is_err() {
                                    conn = None;
                                }
                            }
                            if !state.update.enabled {
                                if let Some(mut ipc) = conn.take() {
                                    ipc.close_quietly();
                                }
                                last_probe_at = None;
                            }
                            last_sent = Some(state.update.clone());
                            last_sent_at = Some(Instant::now());
                            pending_dirty = false;
                        }
                        // Zero probing while disabled or cleared.
                        None
                    } else if conn.is_none() {
                        let ready_to_probe = last_probe_at
                            .is_none_or(|t| t.elapsed() >= RECONNECT_INTERVAL);
                        if ready_to_probe {
                            last_probe_at = Some(Instant::now());
                            if let Some(mut ipc) = DiscordIpc::connect() {
                                let eff = state.effective_update();
                                nonce_seq = nonce_seq.wrapping_add(1);
                                let nonce = format!("poly-{nonce_seq}");
                                let payload = build_activity_payload(
                                    &eff,
                                    now_unix_ms(),
                                    pid,
                                    &nonce,
                                );
                                if ipc.set_activity(&payload).is_ok() {
                                    conn = Some(ipc);
                                    last_sent = Some(eff);
                                    last_sent_at = Some(Instant::now());
                                    pending_dirty = false;
                                }
                            }
                        }
                        if conn.is_none() {
                            let elapsed = last_probe_at
                                .map(|t| t.elapsed())
                                .unwrap_or(Duration::ZERO);
                            Some(RECONNECT_INTERVAL.saturating_sub(elapsed))
                        } else {
                            None
                        }
                    } else if pending_dirty {
                        let immediate = last_sent
                            .as_ref()
                            .is_none_or(|prev| is_major_change(prev, &state.update));
                        let interval_ok = last_sent_at
                            .is_none_or(|t| t.elapsed() >= MIN_SEND_INTERVAL);
                        if immediate || interval_ok {
                            let eff = state.effective_update();
                            let skip_identical = !immediate
                                && last_sent.as_ref().is_some_and(|prev| prev == &eff);
                            if skip_identical {
                                pending_dirty = false;
                                None
                            } else {
                                nonce_seq = nonce_seq.wrapping_add(1);
                                let nonce = format!("poly-{nonce_seq}");
                                let payload = build_activity_payload(
                                    &eff,
                                    now_unix_ms(),
                                    pid,
                                    &nonce,
                                );
                                let send_ok = conn
                                    .as_mut()
                                    .is_some_and(|ipc| ipc.set_activity(&payload).is_ok());
                                if send_ok {
                                    last_sent = Some(eff);
                                    last_sent_at = Some(Instant::now());
                                    pending_dirty = false;
                                    None
                                } else {
                                    conn = None;
                                    last_sent = None;
                                    last_probe_at = Some(Instant::now());
                                    Some(RECONNECT_INTERVAL)
                                }
                            }
                        } else {
                            let elapsed = last_sent_at
                                .map(|t| t.elapsed())
                                .unwrap_or(Duration::ZERO);
                            Some(MIN_SEND_INTERVAL.saturating_sub(elapsed))
                        }
                    } else {
                        None
                    }
                }
            };

            match wait_for {
                Some(timeout) => match rx.recv_timeout(timeout) {
                    Ok(first) => {
                        desired = Some(drain_latest(&rx, first));
                        pending_dirty = true;
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                },
                None => match rx.recv() {
                    Ok(first) => {
                        desired = Some(drain_latest(&rx, first));
                        pending_dirty = true;
                    }
                    Err(_) => break,
                },
            }
        }

        if let Some(mut ipc) = conn.take() {
            ipc.close_quietly();
        }
    }

    pub fn update(req: RpcUpdate) {
        if !req.enabled && WORKER_TX.get().is_none() {
            return;
        }
        let tx = WORKER_TX.get_or_init(|| {
            let (tx, rx) = mpsc::sync_channel::<RpcUpdate>(16);
            let _ = std::thread::Builder::new()
                .name("poly-discord-rpc".to_string())
                .spawn(move || worker_loop(rx));
            tx
        });
        let _ = tx.try_send(req);
    }
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
pub fn update(req: RpcUpdate) {
    desktop::update(req);
}

#[cfg(not(any(target_os = "windows", target_os = "linux")))]
pub fn update(_req: RpcUpdate) {}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn sample_playing() -> RpcUpdate {
        RpcUpdate {
            enabled: true,
            hide_on_pause: true,
            playing: true,
            title: "Sex With My Ex".to_string(),
            artist: "Lil Peep".to_string(),
            artwork: Some("https://i1.sndcdn.com/artworks-000123-t500x500.jpg".to_string()),
            source: "soundcloud".to_string(),
            id: "445566778".to_string(),
            position_ms: 42_000,
            duration_ms: 180_000,
        }
    }

    #[test]
    fn ipc_framing_roundtrip_and_64k_cap() {
        let body = br#"{"v":1,"client_id":"1585315728670589121"}"#;
        let wire = encode_frame(OP_HANDSHAKE, body).expect("encode handshake");
        assert_eq!(&wire[0..4], &OP_HANDSHAKE.to_le_bytes());
        assert_eq!(&wire[4..8], &(body.len() as u32).to_le_bytes());
        assert_eq!(&wire[8..], body);

        let mut cursor = Cursor::new(wire);
        let (op, decoded) = decode_frame(&mut cursor).expect("decode handshake");
        assert_eq!(op, OP_HANDSHAKE);
        assert_eq!(decoded.as_bytes(), body);

        // Oversized outbound payload rejected before framing.
        let huge = vec![b'a'; MAX_IPC_FRAME_BYTES + 1];
        assert!(encode_frame(OP_FRAME, &huge).is_err());

        // Corrupt inbound header claiming > 64 KiB rejected without OOM.
        let mut malicious = Vec::new();
        malicious.extend_from_slice(&OP_FRAME.to_le_bytes());
        malicious.extend_from_slice(&((MAX_IPC_FRAME_BYTES as u32) + 1).to_le_bytes());
        malicious.extend_from_slice(b"{}");
        let err = decode_frame(&mut Cursor::new(malicious)).unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
    }

    #[test]
    fn activity_payload_playing_spotify_and_youtube() {
        let now_ms = 1_750_000_000_000u64;
        let mut req = sample_playing();
        req.source = "spotify".to_string();
        req.id = "4cOdK2wGLETKBW3PvgPWqT".to_string();
        req.artwork = Some("https://i.scdn.co/image/ab67616d0000b2731234567890abcdef".to_string());

        let payload = build_activity_payload(&req, now_ms, 4242, "poly-1");
        assert_eq!(payload["cmd"], "SET_ACTIVITY");
        assert_eq!(payload["nonce"], "poly-1");
        assert_eq!(payload["args"]["pid"], 4242);

        let act = &payload["args"]["activity"];
        assert_eq!(act["type"], 2);
        assert_eq!(act["status_display_type"], 0);
        assert_eq!(act["details"], "Sex With My Ex");
        assert_eq!(act["state"], "Lil Peep");
        assert_eq!(act["timestamps"]["start"], (now_ms - 42_000) / 1000);
        assert_eq!(act["timestamps"]["end"], (now_ms - 42_000 + 180_000) / 1000);
        assert_eq!(
            act["assets"]["large_image"],
            "https://i.scdn.co/image/ab67616d0000b2731234567890abcdef"
        );
        assert!(act["assets"].get("large_text").is_none());
        assert_eq!(act["assets"]["small_image"], "poly_logo");
        assert_eq!(act["assets"]["small_text"], "Poly Music");
        assert_eq!(act["buttons"][0]["label"], "Слушать в Poly Music");
        assert_eq!(
            act["buttons"][0]["url"],
            "https://music.polyhrome.online/t/spotify/4cOdK2wGLETKBW3PvgPWqT"
        );

        // YouTube track check.
        req.source = "youtube".to_string();
        req.id = "dQw4w9WgXcQ".to_string();
        req.artwork = Some("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg".to_string());
        let yt = build_activity_payload(&req, now_ms, 4242, "poly-2");
        assert_eq!(
            yt["args"]["activity"]["assets"]["large_image"],
            "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"
        );
        assert_eq!(
            yt["args"]["activity"]["buttons"][0]["url"],
            "https://music.polyhrome.online/t/youtube/dQw4w9WgXcQ"
        );
    }

    #[test]
    fn activity_payload_pause_and_disable_behaviors() {
        let now_ms = 1_750_000_000_000u64;

        // Paused with hide_on_pause = true -> activity: null
        let mut paused_hidden = sample_playing();
        paused_hidden.playing = false;
        paused_hidden.hide_on_pause = true;
        let cleared = build_activity_payload(&paused_hidden, now_ms, 100, "poly-3");
        assert!(cleared["args"]["activity"].is_null());

        // Paused with hide_on_pause = false -> no timestamps, "На паузе · Poly Music"
        let mut paused_shown = sample_playing();
        paused_shown.playing = false;
        paused_shown.hide_on_pause = false;
        let shown = build_activity_payload(&paused_shown, now_ms, 100, "poly-4");
        let act = &shown["args"]["activity"];
        assert!(act.is_object());
        assert_eq!(act["type"], 2);
        assert!(act.get("timestamps").is_none());
        assert_eq!(act["assets"]["small_text"], "На паузе · Poly Music");

        // Disabled -> activity: null
        let mut disabled = sample_playing();
        disabled.enabled = false;
        let off = build_activity_payload(&disabled, now_ms, 100, "poly-5");
        assert!(off["args"]["activity"].is_null());

        // Empty title with hide_on_pause = false -> clean idle Poly Music card (stays visible on stop!)
        let mut empty_title = sample_playing();
        empty_title.playing = false;
        empty_title.hide_on_pause = false;
        empty_title.title = "  \r\n\t ".to_string();
        let empty_res = build_activity_payload(&empty_title, now_ms, 100, "poly-6");
        let idle_act = &empty_res["args"]["activity"];
        assert!(idle_act.is_object());
        assert_eq!(idle_act["type"], 2);
        assert_eq!(idle_act["status_display_type"], 0);
        assert_eq!(idle_act["details"], "На паузе");
        assert_eq!(idle_act["assets"]["large_image"], "poly_logo");
        assert!(idle_act.get("timestamps").is_none());
        assert!(idle_act.get("state").is_none());

        // Empty title with hide_on_pause = true -> activity: null
        let mut empty_hidden = empty_title;
        empty_hidden.hide_on_pause = true;
        let empty_hidden_res = build_activity_payload(&empty_hidden, now_ms, 100, "poly-6b");
        assert!(empty_hidden_res["args"]["activity"].is_null());
    }

    #[test]
    fn activity_payload_clamps_1_char_and_250_char_cyrillic_safely() {
        let now_ms = 1_750_000_000_000u64;

        // 1-char Cyrillic title & artist padded with U+200B so length == 2 chars.
        let mut short_req = sample_playing();
        short_req.title = "Я".to_string();
        short_req.artist = "Ё".to_string();
        let short_p = build_activity_payload(&short_req, now_ms, 7, "poly-7");
        let short_act = &short_p["args"]["activity"];
        assert_eq!(short_act["details"], "Я\u{200B}");
        assert_eq!(short_act["state"], "Ё\u{200B}");
        assert_eq!(short_act["details"].as_str().unwrap().chars().count(), 2);
        assert_eq!(short_act["state"].as_str().unwrap().chars().count(), 2);

        // 250-char Cyrillic title & artist truncated UTF-8 safely to <= 128 chars.
        let long_cyrillic: String = "ДлинныйКириллическийТрек".repeat(12);
        assert!(long_cyrillic.chars().count() >= 250);
        let mut long_req = sample_playing();
        long_req.title = long_cyrillic.clone();
        long_req.artist = long_cyrillic;
        let long_p = build_activity_payload(&long_req, now_ms, 7, "poly-8");
        let long_act = &long_p["args"]["activity"];
        let details = long_act["details"].as_str().unwrap();
        let state = long_act["state"].as_str().unwrap();
        assert_eq!(details.chars().count(), 128);
        assert!(details.ends_with('…'));
        assert_eq!(state.chars().count(), 128);
        assert!(state.ends_with('…'));
        assert!(long_act["assets"].get("large_text").is_none());
    }

    #[test]
    fn activity_payload_local_external_and_untrusted_artwork_hardening() {
        let now_ms = 1_750_000_000_000u64;

        // Local track: no buttons, poly_logo fallback even if artwork string is set.
        let mut local_req = sample_playing();
        local_req.source = "local".to_string();
        local_req.id = "C:\\Users\\Alice\\music.mp3".to_string();
        local_req.artwork = Some("file:///C:/Users/Alice/cover.jpg".to_string());
        let local_p = build_activity_payload(&local_req, now_ms, 9, "poly-9");
        let local_act = &local_p["args"]["activity"];
        assert!(local_act.get("buttons").is_none());
        assert_eq!(local_act["assets"]["large_image"], "poly_logo");

        // External track: no buttons.
        let mut ext_req = sample_playing();
        ext_req.source = "external".to_string();
        ext_req.id = "archive:item1".to_string();
        let ext_p = build_activity_payload(&ext_req, now_ms, 9, "poly-10");
        assert!(ext_p["args"]["activity"].get("buttons").is_none());

        // Path traversal track id -> no buttons.
        let mut trav_req = sample_playing();
        trav_req.source = "youtube".to_string();
        trav_req.id = "../secret".to_string();
        let trav_p = build_activity_payload(&trav_req, now_ms, 9, "poly-11");
        assert!(trav_p["args"]["activity"].get("buttons").is_none());

        // Untrusted / HTTP / file:// / local: / loopback / private IP / oversized artwork -> poly_logo.
        let oversized = format!("https://i.ytimg.com/vi/{}/hq.jpg", "a".repeat(520));
        for bad in [
            "http://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg",
            "file:///etc/passwd",
            "local:cover.png",
            "https://127.0.0.1/cover.jpg",
            "https://192.168.1.10/cover.jpg",
            "https://localhost/cover.jpg",
            "https://evil.example/tracker.png",
            "https://i.ytimg.com:8443/vi/abc/hq.jpg",
            "https://user:pass@i.ytimg.com/vi/abc/hq.jpg",
            oversized.as_str(),
        ] {
            assert_eq!(
                sanitize_artwork_url(Some(bad)),
                "poly_logo",
                "expected bad artwork {bad:?} to fall back to poly_logo"
            );
        }
    }

    #[test]
    fn rpc_update_json_parsing_handles_full_and_minimal_clear() {
        let full = br#"{
            "enabled": true,
            "hide_on_pause": false,
            "playing": true,
            "title": "Star Shopping",
            "artist": "Lil Peep",
            "artwork": "https://i1.sndcdn.com/artworks-1-t500x500.jpg",
            "source": "soundcloud",
            "id": "12345",
            "position_ms": 15000,
            "duration_ms": 142000
        }"#;
        let parsed = RpcUpdate::from_json_bytes(full).expect("parse full");
        assert!(parsed.enabled);
        assert!(!parsed.hide_on_pause);
        assert!(parsed.playing);
        assert_eq!(parsed.title, "Star Shopping");
        assert_eq!(parsed.artist, "Lil Peep");
        assert_eq!(parsed.position_ms, 15_000);
        assert_eq!(parsed.duration_ms, 142_000);

        let minimal_clear = br#"{"enabled":false}"#;
        let cleared = RpcUpdate::from_json_bytes(minimal_clear).expect("parse minimal clear");
        assert!(!cleared.enabled);
        assert!(!cleared.hide_on_pause);
        assert!(!cleared.playing);
        assert!(cleared.title.is_empty());

        // Missing required 'enabled' bool rejected.
        assert!(RpcUpdate::from_json_bytes(br#"{"title":"x"}"#).is_err());
        assert!(RpcUpdate::from_json_bytes(b"not-json").is_err());
    }
}
