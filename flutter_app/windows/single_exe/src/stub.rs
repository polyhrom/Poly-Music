#![windows_subsystem = "windows"]

#[cfg(all(windows, not(test), not(target_feature = "crt-static")))]
compile_error!("+crt-static required");

use std::env;
use std::ffi::c_void;
use std::fs::{self, File};
use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
use std::path::{Component, Path, PathBuf};
use std::process::{self, Command};

use sha2::{Digest, Sha256};

const BUNDLE_MAGIC: &[u8; 8] = b"PLYBND01";
const TRAILER_MAGIC: &[u8; 8] = b"POLYSFX1";
const TRAILER_LEN: u64 = 56;
const MAX_COMPRESSED_BYTES: u64 = 256 * 1024 * 1024;
const MAX_BUNDLE_BYTES: u64 = 512 * 1024 * 1024;
const MAX_BUNDLE_FILES: u32 = 4096;
const MAX_REL_PATH_LEN: u32 = 1024;
const CORE_BINARIES: &[&str] = &["poly_music.exe", "poly_core.dll", "flutter_windows.dll"];
const LOAD_LIBRARY_SEARCH_SYSTEM32: u32 = 0x0000_0800;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
const DRIVE_FIXED: u32 = 3;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const WAIT_OBJECT_0: u32 = 0x0000_0000;
const WAIT_ABANDONED: u32 = 0x0000_0080;
const SYNCHRONIZE: u32 = 0x0010_0000;
const MB_OK: u32 = 0x0000_0000;
const MB_ICONERROR: u32 = 0x0000_0010;
const SW_SHOW: i32 = 5;
const SW_RESTORE: i32 = 9;
const SINGLE_INSTANCE_MUTEX_NAME: &str = r"Local\PolyMusicWindowsInstance";
const WINDOW_CLASS_NAME: &str = "FLUTTER_RUNNER_WIN32_WINDOW";
const WINDOW_TITLE: &str = "Poly Music";
const MAIN_WINDOW_PROP: &str = "PolyMusicMainWindow";

#[repr(C)]
struct Guid {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [u8; 8],
}

/// `FOLDERID_LocalAppData` (`{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}`).
const FOLDERID_LOCAL_APP_DATA: Guid = Guid {
    data1: 0xF1B3_2785,
    data2: 0x6FBA,
    data3: 0x4FCF,
    data4: [0x9D, 0x55, 0x7B, 0x8E, 0x7F, 0x15, 0x70, 0x91],
};

#[link(name = "user32")]
extern "system" {
    fn MessageBoxW(
        hwnd: *mut c_void,
        text: *const u16,
        caption: *const u16,
        utype: u32,
    ) -> i32;
    fn FindWindowW(class_name: *const u16, window_name: *const u16) -> *mut c_void;
    fn FindWindowExW(
        hwnd_parent: *mut c_void,
        hwnd_child_after: *mut c_void,
        class_name: *const u16,
        window_name: *const u16,
    ) -> *mut c_void;
    fn GetPropW(hwnd: *mut c_void, name: *const u16) -> *mut c_void;
    fn GetWindowThreadProcessId(hwnd: *mut c_void, process_id: *mut u32) -> u32;
    fn AllowSetForegroundWindow(process_id: u32) -> i32;
    fn IsWindowVisible(hwnd: *mut c_void) -> i32;
    fn IsIconic(hwnd: *mut c_void) -> i32;
    fn ShowWindow(hwnd: *mut c_void, cmd_show: i32) -> i32;
    fn SetForegroundWindow(hwnd: *mut c_void) -> i32;
    fn BringWindowToTop(hwnd: *mut c_void) -> i32;
}

#[link(name = "kernel32")]
extern "system" {
    fn SetDefaultDllDirectories(directory_flags: u32) -> i32;
    fn GetDriveTypeW(lp_root_path_name: *const u16) -> u32;
    fn QueryFullProcessImageNameW(
        h_process: *mut c_void,
        dw_flags: u32,
        lp_exe_name: *mut u16,
        lpdw_size: *mut u32,
    ) -> i32;
    fn CreateMutexW(
        lp_mutex_attributes: *mut c_void,
        b_initial_owner: i32,
        lp_name: *const u16,
    ) -> *mut c_void;
    fn OpenMutexW(
        dw_desired_access: u32,
        b_inherit_handle: i32,
        lp_name: *const u16,
    ) -> *mut c_void;
    fn OpenProcess(
        dw_desired_access: u32,
        b_inherit_handle: i32,
        dw_process_id: u32,
    ) -> *mut c_void;
    fn WaitForSingleObject(h_handle: *mut c_void, dw_milliseconds: u32) -> u32;
    fn ReleaseMutex(h_mutex: *mut c_void) -> i32;
    fn CloseHandle(h_object: *mut c_void) -> i32;
}

#[link(name = "shell32")]
extern "system" {
    fn SHGetKnownFolderPath(
        rfid: *const Guid,
        dw_flags: u32,
        h_token: *mut c_void,
        ppsz_path: *mut *mut u16,
    ) -> i32;
}

#[link(name = "ole32")]
extern "system" {
    fn CoTaskMemFree(pv: *mut c_void);
}

fn to_wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn show_error(msg: &str) {
    let text = to_wide_null(msg);
    let caption = to_wide_null("Poly Music");
    unsafe {
        MessageBoxW(
            std::ptr::null_mut(),
            text.as_ptr(),
            caption.as_ptr(),
            MB_OK | MB_ICONERROR,
        );
    }
}

struct ExtractLock {
    handle: *mut c_void,
    locked: bool,
}

impl ExtractLock {
    fn acquire() -> Self {
        let name = to_wide_null(r"Local\PolyMusicSingleExeExtract");
        let handle = unsafe { CreateMutexW(std::ptr::null_mut(), 0, name.as_ptr()) };
        if handle.is_null() {
            return Self {
                handle: std::ptr::null_mut(),
                locked: false,
            };
        }
        let res = unsafe { WaitForSingleObject(handle, 30_000) };
        let locked = res == WAIT_OBJECT_0 || res == WAIT_ABANDONED;
        Self { handle, locked }
    }
}

impl Drop for ExtractLock {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            if self.locked {
                unsafe {
                    ReleaseMutex(self.handle);
                }
            }
            unsafe {
                CloseHandle(self.handle);
            }
        }
    }
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn is_reparse_point(path: &Path) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        fs::symlink_metadata(path)
            .map(|m| (m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
            .unwrap_or(false)
    }
    #[cfg(not(windows))]
    {
        fs::symlink_metadata(path)
            .map(|m| m.file_type().is_symlink())
            .unwrap_or(false)
    }
}

fn ensure_safe_dir(path: &Path) -> Result<(), String> {
    if path.exists() {
        if is_reparse_point(path) {
            return Err(format!(
                "Обнаружена небезопасная символическая ссылка / junction: {}",
                path.display()
            ));
        }
        let meta = fs::symlink_metadata(path)
            .map_err(|e| format!("Не удалось проверить каталог {}: {e}", path.display()))?;
        if !meta.is_dir() {
            return Err(format!("Ожидался каталог: {}", path.display()));
        }
        return Ok(());
    }
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() && parent != path {
            if parent.exists() && is_reparse_point(parent) {
                return Err(format!(
                    "Обнаружена небезопасная символическая ссылка / junction: {}",
                    parent.display()
                ));
            }
        }
    }
    fs::create_dir_all(path)
        .map_err(|e| format!("Не удалось создать каталог {}: {e}", path.display()))?;
    if is_reparse_point(path) {
        return Err(format!(
            "Каталог оказался reparse point: {}",
            path.display()
        ));
    }
    Ok(())
}

/// Resolves `%LOCALAPPDATA%\PolyMusic` strictly via `SHGetKnownFolderPath(FOLDERID_LocalAppData)`
/// so a manipulated `LOCALAPPDATA` env var or shared `%TEMP%` directory can never be abused.
fn app_data_root() -> Result<PathBuf, String> {
    let mut raw_ptr: *mut u16 = std::ptr::null_mut();
    let hr = unsafe {
        SHGetKnownFolderPath(
            &FOLDERID_LOCAL_APP_DATA,
            0,
            std::ptr::null_mut(),
            &mut raw_ptr,
        )
    };
    if hr < 0 || raw_ptr.is_null() {
        return Err(format!(
            "Не удалось определить папку LocalAppData (HRESULT 0x{:08x})",
            hr as u32
        ));
    }
    let path_str = unsafe {
        let mut len = 0usize;
        while *raw_ptr.add(len) != 0 {
            len += 1;
        }
        let slice = std::slice::from_raw_parts(raw_ptr, len);
        let s = String::from_utf16_lossy(slice);
        CoTaskMemFree(raw_ptr.cast());
        s
    };
    if path_str.is_empty() {
        return Err("SHGetKnownFolderPath вернул пустой путь LocalAppData".to_string());
    }
    Ok(PathBuf::from(path_str).join("PolyMusic"))
}

fn runtime_cache_root() -> Result<PathBuf, String> {
    Ok(app_data_root()?.join("runtime"))
}

fn is_fixed_local_drive(norm_lc: &str) -> bool {
    let b = norm_lc.as_bytes();
    if b.len() < 3 || !b[0].is_ascii_alphabetic() || b[1] != b':' || b[2] != b'\\' {
        return false;
    }
    let root_drive = format!("{}:\\", (b[0] as char).to_ascii_uppercase());
    let wide = to_wide_null(&root_drive);
    unsafe { GetDriveTypeW(wide.as_ptr()) == DRIVE_FIXED }
}

fn is_ephemeral_launcher_path(path: &Path) -> bool {
    let norm = path.to_string_lossy().replace('/', "\\").to_ascii_lowercase();
    if norm.is_empty() {
        return true;
    }
    // Reject UNC shares (`\\host\share\...`), Windows device paths (`\\.\`, `\\?\`),
    // and non-fixed drives (removable / network / unknown).
    if norm.starts_with("\\\\") || !is_fixed_local_drive(&norm) {
        return true;
    }
    let sys_temp = env::temp_dir()
        .to_string_lossy()
        .replace('/', "\\")
        .to_ascii_lowercase();
    let sys_temp_trimmed = sys_temp.trim_end_matches('\\');
    if !sys_temp_trimmed.is_empty()
        && (norm == sys_temp_trimmed || norm.starts_with(&format!("{sys_temp_trimmed}\\")))
    {
        return true;
    }
    norm.contains("\\ota_update\\")
        || norm.contains("\\polymusic\\runtime\\v-")
        || norm.contains("\\appdata\\local\\temp\\")
        || norm.ends_with("\\runtime\\poly_music.exe")
}

fn persist_stable_launcher_path(exe_path: &Path, root: &Path) {
    if is_ephemeral_launcher_path(exe_path) {
        return;
    }
    let Some(path_str) = exe_path.to_str() else {
        return;
    };
    if ensure_safe_dir(root).is_err() {
        return;
    }
    let marker = root.join("launcher.path");
    if marker.exists() && is_reparse_point(&marker) {
        return;
    }
    let tmp = root.join(format!("launcher.path.tmp-{}", process::id()));
    if fs::write(&tmp, path_str.as_bytes()).is_ok() {
        if fs::rename(&tmp, &marker).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }
}

fn sha256_file(path: &Path) -> Result<String, String> {
    if is_reparse_point(path) {
        return Err(format!("Отклонён reparse point: {}", path.display()));
    }
    let mut f = File::open(path).map_err(|e| format!("Не удалось открыть {}: {e}", path.display()))?;
    let meta = f
        .metadata()
        .map_err(|e| format!("Не удалось получить metadata {}: {e}", path.display()))?;
    if !meta.is_file() {
        return Err(format!("Не обычный файл: {}", path.display()));
    }
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f
            .read(&mut buf)
            .map_err(|e| format!("Ошибка чтения {}: {e}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex_lower(&hasher.finalize()))
}

fn parse_ready_manifest(raw: &str, expected_full_hex: &str) -> Option<Vec<(String, String)>> {
    let mut lines = raw.lines();
    if lines.next()?.trim() != expected_full_hex {
        return None;
    }
    let mut entries = Vec::new();
    for line in lines {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let (hex, name) = line.split_once(' ')?;
        if hex.len() != 64 || !hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
            return None;
        }
        entries.push((name.to_string(), hex.to_string()));
    }
    Some(entries)
}

fn is_ready(target_dir: &Path, full_hex: &str) -> bool {
    if !target_dir.exists() || is_reparse_point(target_dir) {
        return false;
    }
    let ready_path = target_dir.join(".ready");
    if is_reparse_point(&ready_path) {
        return false;
    }
    let Ok(marker) = fs::read_to_string(&ready_path) else {
        return false;
    };
    let Some(recorded) = parse_ready_manifest(&marker, full_hex) else {
        return false;
    };
    for core in CORE_BINARIES {
        let Some((_, expected_hash)) = recorded.iter().find(|(n, _)| n == core) else {
            return false;
        };
        let bin_path = target_dir.join(core);
        if !bin_path.is_file() || is_reparse_point(&bin_path) {
            return false;
        }
        let Ok(actual_hash) = sha256_file(&bin_path) else {
            return false;
        };
        if actual_hash != *expected_hash {
            return false;
        }
    }
    let font_manifest = target_dir
        .join("data")
        .join("flutter_assets")
        .join("FontManifest.json");
    font_manifest.is_file() && !is_reparse_point(&font_manifest)
}

fn safe_join_rel(base: &Path, rel: &str) -> Result<PathBuf, &'static str> {
    if rel.is_empty() || rel.contains(':') || rel.starts_with('/') || rel.starts_with('\\') {
        return Err("недопустимый путь в архиве");
    }
    let mut out = base.to_path_buf();
    for seg in rel.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." || seg.contains('\\') {
            return Err("недопустимый сегмент пути в архиве");
        }
        let candidate = Path::new(seg);
        let mut comps = candidate.components();
        match (comps.next(), comps.next()) {
            (Some(Component::Normal(_)), None) => out.push(seg),
            _ => return Err("недопустимый компонент пути в архиве"),
        }
    }
    Ok(out)
}

fn read_u32_le(r: &mut dyn Read) -> Result<u32, io::Error> {
    let mut buf = [0u8; 4];
    r.read_exact(&mut buf)?;
    Ok(u32::from_le_bytes(buf))
}

fn read_u64_le(r: &mut dyn Read) -> Result<u64, io::Error> {
    let mut buf = [0u8; 8];
    r.read_exact(&mut buf)?;
    Ok(u64::from_le_bytes(buf))
}

/// Streams a verified compressed bundle directly to disk with bounded zstd decoding
/// (`window_log_max(27)` and `<= MAX_BUNDLE_BYTES` uncompressed output), rejecting
/// reparse points and verifying core binary SHA-256 hashes before finalizing.
fn extract_bundle_stream<R: Read>(
    reader: R,
    full_hex: &str,
    build_id: &str,
    cache_root: &Path,
    target_dir: &Path,
) -> Result<(), String> {
    ensure_safe_dir(cache_root)?;

    let mut dec = zstd::stream::read::Decoder::new(BufReader::new(reader))
        .map_err(|e| format!("Не удалось инициализировать zstd-декодер: {e}"))?
        .single_frame();
    dec.window_log_max(27)
        .map_err(|e| format!("Не удалось ограничить окно zstd: {e}"))?;

    let mut stream = dec.take(MAX_BUNDLE_BYTES + 1);
    let mut magic = [0u8; 8];
    stream
        .read_exact(&mut magic)
        .map_err(|e| format!("Повреждённый заголовок архива: {e}"))?;
    if &magic != BUNDLE_MAGIC {
        return Err("Неизвестный формат встроенного архива Poly Music.".to_string());
    }

    let file_count = read_u32_le(&mut stream)
        .map_err(|e| format!("Повреждён счётчик файлов в архиве: {e}"))?;
    if file_count == 0 || file_count > MAX_BUNDLE_FILES {
        return Err(format!("Недопустимое число файлов в архиве: {file_count}"));
    }

    let tmp_dir = cache_root.join(format!("v-{build_id}.tmp-{}", process::id()));
    if tmp_dir.exists() {
        if is_reparse_point(&tmp_dir) {
            return Err("Обнаружена небезопасная временная папка распаковки".to_string());
        }
        fs::remove_dir_all(&tmp_dir)
            .map_err(|e| format!("Не удалось очистить временную папку: {e}"))?;
    }
    fs::create_dir(&tmp_dir)
        .map_err(|e| format!("Не удалось создать папку распаковки: {e}"))?;

    let extract_res: Result<Vec<(String, String)>, String> = (|| {
        let mut total_extracted: u64 = 12; // magic + file_count
        let mut core_hashes: Vec<(String, String)> = Vec::new();
        let mut copy_buf = vec![0u8; 64 * 1024];

        for _ in 0..file_count {
            let path_len = read_u32_le(&mut stream)
                .map_err(|e| format!("Повреждён размер пути в архиве: {e}"))?;
            if path_len == 0 || path_len > MAX_REL_PATH_LEN {
                return Err(format!("Недопустимая длина пути в архиве: {path_len}"));
            }
            let mut path_buf = vec![0u8; path_len as usize];
            stream
                .read_exact(&mut path_buf)
                .map_err(|e| format!("Повреждено имя файла в архиве: {e}"))?;
            let rel_str = std::str::from_utf8(&path_buf)
                .map_err(|_| "Некорректная кодировка пути".to_string())?;
            let dst_path = safe_join_rel(&tmp_dir, rel_str).map_err(|s| s.to_string())?;

            let data_len = read_u64_le(&mut stream)
                .map_err(|e| format!("Повреждён размер файла в архиве: {e}"))?;
            total_extracted = total_extracted
                .checked_add(4 + u64::from(path_len) + 8)
                .and_then(|n| n.checked_add(data_len))
                .ok_or_else(|| "Переполнение размера встроенного архива".to_string())?;
            if total_extracted > MAX_BUNDLE_BYTES {
                return Err("Размер встроенного архива превышает допустимый лимит".to_string());
            }

            if let Some(parent) = dst_path.parent() {
                ensure_safe_dir(parent)?;
            }
            if dst_path.exists() && is_reparse_point(&dst_path) {
                return Err(format!("Отклонён reparse point: {}", dst_path.display()));
            }
            let mut out_f = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&dst_path)
                .map_err(|e| format!("Не удалось создать {}: {e}", dst_path.display()))?;

            let track_hash = CORE_BINARIES.contains(&rel_str);
            let mut hasher = track_hash.then(Sha256::new);
            let mut rem = data_len;
            while rem > 0 {
                let want = (rem as usize).min(copy_buf.len());
                stream
                    .read_exact(&mut copy_buf[..want])
                    .map_err(|_| "Неожиданный конец встроенного архива.".to_string())?;
                out_f
                    .write_all(&copy_buf[..want])
                    .map_err(|e| format!("Не удалось записать {}: {e}", dst_path.display()))?;
                if let Some(ref mut h) = hasher {
                    h.update(&copy_buf[..want]);
                }
                rem -= want as u64;
            }
            out_f
                .flush()
                .map_err(|e| format!("Ошибка записи {}: {e}", dst_path.display()))?;
            drop(out_f);

            if let Some(h) = hasher {
                let expected = hex_lower(&h.finalize());
                // Re-read written core binary from disk to guard against write-time tampering.
                let actual = sha256_file(&dst_path)?;
                if actual != expected {
                    return Err(format!("Ошибка проверки SHA-256 для {rel_str}"));
                }
                core_hashes.push((rel_str.to_string(), expected));
            }
        }

        // Ensure no unexpected trailing uncompressed payload beyond MAX_BUNDLE_BYTES.
        let mut extra = [0u8; 1];
        if stream.read(&mut extra).unwrap_or(0) != 0 {
            return Err("Встроенный архив содержит неожиданные лишние данные.".to_string());
        }
        Ok(core_hashes)
    })();

    let core_hashes = match extract_res {
        Ok(h) => h,
        Err(e) => {
            let _ = fs::remove_dir_all(&tmp_dir);
            return Err(e);
        }
    };

    let mut ready_body = String::from(full_hex);
    ready_body.push('\n');
    for (name, hex) in &core_hashes {
        ready_body.push_str(hex);
        ready_body.push(' ');
        ready_body.push_str(name);
        ready_body.push('\n');
    }
    if let Err(e) = fs::write(tmp_dir.join(".ready"), ready_body.as_bytes()) {
        let _ = fs::remove_dir_all(&tmp_dir);
        return Err(format!("Не удалось записать маркер готовности: {e}"));
    }

    if target_dir.exists() {
        if is_reparse_point(target_dir) {
            let _ = fs::remove_dir_all(&tmp_dir);
            return Err("Целевая папка кэша является reparse point.".to_string());
        }
        let _ = fs::remove_dir_all(target_dir);
    }
    if fs::rename(&tmp_dir, target_dir).is_err() {
        let _ = fs::remove_dir_all(&tmp_dir);
        if !is_ready(target_dir, full_hex) {
            return Err("Не удалось финализировать папку запуска Poly Music.".to_string());
        }
    }

    if !is_ready(target_dir, full_hex) {
        return Err("Проверка целостности распакованных бинарных файлов не пройдена.".to_string());
    }

    Ok(())
}

fn extract_runtime(
    exe_path: &Path,
    payload_offset: u64,
    payload_len: u64,
    expected_sha256: &[u8; 32],
    full_hex: &str,
    build_id: &str,
    cache_root: &Path,
    target_dir: &Path,
) -> Result<(), String> {
    if payload_len == 0 || payload_len > MAX_COMPRESSED_BYTES {
        return Err("Слишком большой или пустой встроенный архив.".to_string());
    }

    let mut f = File::open(exe_path).map_err(|e| format!("Не удалось открыть exe: {e}"))?;
    f.seek(SeekFrom::Start(payload_offset))
        .map_err(|e| format!("Ошибка чтения позиции данных: {e}"))?;

    // Stream-verify compressed payload SHA-256 without buffering twice.
    let mut hasher = Sha256::new();
    let mut rem = payload_len;
    let mut buf = vec![0u8; 64 * 1024];
    while rem > 0 {
        let want = (rem as usize).min(buf.len());
        f.read_exact(&mut buf[..want]).map_err(|_| {
            "Файл PolyMusic.exe скачан не полностью или повреждён. Пожалуйста, скачайте его заново."
                .to_string()
        })?;
        hasher.update(&buf[..want]);
        rem -= want as u64;
    }
    let actual_sha: [u8; 32] = hasher.finalize().into();
    if &actual_sha != expected_sha256 {
        return Err(
            "Файл PolyMusic.exe скачан не полностью или повреждён. Пожалуйста, скачайте его заново."
                .to_string(),
        );
    }

    f.seek(SeekFrom::Start(payload_offset))
        .map_err(|e| format!("Ошибка возврата к началу архива: {e}"))?;
    extract_bundle_stream(f.take(payload_len), full_hex, build_id, cache_root, target_dir)
}

fn wait_for_previous_process() {
    if let Ok(raw) = env::var("POLY_WAIT_PID") {
        if let Ok(wait_pid) = raw.trim().parse::<u32>() {
            if wait_pid > 0 && wait_pid != process::id() {
                unsafe {
                    let handle = OpenProcess(SYNCHRONIZE, 0, wait_pid);
                    if !handle.is_null() {
                        WaitForSingleObject(handle, 15_000);
                        CloseHandle(handle);
                    }
                }
            }
        }
    }
}

fn append_path_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(suffix);
    PathBuf::from(os)
}

fn cleanup_updater_artifacts(exe_path: &Path) {
    let _ = fs::remove_file(append_path_suffix(exe_path, ".poly-old"));
    let _ = fs::remove_file(append_path_suffix(exe_path, ".poly-new"));
}

fn cleanup_old_runtimes(cache_root: &Path, current_dir_name: &str) {
    if is_reparse_point(cache_root) {
        return;
    }
    if let Ok(siblings) = fs::read_dir(cache_root) {
        for sib in siblings.flatten() {
            let name = sib.file_name();
            let name_str = name.to_string_lossy();
            let p = sib.path();
            if name_str.starts_with("v-") && name_str != current_dir_name && !is_reparse_point(&p) {
                let _ = fs::remove_dir_all(p);
            }
        }
    }
}

fn trailer_bounds_valid(payload_offset: u64, payload_len: u64, file_len: u64) -> bool {
    payload_offset
        .checked_add(payload_len)
        .and_then(|end| end.checked_add(TRAILER_LEN))
        == Some(file_len)
}

fn query_process_image_path(pid: u32) -> Option<PathBuf> {
    if pid == 0 {
        return None;
    }
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if handle.is_null() {
        return None;
    }
    let mut buf = vec![0u16; 1024];
    let mut size = buf.len() as u32;
    let ok = unsafe { QueryFullProcessImageNameW(handle, 0, buf.as_mut_ptr(), &mut size) };
    unsafe {
        CloseHandle(handle);
    }
    if ok == 0 || size == 0 {
        return None;
    }
    let path = String::from_utf16_lossy(&buf[..size as usize]);
    Some(PathBuf::from(path))
}

fn image_path_matches_runtime_cache(image_path: &Path, cache_root: &Path) -> bool {
    let img = image_path
        .to_string_lossy()
        .replace('/', "\\")
        .to_ascii_lowercase();
    let root = cache_root
        .to_string_lossy()
        .replace('/', "\\")
        .to_ascii_lowercase();
    let root_prefix = format!("{}\\v-", root.trim_end_matches('\\'));
    if !img.starts_with(&root_prefix) || !img.ends_with("\\poly_music.exe") {
        return false;
    }
    // Ensure exactly one `v-<id>` directory component between `cache_root` and `poly_music.exe`.
    let middle = &img[root_prefix.len()..img.len() - "\\poly_music.exe".len()];
    !middle.is_empty() && !middle.contains('\\')
}

fn find_existing_poly_window() -> *mut c_void {
    let cls = to_wide_null(WINDOW_CLASS_NAME);
    let title = to_wide_null(WINDOW_TITLE);
    let hwnd = unsafe { FindWindowW(cls.as_ptr(), title.as_ptr()) };
    if !hwnd.is_null() {
        return hwnd;
    }
    let prop = to_wide_null(MAIN_WINDOW_PROP);
    let mut candidate = std::ptr::null_mut();
    loop {
        candidate = unsafe {
            FindWindowExW(
                std::ptr::null_mut(),
                candidate,
                cls.as_ptr(),
                std::ptr::null(),
            )
        };
        if candidate.is_null() {
            return std::ptr::null_mut();
        }
        let has_prop = unsafe { !GetPropW(candidate, prop.as_ptr()).is_null() };
        if has_prop {
            return candidate;
        }
    }
}

/// Fast single-instance handoff directly from the lightweight launcher stub:
/// verifies that the target window's owning PID image path actually lives under
/// `runtime_cache_root()\v-*\poly_music.exe` before granting foreground permission.
fn try_focus_existing_instance(cache_root: &Path) -> bool {
    let mutex_name = to_wide_null(SINGLE_INSTANCE_MUTEX_NAME);
    let mutex = unsafe { OpenMutexW(SYNCHRONIZE, 0, mutex_name.as_ptr()) };
    if mutex.is_null() {
        return false;
    }
    unsafe {
        CloseHandle(mutex);
    }
    let hwnd = find_existing_poly_window();
    if hwnd.is_null() {
        return false;
    }
    let mut pid: u32 = 0;
    unsafe {
        GetWindowThreadProcessId(hwnd, &mut pid);
    }
    let Some(image_path) = query_process_image_path(pid) else {
        return false;
    };
    if !image_path_matches_runtime_cache(&image_path, cache_root) {
        return false;
    }
    unsafe {
        AllowSetForegroundWindow(pid);
        if IsWindowVisible(hwnd) == 0 {
            ShowWindow(hwnd, if IsIconic(hwnd) != 0 { SW_RESTORE } else { SW_SHOW });
        } else if IsIconic(hwnd) != 0 {
            ShowWindow(hwnd, SW_RESTORE);
        }
        SetForegroundWindow(hwnd);
        BringWindowToTop(hwnd);
    }
    true
}

fn run() -> Result<(), String> {
    let app_root = app_data_root()?;
    let cache_root = runtime_cache_root()?;

    let has_wait_pid = env::var_os("POLY_WAIT_PID")
        .map(|v| !v.is_empty())
        .unwrap_or(false);
    let has_cli_args = env::args_os().nth(1).is_some();
    if !has_wait_pid && !has_cli_args && try_focus_existing_instance(&cache_root) {
        return Ok(());
    }

    wait_for_previous_process();

    let exe_path = env::current_exe().map_err(|e| format!("current_exe: {e}"))?;

    let mut f = File::open(&exe_path).map_err(|e| format!("open exe: {e}"))?;
    let file_len = f
        .metadata()
        .map_err(|e| format!("metadata: {e}"))?
        .len();
    if file_len < TRAILER_LEN {
        return Err("PolyMusic.exe не содержит встроенных данных приложения.".to_string());
    }

    f.seek(SeekFrom::End(-(TRAILER_LEN as i64)))
        .map_err(|e| format!("seek trailer: {e}"))?;
    let mut trailer = [0u8; 56];
    f.read_exact(&mut trailer)
        .map_err(|e| format!("read trailer: {e}"))?;
    drop(f);

    if &trailer[48..56] != TRAILER_MAGIC {
        return Err("В PolyMusic.exe отсутствует подпись встроенного пакета.".to_string());
    }

    let payload_offset = u64::from_le_bytes(trailer[0..8].try_into().unwrap());
    let payload_len = u64::from_le_bytes(trailer[8..16].try_into().unwrap());
    let sha256: [u8; 32] = trailer[16..48].try_into().unwrap();
    if !trailer_bounds_valid(payload_offset, payload_len, file_len) {
        return Err(
            "Файл PolyMusic.exe скачан не полностью или повреждён. Пожалуйста, скачайте его заново."
                .to_string(),
        );
    }

    let build_id = hex_lower(&sha256[..8]);
    let full_hex = hex_lower(&sha256);
    let target_name = format!("v-{build_id}");
    let target_dir = cache_root.join(&target_name);

    ensure_safe_dir(&app_root)?;
    ensure_safe_dir(&cache_root)?;
    let _ = env::set_current_dir(&cache_root);

    if !is_ready(&target_dir, &full_hex) {
        let lock = ExtractLock::acquire();
        if !lock.locked {
            if !is_ready(&target_dir, &full_hex) {
                return Err(
                    "Другой экземпляр Poly Music сейчас распаковывает обновление. Подождите пару секунд и запустите снова."
                        .to_string(),
                );
            }
        } else if !is_ready(&target_dir, &full_hex) {
            extract_runtime(
                &exe_path,
                payload_offset,
                payload_len,
                &sha256,
                &full_hex,
                &build_id,
                &cache_root,
                &target_dir,
            )?;
        }
    }

    // Launch `poly_music.exe` BEFORE housekeeping so deleting old runtime dirs
    // (~53 MB) and updating `launcher.path` never delay app startup.
    let app_exe = target_dir.join("poly_music.exe");
    if is_reparse_point(&app_exe) {
        return Err("Отклонён запуск poly_music.exe через reparse point.".to_string());
    }
    let mut child = Command::new(&app_exe);
    child
        .current_dir(&target_dir)
        .env_remove("POLY_WAIT_PID")
        .args(env::args_os().skip(1));
    if !is_ephemeral_launcher_path(&exe_path) {
        child.env("POLY_LAUNCHER_EXE", &exe_path);
    }
    child
        .spawn()
        .map_err(|e| format!("Не удалось запустить Poly Music ({}): {e}", app_exe.display()))?;

    cleanup_updater_artifacts(&exe_path);
    persist_stable_launcher_path(&exe_path, &app_root);
    cleanup_old_runtimes(&cache_root, &target_name);

    Ok(())
}

fn main() {
    // Lock down DLL search path to System32 immediately before any UI/Shell/runtime call.
    unsafe {
        let _ = SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);
    }
    if let Err(err) = run() {
        show_error(&err);
        process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn ephemeral_launcher_paths_are_rejected() {
        assert!(is_ephemeral_launcher_path(Path::new("")));
        assert!(is_ephemeral_launcher_path(Path::new(
            r"\\evil-server\share\PolyMusic.exe"
        )));
        assert!(is_ephemeral_launcher_path(Path::new(
            r"\\?\C:\Users\Test\PolyMusic.exe"
        )));
        assert!(is_ephemeral_launcher_path(Path::new(r"relative\PolyMusic.exe")));
        assert!(is_ephemeral_launcher_path(&env::temp_dir().join("PolyMusic.exe")));
        assert!(is_ephemeral_launcher_path(Path::new(
            r"C:\Users\Test\AppData\Local\PolyMusic\runtime\v-1234abcd\poly_music.exe"
        )));
        assert!(is_ephemeral_launcher_path(Path::new(
            r"C:\Users\Test\AppData\Roaming\com.polyhrom\poly_music\ota_update\PolyMusic-update-2185.exe"
        )));
        assert!(is_ephemeral_launcher_path(Path::new(
            r"C:\Users\Test\AppData\Local\Temp\PolyMusic.exe"
        )));
    }

    #[test]
    fn stable_launcher_paths_are_accepted() {
        assert!(!is_ephemeral_launcher_path(Path::new(
            r"C:\Users\Test\Desktop\PolyMusic.exe"
        )));
        assert!(!is_ephemeral_launcher_path(Path::new(
            r"C:\Users\Test\Downloads\PolyMusic-1.5.56+183.exe"
        )));
        assert!(!is_ephemeral_launcher_path(Path::new(
            r"C:\Users\Test\AppData\Local\PolyMusic\PolyMusic.exe"
        )));
    }

    #[test]
    fn trailer_bounds_rejects_u64_overflow() {
        assert!(trailer_bounds_valid(100, 200, 300 + TRAILER_LEN));
        assert!(!trailer_bounds_valid(100, 200, 300 + TRAILER_LEN + 1));
        assert!(!trailer_bounds_valid(u64::MAX, 1, TRAILER_LEN));
        assert!(!trailer_bounds_valid(u64::MAX - TRAILER_LEN + 1, 0, 0));
        assert!(!trailer_bounds_valid(u64::MAX - 10, 0, 45));
    }

    #[test]
    fn image_path_validation_requires_runtime_cache_poly_music_exe() {
        let root = Path::new(r"C:\Users\Test\AppData\Local\PolyMusic\runtime");
        assert!(image_path_matches_runtime_cache(
            Path::new(r"C:\Users\Test\AppData\Local\PolyMusic\runtime\v-abcdef0123456789\poly_music.exe"),
            root
        ));
        assert!(!image_path_matches_runtime_cache(
            Path::new(r"C:\Users\Test\Downloads\spoof.exe"),
            root
        ));
        assert!(!image_path_matches_runtime_cache(
            Path::new(r"C:\Users\Test\AppData\Local\PolyMusic\runtime\v-abc\sub\poly_music.exe"),
            root
        ));
    }

    #[test]
    fn stream_extract_verifies_core_binary_hashes_and_detects_tampering() {
        let tmp_root = env::temp_dir().join(format!("poly_stub_test_{}", process::id()));
        let _ = fs::remove_dir_all(&tmp_root);
        fs::create_dir_all(&tmp_root).unwrap();

        let files: &[(&str, &[u8])] = &[
            ("poly_music.exe", b"MZ_FAKE_APP_BINARY"),
            ("poly_core.dll", b"MZ_FAKE_CORE_DLL"),
            ("flutter_windows.dll", b"MZ_FAKE_FLUTTER_DLL"),
            ("data/flutter_assets/FontManifest.json", b"{}"),
        ];
        let mut raw = Vec::new();
        raw.extend_from_slice(BUNDLE_MAGIC);
        raw.extend_from_slice(&(files.len() as u32).to_le_bytes());
        for (rel, data) in files {
            raw.extend_from_slice(&(rel.len() as u32).to_le_bytes());
            raw.extend_from_slice(rel.as_bytes());
            raw.extend_from_slice(&(data.len() as u64).to_le_bytes());
            raw.extend_from_slice(data);
        }
        let compressed = zstd::stream::encode_all(Cursor::new(&raw), 3).unwrap();
        let full_hex = hex_lower(&Sha256::digest(&compressed));
        let build_id = &full_hex[..16];
        let target_dir = tmp_root.join(format!("v-{build_id}"));

        extract_bundle_stream(
            Cursor::new(&compressed),
            &full_hex,
            build_id,
            &tmp_root,
            &target_dir,
        )
        .expect("stream extraction should succeed");
        assert!(is_ready(&target_dir, &full_hex));

        // Tampering with an extracted core binary MUST invalidate `is_ready()`.
        fs::write(target_dir.join("poly_core.dll"), b"TROJAN_DLL").unwrap();
        assert!(!is_ready(&target_dir, &full_hex));

        let _ = fs::remove_dir_all(&tmp_root);
    }

    #[test]
    fn app_data_root_resolves_via_known_folder_ignoring_temp_fallback() {
        let root = app_data_root().expect("SHGetKnownFolderPath must succeed on Windows");
        assert!(root.ends_with("PolyMusic"));
        assert!(!root.starts_with(env::temp_dir()));
    }
}
