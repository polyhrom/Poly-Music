#include "flutter_window.h"

#include <dwmapi.h>
#include <propkey.h>
#include <propvarutil.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wrl/client.h>

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cstring>
#include <cwctype>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "utils.h"

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef MOD_NOREPEAT
#define MOD_NOREPEAT 0x4000
#endif

namespace {

constexpr UINT kTrayIconId = 1;
constexpr UINT kWmTrayCallback = WM_APP + 100;
constexpr UINT kWmSmtcButton = WM_APP + 101;
constexpr UINT kWmSmtcThumbReady = WM_APP + 102;
constexpr UINT kWmDeferredQuit = WM_APP + 103;
constexpr UINT_PTR kTimerStartupTrimId = 1;
constexpr UINT kStartupTrimDelayMs = 2000;
constexpr UINT_PTR kTimerRestoreRedrawId = 2;
constexpr UINT kRestoreRedrawDelayMs = 120;
constexpr UINT_PTR kTimerMiniTopmostId = 3;
constexpr UINT kMiniTopmostDelayMs = 2500;

constexpr UINT kTrayCmdShow = 1001;
constexpr UINT kTrayCmdPlayPause = 1002;
constexpr UINT kTrayCmdNext = 1003;
constexpr UINT kTrayCmdQuit = 1004;
constexpr UINT kTrayCmdMiniPlayer = 1005;

constexpr int kHotkeyPlayPause = 1;
constexpr int kHotkeyNext = 2;
constexpr int kHotkeyPrev = 3;
constexpr int kHotkeyStop = 4;
constexpr int kHotkeyCtrlAltSpace = 5;
constexpr int kHotkeyCtrlAltRight = 6;
constexpr int kHotkeyCtrlAltLeft = 7;
constexpr int kCustomHotkeyIdBase = 100;
constexpr UINT kAllowedWinModMask =
    MOD_ALT | MOD_CONTROL | MOD_SHIFT | MOD_WIN;

constexpr int kMinWindowWidthLogical = 920;
constexpr int kMinWindowHeightLogical = 600;
constexpr int kMinMiniWidthLogical = 260;
constexpr int kMinMiniHeightLogical = 68;
constexpr size_t kMaxTrayTooltipChars = 127;
constexpr DWORD kMaxDeepLinkCopyDataBytes = 4096;
constexpr size_t kMaxDeepLinkChars = 2048;
constexpr const wchar_t kPolyHiddenToTrayProp[] = L"PolyMusicHiddenToTray";
constexpr const wchar_t kPolyWasMinimizedProp[] = L"PolyMusicWasMinimized";
constexpr const char kPowerNetChannelName[] = "poly.music/power_net";

struct PowerNetState {
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  bool playback_locks_active = false;
};

std::unordered_map<const FlutterWindow*, PowerNetState>& GetPowerNetStates() {
  static std::unordered_map<const FlutterWindow*, PowerNetState> states;
  return states;
}

void ApplyWindowsPlaybackLocks(PowerNetState& state, bool active) {
  state.playback_locks_active = active;
  if (active) {
    ::SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
  } else {
    ::SetThreadExecutionState(ES_CONTINUOUS);
  }
}

void ReleaseWindowsPlaybackLocks(const FlutterWindow* window,
                                 bool erase_channel) {
  auto& states = GetPowerNetStates();
  const auto it = states.find(window);
  if (it == states.end()) {
    return;
  }
  if (it->second.playback_locks_active) {
    it->second.playback_locks_active = false;
    ::SetThreadExecutionState(ES_CONTINUOUS);
  }
  if (erase_channel) {
    if (it->second.channel) {
      it->second.channel->SetMethodCallHandler(nullptr);
      it->second.channel.reset();
    }
    states.erase(it);
  }
}

void NotifyWindowsSystemResume(const FlutterWindow* window,
                               const char* reason) {
  auto& states = GetPowerNetStates();
  const auto it = states.find(window);
  if (it == states.end() || !it->second.channel) {
    return;
  }
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("reason")] =
      flutter::EncodableValue(reason != nullptr ? reason : "system_resume");
  it->second.channel->InvokeMethod(
      "onSystemResume",
      std::make_unique<flutter::EncodableValue>(std::move(payload)));
}

bool IsDeepLinkArg(const std::string& arg) {
  if (arg.empty() || arg.size() > kMaxDeepLinkChars) {
    return false;
  }
  std::string lower;
  lower.reserve(arg.size());
  for (unsigned char c : arg) {
    if (c <= 0x20 || c == 0x7F) {
      return false;
    }
    lower.push_back(
        static_cast<char>((c >= 'A' && c <= 'Z') ? (c - 'A' + 'a') : c));
  }
  return lower.rfind("polymusic://", 0) == 0 ||
         lower.rfind("https://music.polyhrome.online/", 0) == 0;
}

std::wstring NormalizeWinPathLower(std::wstring path) {
  for (wchar_t& ch : path) {
    if (ch == L'/') {
      ch = L'\\';
    } else {
      ch = static_cast<wchar_t>(std::towlower(ch));
    }
  }
  while (!path.empty() &&
         (path.back() == L' ' || path.back() == L'\t' ||
          path.back() == L'\r' || path.back() == L'\n')) {
    path.pop_back();
  }
  return path;
}

// Validates canonical local-drive .exe paths only (e.g. C:\Dir\PolyMusic.exe).
// Rejects UNC (\\... / //...), device paths (\\?\, \\.\), relative paths,
// traversal segments (. / ..), embedded NUL/quotes/control chars, alternate
// data streams (:), non-.exe extensions, and remote network drives.
bool IsSafeLocalExePath(const std::wstring& path) {
  if (path.size() < 8 || path.size() > 32767) {
    return false;
  }
  const wchar_t drive = path[0];
  const bool is_drive =
      (drive >= L'A' && drive <= L'Z') || (drive >= L'a' && drive <= L'z');
  if (!is_drive || path[1] != L':' || path[2] != L'\\') {
    return false;
  }
  if (path.back() == L'\\') {
    return false;
  }
  for (size_t i = 3; i < path.size(); ++i) {
    const wchar_t ch = path[i];
    if (ch < 0x20 || ch == 0x7F || ch == L'/' || ch == L':' || ch == L'*' ||
        ch == L'?' || ch == L'"' || ch == L'<' || ch == L'>' || ch == L'|') {
      return false;
    }
  }
  size_t seg_start = 3;
  while (seg_start < path.size()) {
    size_t seg_end = path.find(L'\\', seg_start);
    if (seg_end == std::wstring::npos) {
      seg_end = path.size();
    }
    const size_t seg_len = seg_end - seg_start;
    if (seg_len == 0) {
      return false;
    }
    if ((seg_len == 1 && path[seg_start] == L'.') ||
        (seg_len == 2 && path[seg_start] == L'.' &&
         path[seg_start + 1] == L'.')) {
      return false;
    }
    if (seg_end == path.size()) {
      break;
    }
    seg_start = seg_end + 1;
  }
  const std::wstring lower = NormalizeWinPathLower(path);
  if (lower.size() < 4 ||
      lower.compare(lower.size() - 4, 4, L".exe") != 0) {
    return false;
  }
  wchar_t root[4] = {drive, L':', L'\\', L'\0'};
  const UINT drive_type = ::GetDriveTypeW(root);
  if (drive_type != DRIVE_FIXED && drive_type != DRIVE_REMOVABLE) {
    return false;
  }
  return true;
}

bool FileExistsW(const std::wstring& path) {
  if (path.empty()) {
    return false;
  }
  const DWORD attrs = ::GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

bool IsEphemeralPolyPath(const std::wstring& path) {
  const std::wstring lower = NormalizeWinPathLower(path);
  if (lower.empty()) {
    return true;
  }
  if (lower.find(L"\\ota_update\\") != std::wstring::npos) {
    return true;
  }
  if (lower.find(L"\\polymusic\\runtime\\v-") != std::wstring::npos) {
    return true;
  }
  if (lower.find(L"\\appdata\\local\\temp\\") != std::wstring::npos) {
    return true;
  }
  constexpr const wchar_t kRuntimeExeSuffix[] = L"\\runtime\\poly_music.exe";
  constexpr size_t kSuffixLen =
      (sizeof(kRuntimeExeSuffix) / sizeof(wchar_t)) - 1;
  if (lower.size() >= kSuffixLen &&
      lower.compare(lower.size() - kSuffixLen, kSuffixLen, kRuntimeExeSuffix) ==
          0) {
    return true;
  }
  return false;
}

bool IsStalePolyShortcutTarget(const std::wstring& target) {
  const std::wstring lower = NormalizeWinPathLower(target);
  if (lower.size() < 4 ||
      lower.compare(lower.size() - 4, 4, L".exe") != 0) {
    return false;
  }
  if (lower.find(L"\\polymusic\\runtime\\v-") != std::wstring::npos &&
      lower.find(L"\\poly_music.exe") != std::wstring::npos) {
    return true;
  }
  if (lower.find(L"\\ota_update\\polymusic-update-") != std::wstring::npos) {
    return true;
  }
  return false;
}

std::wstring GetKnownFolderPathW(REFKNOWNFOLDERID folder_id) {
  PWSTR raw = nullptr;
  std::wstring out;
  if (SUCCEEDED(::SHGetKnownFolderPath(folder_id, 0, nullptr, &raw)) &&
      raw != nullptr) {
    out.assign(raw);
    ::CoTaskMemFree(raw);
  }
  return out;
}

std::wstring GetEnvVarW(const wchar_t* name) {
  const DWORD needed = ::GetEnvironmentVariableW(name, nullptr, 0);
  if (needed == 0 || needed > 32768) {
    return {};
  }
  std::wstring buf(needed, L'\0');
  const DWORD written = ::GetEnvironmentVariableW(name, buf.data(), needed);
  if (written == 0 || written >= needed) {
    return {};
  }
  buf.resize(written);
  while (!buf.empty() &&
         (buf.back() == L' ' || buf.back() == L'\t' ||
          buf.back() == L'\r' || buf.back() == L'\n')) {
    buf.pop_back();
  }
  return buf;
}

std::wstring GetCurrentModulePathW() {
  std::wstring buf(1024, L'\0');
  for (;;) {
    const DWORD len =
        ::GetModuleFileNameW(nullptr, buf.data(), static_cast<DWORD>(buf.size()));
    if (len == 0) {
      return {};
    }
    if (len < buf.size() - 1) {
      buf.resize(len);
      return buf;
    }
    if (buf.size() >= 32768) {
      return {};
    }
    buf.resize(buf.size() * 2);
  }
}

std::wstring ReadSmallUtf8FileAsWide(const std::wstring& path) {
  HANDLE h = ::CreateFileW(path.c_str(), GENERIC_READ,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h == INVALID_HANDLE_VALUE) {
    return {};
  }
  char raw[4096] = {};
  DWORD bytes_read = 0;
  const BOOL ok = ::ReadFile(h, raw, sizeof(raw) - 1, &bytes_read, nullptr);
  ::CloseHandle(h);
  if (ok == FALSE || bytes_read == 0) {
    return {};
  }
  std::string utf8(raw, bytes_read);
  if (utf8.find('\0') != std::string::npos) {
    return {};
  }
  while (!utf8.empty() &&
         (utf8.back() == ' ' || utf8.back() == '\t' ||
          utf8.back() == '\r' || utf8.back() == '\n')) {
    utf8.pop_back();
  }
  size_t start = 0;
  while (start < utf8.size() && (utf8[start] == ' ' || utf8[start] == '\t')) {
    ++start;
  }
  if (start > 0) {
    utf8.erase(0, start);
  }
  return Utf16FromUtf8(utf8);
}

bool GetProcessUserSidBytes(HANDLE process_handle, std::vector<BYTE>& out_sid) {
  out_sid.clear();
  HANDLE token = nullptr;
  if (::OpenProcessToken(process_handle, TOKEN_QUERY, &token) == FALSE ||
      token == nullptr) {
    return false;
  }
  DWORD needed = 0;
  ::GetTokenInformation(token, TokenUser, nullptr, 0, &needed);
  if (needed == 0 || needed > 4096) {
    ::CloseHandle(token);
    return false;
  }
  std::vector<BYTE> buf(needed);
  const BOOL ok =
      ::GetTokenInformation(token, TokenUser, buf.data(), needed, &needed);
  ::CloseHandle(token);
  if (ok == FALSE) {
    return false;
  }
  const auto* user = reinterpret_cast<const TOKEN_USER*>(buf.data());
  if (user == nullptr || user->User.Sid == nullptr ||
      ::IsValidSid(user->User.Sid) == FALSE) {
    return false;
  }
  const DWORD sid_len = ::GetLengthSid(user->User.Sid);
  if (sid_len == 0 || sid_len > 1024) {
    return false;
  }
  out_sid.resize(sid_len);
  std::memcpy(out_sid.data(), user->User.Sid, sid_len);
  return true;
}

std::wstring QueryProcessImagePathW(HANDLE process_handle) {
  std::wstring buf(1024, L'\0');
  for (;;) {
    DWORD len = static_cast<DWORD>(buf.size());
    if (::QueryFullProcessImageNameW(process_handle, 0, buf.data(), &len) !=
        FALSE) {
      buf.resize(len);
      return buf;
    }
    if (::GetLastError() != ERROR_INSUFFICIENT_BUFFER || buf.size() >= 32768) {
      return {};
    }
    buf.resize(buf.size() * 2);
  }
}

std::wstring ResolveStableLauncherExePath(
    const std::wstring& explicit_launcher = {}) {
  if (IsSafeLocalExePath(explicit_launcher) &&
      !IsEphemeralPolyPath(explicit_launcher) &&
      FileExistsW(explicit_launcher)) {
    return explicit_launcher;
  }
  const std::wstring env_launcher = GetEnvVarW(L"POLY_LAUNCHER_EXE");
  if (IsSafeLocalExePath(env_launcher) && !IsEphemeralPolyPath(env_launcher) &&
      FileExistsW(env_launcher)) {
    return env_launcher;
  }
  const std::wstring local_app_data = GetKnownFolderPathW(FOLDERID_LocalAppData);
  if (!local_app_data.empty()) {
    const std::wstring marker_path =
        local_app_data + L"\\PolyMusic\\launcher.path";
    const std::wstring persisted = ReadSmallUtf8FileAsWide(marker_path);
    if (IsSafeLocalExePath(persisted) && !IsEphemeralPolyPath(persisted) &&
        FileExistsW(persisted)) {
      return persisted;
    }
    const std::wstring canonical =
        local_app_data + L"\\PolyMusic\\PolyMusic.exe";
    if (IsSafeLocalExePath(canonical) && FileExistsW(canonical)) {
      return canonical;
    }
  }
  if (IsSafeLocalExePath(env_launcher) && FileExistsW(env_launcher)) {
    return env_launcher;
  }
  const std::wstring self_exe = GetCurrentModulePathW();
  return IsSafeLocalExePath(self_exe) ? self_exe : std::wstring();
}

std::wstring ParentDirectoryW(const std::wstring& path) {
  const size_t pos = path.find_last_of(L"\\/");
  return pos == std::wstring::npos ? std::wstring() : path.substr(0, pos);
}

class ScopedRegKey {
 public:
  ScopedRegKey() = default;
  ~ScopedRegKey() {
    if (key_ != nullptr) {
      ::RegCloseKey(key_);
    }
  }

  ScopedRegKey(const ScopedRegKey&) = delete;
  ScopedRegKey& operator=(const ScopedRegKey&) = delete;

  HKEY* Put() noexcept {
    if (key_ != nullptr) {
      ::RegCloseKey(key_);
      key_ = nullptr;
    }
    return &key_;
  }

  HKEY Get() const noexcept { return key_; }

 private:
  HKEY key_ = nullptr;
};

void SetRegStringValue(HKEY key,
                       const wchar_t* name,
                       const std::wstring& value) {
  if (key == nullptr || name == nullptr) {
    return;
  }
  const DWORD cb_data =
      static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t));
  ::RegSetValueExW(key, name, 0, REG_SZ,
                   reinterpret_cast<const BYTE*>(value.c_str()), cb_data);
}

// Registers the per-user AppUserModelId identity so Windows 11 Quick Settings
// SMTC resolves "Poly Music" and its icon instead of "Неизвестное приложение"
// for portable single-exe launches without requiring MSIX or admin privileges.
void RegisterAppUserModelIdIdentity() {
  const std::wstring subkey =
      std::wstring(L"Software\\Classes\\AppUserModelId\\") +
      kPolyAppUserModelId;
  ScopedRegKey reg_key;
  DWORD disposition = 0;
  const LSTATUS status = ::RegCreateKeyExW(
      HKEY_CURRENT_USER, subkey.c_str(), 0, nullptr, REG_OPTION_NON_VOLATILE,
      KEY_SET_VALUE, nullptr, reg_key.Put(), &disposition);
  if (status != ERROR_SUCCESS || reg_key.Get() == nullptr) {
    return;
  }

  SetRegStringValue(reg_key.Get(), L"DisplayName", kPolyWindowTitle);
  SetRegStringValue(reg_key.Get(), L"IconBackgroundColor", L"0");

  const std::wstring module_path = GetCurrentModulePathW();
  const std::wstring exe_dir = ParentDirectoryW(module_path);
  std::wstring icon_uri;
  if (!exe_dir.empty()) {
    const std::wstring asset_icon =
        exe_dir + L"\\data\\flutter_assets\\assets\\icons\\poly_app_icon.png";
    if (FileExistsW(asset_icon)) {
      icon_uri = asset_icon;
    } else {
      icon_uri = exe_dir + L"\\poly_music.exe";
    }
  } else if (!module_path.empty()) {
    icon_uri = module_path;
  }
  if (!icon_uri.empty()) {
    SetRegStringValue(reg_key.Get(), L"IconUri", icon_uri);
  }
}

void SetPropStoreString(IPropertyStore* store,
                        REFPROPERTYKEY key,
                        const std::wstring& value) {
  if (store == nullptr) {
    return;
  }
  PROPVARIANT pv;
  PropVariantInit(&pv);
  if (SUCCEEDED(::InitPropVariantFromString(value.c_str(), &pv))) {
    store->SetValue(key, pv);
    ::PropVariantClear(&pv);
  }
}

void ClearPropStoreKey(IPropertyStore* store, REFPROPERTYKEY key) {
  if (store == nullptr) {
    return;
  }
  PROPVARIANT pv;
  PropVariantInit(&pv);
  store->SetValue(key, pv);
  ::PropVariantClear(&pv);
}

bool AsciiLowerEq(unsigned char byte, char lower_target) noexcept {
  if (byte >= 'A' && byte <= 'Z') {
    byte = static_cast<unsigned char>(byte - 'A' + 'a');
  }
  return byte == static_cast<unsigned char>(lower_target);
}

// Fast binary pre-filter for `.lnk` files before invoking COM `IShellLinkW`
// (`IPersistFile::Load`). Every shortcut targeting `PolyMusic.exe`,
// `poly_music.exe`, or `polymusic-update-*.exe` embeds "poly" in ANSI or
// UTF-16LE inside its LinkTargetIDList / LinkInfo / StringData / EnvBlock.
// Skipping unrelated `.lnk` files cuts the shortcut scan from ~500 ms to <5 ms.
bool ShortcutFileMentionsPoly(const std::wstring& lnk_path,
                              const std::wstring& file_name) {
  const std::wstring lower_name = NormalizeWinPathLower(file_name);
  if (lower_name.find(L"poly") != std::wstring::npos) {
    return true;
  }
  HANDLE h = ::CreateFileW(
      lnk_path.c_str(), GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN,
      nullptr);
  if (h == INVALID_HANDLE_VALUE) {
    return false;
  }
  LARGE_INTEGER size{};
  if (::GetFileSizeEx(h, &size) == FALSE || size.QuadPart <= 0) {
    ::CloseHandle(h);
    return false;
  }
  constexpr LONGLONG kMaxFastScanBytes = 32768;
  if (size.QuadPart > kMaxFastScanBytes) {
    ::CloseHandle(h);
    return true;  // Unusually large .lnk: fall back to full COM inspection.
  }
  std::vector<unsigned char> buf(static_cast<size_t>(size.QuadPart));
  DWORD bytes_read = 0;
  const BOOL ok = ::ReadFile(h, buf.data(), static_cast<DWORD>(buf.size()),
                             &bytes_read, nullptr);
  ::CloseHandle(h);
  if (ok == FALSE || bytes_read < 4) {
    return false;
  }
  const size_t n = static_cast<size_t>(bytes_read);
  for (size_t i = 0; i + 4 <= n; ++i) {
    if (AsciiLowerEq(buf[i], 'p') && AsciiLowerEq(buf[i + 1], 'o') &&
        AsciiLowerEq(buf[i + 2], 'l') && AsciiLowerEq(buf[i + 3], 'y')) {
      return true;
    }
    if (i + 8 <= n && AsciiLowerEq(buf[i], 'p') && buf[i + 1] == 0 &&
        AsciiLowerEq(buf[i + 2], 'o') && buf[i + 3] == 0 &&
        AsciiLowerEq(buf[i + 4], 'l') && buf[i + 5] == 0 &&
        AsciiLowerEq(buf[i + 6], 'y') && buf[i + 7] == 0) {
      return true;
    }
  }
  return false;
}

class ScopedComApartment {
 public:
  ScopedComApartment() {
    const HRESULT hr = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    initialized_ = SUCCEEDED(hr);
  }
  ~ScopedComApartment() {
    if (initialized_) {
      ::CoUninitialize();
    }
  }
  ScopedComApartment(const ScopedComApartment&) = delete;
  ScopedComApartment& operator=(const ScopedComApartment&) = delete;

 private:
  bool initialized_ = false;
};

void RepairShortcutFileIfNeeded(const std::wstring& lnk_path,
                                const std::wstring& stable_exe,
                                const std::wstring& stable_dir,
                                const std::wstring& stable_exe_lower) {
  Microsoft::WRL::ComPtr<IShellLinkW> shell_link;
  if (FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&shell_link)))) {
    return;
  }
  Microsoft::WRL::ComPtr<IPersistFile> persist_file;
  if (FAILED(shell_link.As(&persist_file))) {
    return;
  }
  // Probe read-only first so unrelated shortcuts are never modified or locked.
  if (FAILED(persist_file->Load(lnk_path.c_str(), STGM_READ))) {
    return;
  }
  wchar_t raw_target[1024] = {};
  if (FAILED(shell_link->GetPath(raw_target,
                                 static_cast<int>(sizeof(raw_target) /
                                                  sizeof(raw_target[0])),
                                 nullptr, SLGP_RAWPATH))) {
    return;
  }
  const std::wstring target(raw_target);
  const bool stale = IsStalePolyShortcutTarget(target);
  const bool matches_stable =
      !target.empty() && NormalizeWinPathLower(target) == stable_exe_lower;
  if (!stale && !matches_stable) {
    return;
  }

  bool needs_aumid = true;
  Microsoft::WRL::ComPtr<IPropertyStore> ro_props;
  if (SUCCEEDED(shell_link.As(&ro_props))) {
    PROPVARIANT cur;
    PropVariantInit(&cur);
    if (SUCCEEDED(ro_props->GetValue(PKEY_AppUserModel_ID, &cur))) {
      if (cur.vt == VT_LPWSTR && cur.pwszVal != nullptr &&
          std::wstring(cur.pwszVal) == kPolyAppUserModelId) {
        needs_aumid = false;
      }
      ::PropVariantClear(&cur);
    }
  }
  if (!stale && !needs_aumid) {
    return;
  }

  Microsoft::WRL::ComPtr<IShellLinkW> rw_link;
  if (FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&rw_link)))) {
    return;
  }
  Microsoft::WRL::ComPtr<IPersistFile> rw_persist;
  if (FAILED(rw_link.As(&rw_persist)) ||
      FAILED(rw_persist->Load(lnk_path.c_str(), STGM_READWRITE))) {
    return;
  }
  if (stale) {
    rw_link->SetPath(stable_exe.c_str());
    if (!stable_dir.empty()) {
      rw_link->SetWorkingDirectory(stable_dir.c_str());
    }
    rw_link->SetIconLocation(stable_exe.c_str(), 0);
  }
  Microsoft::WRL::ComPtr<IPropertyStore> rw_props;
  if (SUCCEEDED(rw_link.As(&rw_props))) {
    SetPropStoreString(rw_props.Get(), PKEY_AppUserModel_ID,
                       kPolyAppUserModelId);
    rw_props->Commit();
  }
  if (SUCCEEDED(rw_persist->Save(lnk_path.c_str(), TRUE))) {
    ::SHChangeNotify(SHCNE_UPDATEITEM, SHCNF_PATHW | SHCNF_FLUSHNOWAIT,
                     lnk_path.c_str(), nullptr);
  }
}

// Windows 11 Quick Settings SMTC resolves explicit AppUserModelIDs via
// shell:AppsFolder, which requires a per-user Start Menu shortcut stamped with
// PKEY_AppUserModel_ID (HKCU\Software\Classes\AppUserModelId alone is only
// read by Toast notifications). Ensure "Poly Music.lnk" exists in
// FOLDERID_Programs so SMTC displays "Poly Music" + icon instead of
// "Неизвестное приложение".
void EnsureStartMenuAumidShortcut(const std::wstring& programs_dir,
                                  const std::wstring& stable_exe,
                                  const std::wstring& stable_dir) {
  if (programs_dir.empty() || stable_exe.empty()) {
    return;
  }
  const std::wstring lnk_path = programs_dir + L"\\Poly Music.lnk";
  if (FileExistsW(lnk_path)) {
    return;
  }
  Microsoft::WRL::ComPtr<IShellLinkW> shell_link;
  if (FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&shell_link)))) {
    return;
  }
  shell_link->SetPath(stable_exe.c_str());
  if (!stable_dir.empty()) {
    shell_link->SetWorkingDirectory(stable_dir.c_str());
  }
  shell_link->SetDescription(kPolyWindowTitle);
  shell_link->SetIconLocation(stable_exe.c_str(), 0);

  Microsoft::WRL::ComPtr<IPropertyStore> props;
  if (SUCCEEDED(shell_link.As(&props))) {
    SetPropStoreString(props.Get(), PKEY_AppUserModel_ID, kPolyAppUserModelId);
    SetPropStoreString(props.Get(),
                       PKEY_AppUserModel_RelaunchDisplayNameResource,
                       kPolyWindowTitle);
    props->Commit();
  }

  Microsoft::WRL::ComPtr<IPersistFile> persist;
  if (SUCCEEDED(shell_link.As(&persist)) &&
      SUCCEEDED(persist->Save(lnk_path.c_str(), TRUE))) {
    ::SHChangeNotify(SHCNE_CREATE, SHCNF_PATHW | SHCNF_FLUSHNOWAIT,
                     lnk_path.c_str(), nullptr);
  }
}

void RepairShortcutsInDirectory(const std::wstring& dir,
                                const std::wstring& stable_exe,
                                const std::wstring& stable_dir,
                                const std::wstring& stable_exe_lower,
                                bool recurse_one_level) {
  if (dir.empty()) {
    return;
  }
  WIN32_FIND_DATAW fd{};
  HANDLE find = ::FindFirstFileW((dir + L"\\*").c_str(), &fd);
  if (find == INVALID_HANDLE_VALUE) {
    return;
  }
  do {
    const std::wstring name(fd.cFileName);
    if (name == L"." || name == L"..") {
      continue;
    }
    const std::wstring full = dir + L"\\" + name;
    if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      if (recurse_one_level) {
        RepairShortcutsInDirectory(full, stable_exe, stable_dir,
                                   stable_exe_lower, false);
      }
      continue;
    }
    if (name.size() >= 4) {
      const std::wstring ext = NormalizeWinPathLower(name.substr(name.size() - 4));
      if (ext == L".lnk" && ShortcutFileMentionsPoly(full, name)) {
        RepairShortcutFileIfNeeded(full, stable_exe, stable_dir,
                                   stable_exe_lower);
      }
    }
  } while (::FindNextFileW(find, &fd) != FALSE);
  ::FindClose(find);
}

void RepairStalePolyShortcuts(const std::wstring& stable_exe) {
  if (!IsSafeLocalExePath(stable_exe) || IsEphemeralPolyPath(stable_exe) ||
      !FileExistsW(stable_exe)) {
    return;
  }
  const std::wstring stable_dir = ParentDirectoryW(stable_exe);
  const std::wstring stable_exe_lower = NormalizeWinPathLower(stable_exe);

  const std::wstring roaming = GetKnownFolderPathW(FOLDERID_RoamingAppData);
  if (!roaming.empty()) {
    RepairShortcutsInDirectory(
        roaming + L"\\Microsoft\\Internet Explorer\\Quick Launch\\User Pinned\\TaskBar",
        stable_exe, stable_dir, stable_exe_lower, false);
  }
  const std::wstring programs = GetKnownFolderPathW(FOLDERID_Programs);
  if (!programs.empty()) {
    RepairShortcutsInDirectory(programs, stable_exe, stable_dir,
                               stable_exe_lower, true);
    EnsureStartMenuAumidShortcut(programs, stable_exe, stable_dir);
  }
  const std::wstring desktop = GetKnownFolderPathW(FOLDERID_Desktop);
  if (!desktop.empty()) {
    RepairShortcutsInDirectory(desktop, stable_exe, stable_dir,
                               stable_exe_lower, false);
  }
}

// Forces Flutter's ANGLE/Skia child surface to resync bounds and present a fresh
// frame after Alt-Tab, unminimize, display-mode, or DWM transitions (Ticket #26).
void SyncAndRedrawFlutterView(HWND host_hwnd,
                              flutter::FlutterViewController* controller,
                              bool schedule_followup) {
  if (host_hwnd == nullptr || controller == nullptr ||
      ::IsWindowVisible(host_hwnd) == FALSE ||
      ::IsIconic(host_hwnd) != FALSE) {
    return;
  }
  RECT client{};
  if (::GetClientRect(host_hwnd, &client) && client.right > client.left &&
      client.bottom > client.top && controller->view() != nullptr) {
    HWND child = controller->view()->GetNativeWindow();
    if (child != nullptr) {
      RECT child_rect{};
      const int w = client.right - client.left;
      const int h = client.bottom - client.top;
      const bool size_mismatch =
          !::GetClientRect(child, &child_rect) ||
          (child_rect.right - child_rect.left) != w ||
          (child_rect.bottom - child_rect.top) != h;
      if (size_mismatch) {
        ::SetWindowPos(child, nullptr, client.left, client.top, w, h,
                       SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
      }
      ::RedrawWindow(child, nullptr, nullptr,
                     RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN);
    }
  }
  controller->ForceRedraw();
  if (schedule_followup) {
    ::SetTimer(host_hwnd, kTimerRestoreRedrawId, kRestoreRedrawDelayMs,
               nullptr);
  }
}

std::unique_ptr<flutter::EncodableValue> MakeWindowStatePayload(
    bool maximized, bool minimized, bool focused, bool visible) {
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("maximized")] =
      flutter::EncodableValue(maximized);
  payload[flutter::EncodableValue("minimized")] =
      flutter::EncodableValue(minimized);
  payload[flutter::EncodableValue("focused")] =
      flutter::EncodableValue(focused);
  payload[flutter::EncodableValue("visible")] =
      flutter::EncodableValue(visible);
  return std::make_unique<flutter::EncodableValue>(std::move(payload));
}

std::optional<bool> GetBoolArg(const flutter::EncodableValue* args,
                               const char* key) {
  if (args == nullptr) {
    return std::nullopt;
  }
  if (const auto* b = std::get_if<bool>(args)) {
    return *b;
  }
  if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {
    const auto it = map->find(flutter::EncodableValue(key));
    if (it != map->end()) {
      if (const auto* b = std::get_if<bool>(&it->second)) {
        return *b;
      }
    }
  }
  return std::nullopt;
}

std::string GetStringArg(const flutter::EncodableValue* args,
                         const char* key) {
  if (args == nullptr) {
    return std::string();
  }
  if (const auto* s = std::get_if<std::string>(args)) {
    return *s;
  }
  if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {
    const auto it = map->find(flutter::EncodableValue(key));
    if (it != map->end()) {
      if (const auto* s = std::get_if<std::string>(&it->second)) {
        return *s;
      }
    }
  }
  return std::string();
}

std::optional<double> GetDoubleArg(const flutter::EncodableValue* args,
                                   const char* key) {
  if (args == nullptr) {
    return std::nullopt;
  }
  if (const auto* d = std::get_if<double>(args)) {
    return *d;
  }
  if (const auto* v32 = std::get_if<int32_t>(args)) {
    return static_cast<double>(*v32);
  }
  if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {
    const auto it = map->find(flutter::EncodableValue(key));
    if (it != map->end()) {
      if (const auto* d = std::get_if<double>(&it->second)) {
        return *d;
      }
      if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
        return static_cast<double>(*v32);
      }
      if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
        return static_cast<double>(*v64);
      }
    }
  }
  return std::nullopt;
}

std::optional<int> GetIntArg(const flutter::EncodableValue* args,
                             const char* key) {
  if (args == nullptr) {
    return std::nullopt;
  }
  if (const auto* v32 = std::get_if<int32_t>(args)) {
    return *v32;
  }
  if (const auto* v64 = std::get_if<int64_t>(args)) {
    return static_cast<int>(*v64);
  }
  if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {
    const auto it = map->find(flutter::EncodableValue(key));
    if (it != map->end()) {
      if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
        return *v32;
      }
      if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
        return static_cast<int>(*v64);
      }
    }
  }
  return std::nullopt;
}

std::wstring TruncateTooltip(const std::wstring& input) {
  if (input.size() <= kMaxTrayTooltipChars) {
    return input;
  }
  // Reserve 3 chars for "..." and avoid splitting a UTF-16 surrogate pair.
  size_t keep = kMaxTrayTooltipChars - 3;
  if (keep > 0) {
    const wchar_t last = input[keep - 1];
    if (last >= 0xD800 && last <= 0xDBFF) {
      --keep;
    }
  }
  return input.substr(0, keep) + L"...";
}

void CopyWStringToBuffer(const std::wstring& src, wchar_t* dst, size_t dst_cap) {
  if (dst == nullptr || dst_cap == 0) {
    return;
  }
  const size_t copy_len = std::min(src.size(), dst_cap - 1);
  for (size_t i = 0; i < copy_len; ++i) {
    dst[i] = src[i];
  }
  dst[copy_len] = L'\0';
}

void ApplyDarkTitlebar(HWND hwnd) {
  if (hwnd == nullptr) {
    return;
  }
  BOOL dark = TRUE;
  if (FAILED(::DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark,
                                     sizeof(dark)))) {
    ::DwmSetWindowAttribute(hwnd, 19, &dark, sizeof(dark));
  }
}

bool IsWindowOrChildForeground(HWND hwnd) noexcept {
  if (hwnd == nullptr) {
    return false;
  }
  const HWND fg = ::GetForegroundWindow();
  return fg != nullptr && (fg == hwnd || ::IsChild(hwnd, fg) != FALSE);
}

void CenterWindowInWorkArea(HWND hwnd) {
  if (hwnd == nullptr) {
    return;
  }
  HMONITOR monitor = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi{};
  mi.cbSize = sizeof(MONITORINFO);
  if (!::GetMonitorInfoW(monitor, &mi)) {
    return;
  }
  RECT win_rect{};
  if (!::GetWindowRect(hwnd, &win_rect)) {
    return;
  }
  const int win_w = win_rect.right - win_rect.left;
  const int win_h = win_rect.bottom - win_rect.top;
  const int work_w = mi.rcWork.right - mi.rcWork.left;
  const int work_h = mi.rcWork.bottom - mi.rcWork.top;
  const int x = mi.rcWork.left + std::max(0, (work_w - win_w) / 2);
  const int y = mi.rcWork.top + std::max(0, (work_h - win_h) / 2);
  ::SetWindowPos(hwnd, nullptr, x, y, 0, 0,
                 SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  ReleaseWindowsPlaybackLocks(this, true);
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  HWND hwnd = GetHandle();
  ::SetPropW(hwnd, kPolyMainWindowProp, reinterpret_cast<HANDLE>(1));
  resolved_stable_exe_ = ApplyTaskbarWindowProperties(hwnd);
  ApplyDarkTitlebar(hwnd);
  DWORD corner_pref = 2;  // DWMWCP_ROUND on Windows 11.
  const HRESULT hr_round =
      ::DwmSetWindowAttribute(hwnd, 33, &corner_pref, sizeof(corner_pref));
  if (FAILED(hr_round)) {
    MARGINS margins = {0, 0, 1, 0};
    ::DwmExtendFrameIntoClientArea(hwnd, &margins);
  }
  ::SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                     SWP_FRAMECHANGED);
  CenterWindowInWorkArea(hwnd);
  taskbar_created_msg_ = ::RegisterWindowMessageW(L"TaskbarCreated");

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetupMethodChannel();
  win_smtc_.Init(hwnd, kWmSmtcButton, kWmSmtcThumbReady);
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    this->Show();
    if (HWND frame_hwnd = this->GetHandle()) {
      ::SetForegroundWindow(frame_hwnd);
      ::SetTimer(frame_hwnd, kTimerStartupTrimId, kStartupTrimDelayMs, nullptr);
      window_focused_ =
          IsWindowOrChildForeground(frame_hwnd) &&
          (::IsIconic(frame_hwnd) == FALSE);
      this->EmitWindowStateChanged(::IsZoomed(frame_hwnd) != FALSE,
                                   ::IsIconic(frame_hwnd) != FALSE,
                                   window_focused_);
    }
    if (!startup_shell_sync_scheduled_) {
      startup_shell_sync_scheduled_ = true;
      this->ScheduleBackgroundShellSync(resolved_stable_exe_);
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  tray_initialized_ = false;
  ReleaseWindowsPlaybackLocks(this, true);
  win_smtc_.Shutdown();
  UnregisterMediaHotkeys();
  RemoveTrayIcon();

  if (HWND hwnd = GetHandle()) {
    ClearTaskbarWindowProperties(hwnd);
    ::KillTimer(hwnd, kTimerStartupTrimId);
    ::KillTimer(hwnd, kTimerRestoreRedrawId);
    ::RemovePropW(hwnd, kPolyMainWindowProp);
    ::RemovePropW(hwnd, kPolyHiddenToTrayProp);
    ::RemovePropW(hwnd, kPolyWasMinimizedProp);
  }

  if (windows_channel_) {
    windows_channel_->SetMethodCallHandler(nullptr);
    windows_channel_.reset();
  }

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::SetupMethodChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) {
    return;
  }
  windows_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "poly/windows",
          &flutter::StandardMethodCodec::GetInstance());
  windows_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HandleMethodCall(call, std::move(result));
      });

  auto& power_state = GetPowerNetStates()[this];
  if (power_state.channel) {
    power_state.channel->SetMethodCallHandler(nullptr);
  }
  power_state.channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kPowerNetChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  power_state.channel->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setPlaybackLocks") {
          const bool active =
              GetBoolArg(call.arguments(), "active").value_or(false);
          auto& states = GetPowerNetStates();
          const auto it = states.find(this);
          if (it != states.end()) {
            ApplyWindowsPlaybackLocks(it->second, active);
          } else {
            ::SetThreadExecutionState(
                active ? (ES_CONTINUOUS | ES_SYSTEM_REQUIRED) : ES_CONTINUOUS);
          }
          result->Success(flutter::EncodableValue(true));
          return;
        }
        result->NotImplemented();
      });
}

void FlutterWindow::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const flutter::EncodableValue* args = call.arguments();

  if (method == "initTray") {
    std::string tooltip_utf8 = GetStringArg(args, "tooltip");
    std::wstring tooltip =
        tooltip_utf8.empty() ? std::wstring(kPolyWindowTitle)
                             : Utf16FromUtf8(tooltip_utf8);
    if (tooltip.empty()) {
      tooltip = kPolyWindowTitle;
    }
    tray_initialized_ = true;
    InitTray(tooltip);
    result->Success();
    if (!pending_deep_link_.empty()) {
      std::string link = std::move(pending_deep_link_);
      pending_deep_link_.clear();
      InvokeChannelMethod("onDeepLink",
                          std::make_unique<flutter::EncodableValue>(link));
    }
    return;
  }

  if (method == "setCloseToTray") {
    const std::optional<bool> enabled = GetBoolArg(args, "enabled");
    if (!enabled.has_value()) {
      result->Error("invalid_args", "Expected boolean 'enabled'");
      return;
    }
    close_to_tray_ = *enabled;
    if (*enabled) {
      close_to_mini_player_ = false;
    }
    result->Success();
    return;
  }

  if (method == "setCloseAction") {
    const std::string action = GetStringArg(args, "action");
    if (action == "miniPlayer") {
      close_to_mini_player_ = true;
      close_to_tray_ = true;
    } else if (action == "tray") {
      close_to_mini_player_ = false;
      close_to_tray_ = true;
    } else if (action == "quit") {
      close_to_mini_player_ = false;
      close_to_tray_ = false;
    } else {
      result->Error("invalid_args", "Expected action: tray|miniPlayer|quit");
      return;
    }
    result->Success();
    return;
  }

  if (method == "setMiniPlayerMode") {
    const bool enabled = GetBoolArg(args, "enabled").value_or(false);
    const bool always_on_top = GetBoolArg(args, "alwaysOnTop").value_or(true);
    const bool click_through = GetBoolArg(args, "clickThrough").value_or(false);
    const double opacity = GetDoubleArg(args, "opacity").value_or(1.0);
    const int width = GetIntArg(args, "width").value_or(360);
    const int height = GetIntArg(args, "height").value_or(104);
    ApplyMiniPlayerMode(enabled, always_on_top, click_through, opacity, width,
                        height);
    result->Success();
    return;
  }

  if (method == "showWindow" || method == "showMainWindow") {
    ShowAndFocusWindow();
    result->Success();
    return;
  }

  if (method == "hideToTray") {
    HideToTray();
    result->Success();
    return;
  }

  if (method == "quitApp") {
    quitting_ = true;
    result->Success();
    // Defer DestroyWindow off Flutter's synchronous MethodChannel dispatch
    // stack so flutter_controller_ is never destroyed re-entrantly (fixes
    // 0xc0000409 ucrtbase!abort fast-fail crashes on OTA relaunch / quit).
    if (HWND hwnd = GetHandle()) {
      ::PostMessageW(hwnd, kWmDeferredQuit, 0, 0);
    } else {
      ::PostQuitMessage(0);
    }
    return;
  }

  if (method == "updateTrayState") {
    const std::string title = GetStringArg(args, "title");
    const std::string artist = GetStringArg(args, "artist");
    std::wstring display = kPolyWindowTitle;
    if (!title.empty()) {
      const std::wstring w_title = Utf16FromUtf8(title);
      const std::wstring w_artist = Utf16FromUtf8(artist);
      if (!w_artist.empty()) {
        // "Poly Music — artist - title"
        display = std::wstring(kPolyWindowTitle) + L" \u2014 " + w_artist +
                  L" - " + w_title;
      } else {
        display = std::wstring(kPolyWindowTitle) + L" \u2014 " + w_title;
      }
    }
    if (HWND hwnd = GetHandle()) {
      ::SetWindowTextW(hwnd, display.c_str());
    }
    UpdateTrayTooltip(display);
    result->Success();
    return;
  }

  if (method == "registerHotkeys") {
    const std::optional<bool> enabled = GetBoolArg(args, "enabled");
    if (!enabled.has_value()) {
      result->Error("invalid_args", "Expected boolean 'enabled'");
      return;
    }
    std::vector<CustomHotkeySpec> custom_bindings;
    bool has_custom_list = false;
    if (args != nullptr) {
      if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {
        const auto it = map->find(flutter::EncodableValue("bindings"));
        if (it != map->end()) {
          if (const auto* list =
                  std::get_if<flutter::EncodableList>(&it->second)) {
            has_custom_list = true;
            for (const auto& entry : *list) {
              const auto* item = std::get_if<flutter::EncodableMap>(&entry);
              if (item == nullptr) {
                continue;
              }
              const std::string action = GetStringArg(&entry, "action");
              const std::optional<int> vk = GetIntArg(&entry, "vk");
              const std::optional<int> mods = GetIntArg(&entry, "modifiers");
              if (action.empty() || !vk.has_value() || *vk <= 0 ||
                  *vk > 0xFE) {
                continue;
              }
              CustomHotkeySpec spec;
              spec.action = action;
              spec.vk = static_cast<UINT>(*vk);
              spec.modifiers =
                  static_cast<UINT>(mods.value_or(0)) & kAllowedWinModMask;
              custom_bindings.push_back(std::move(spec));
            }
          }
        }
      }
    }
    flutter::EncodableMap status = RegisterMediaHotkeys(
        *enabled, has_custom_list ? &custom_bindings : nullptr);
    result->Success(flutter::EncodableValue(std::move(status)));
    return;
  }

  if (method == "updateSmtcMetadata") {
    const std::wstring title = Utf16FromUtf8(GetStringArg(args, "title"));
    const std::wstring artist = Utf16FromUtf8(GetStringArg(args, "artist"));
    const std::wstring album = Utf16FromUtf8(GetStringArg(args, "album"));
    const std::wstring artwork_url =
        Utf16FromUtf8(GetStringArg(args, "artworkUrl"));
    const std::wstring artwork_path =
        Utf16FromUtf8(GetStringArg(args, "artworkPath"));
    win_smtc_.UpdateMetadata(title, artist, album, artwork_url, artwork_path);
    result->Success();
    return;
  }

  if (method == "updateSmtcPlaybackState") {
    const bool playing = GetBoolArg(args, "playing").value_or(false);
    const bool stopped = GetBoolArg(args, "stopped").value_or(false);
    win_smtc_.UpdatePlaybackState(playing, stopped);
    result->Success();
    return;
  }

  if (method == "startWindowDrag") {
    if (HWND hwnd = GetHandle()) {
      ::ReleaseCapture();
      ::PostMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
    }
    result->Success();
    return;
  }

  if (method == "startWindowResize") {
    const std::optional<int> ht = GetIntArg(args, "ht");
    if (!ht.has_value() || *ht < 10 || *ht > 17) {
      result->Error("invalid_args", "Expected int 'ht' in 10..17");
      return;
    }
    if (HWND hwnd = GetHandle()) {
      if (!::IsZoomed(hwnd)) {
        ::ReleaseCapture();
        ::PostMessageW(hwnd, WM_NCLBUTTONDOWN, static_cast<WPARAM>(*ht), 0);
      }
    }
    result->Success();
    return;
  }

  if (method == "minimizeWindow") {
    if (HWND hwnd = GetHandle()) {
      ::ShowWindow(hwnd, SW_MINIMIZE);
    }
    result->Success();
    return;
  }

  if (method == "toggleMaximizeWindow") {
    if (HWND hwnd = GetHandle()) {
      ::ShowWindow(hwnd, ::IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
    }
    result->Success();
    return;
  }

  if (method == "closeWindow") {
    if (HWND hwnd = GetHandle()) {
      ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
    }
    result->Success();
    return;
  }

  if (method == "isWindowMaximized") {
    HWND hwnd = GetHandle();
    result->Success(flutter::EncodableValue(hwnd != nullptr && ::IsZoomed(hwnd) != FALSE));
    return;
  }

  if (method == "getWindowState") {
    HWND hwnd = GetHandle();
    const bool visible = hwnd != nullptr && ::IsWindowVisible(hwnd) != FALSE;
    const bool maximized = hwnd != nullptr && ::IsZoomed(hwnd) != FALSE;
    const bool minimized = hwnd != nullptr && ::IsIconic(hwnd) != FALSE;
    const bool focused = visible && !minimized &&
                         IsWindowOrChildForeground(hwnd);
    window_focused_ = focused;
    flutter::EncodableMap state;
    state[flutter::EncodableValue("maximized")] =
        flutter::EncodableValue(maximized);
    state[flutter::EncodableValue("minimized")] =
        flutter::EncodableValue(minimized);
    state[flutter::EncodableValue("focused")] =
        flutter::EncodableValue(focused);
    state[flutter::EncodableValue("visible")] =
        flutter::EncodableValue(visible);
    result->Success(flutter::EncodableValue(std::move(state)));
    return;
  }

  if (method == "forceRedraw") {
    SyncAndRedrawFlutterView(GetHandle(), flutter_controller_.get(), false);
    result->Success();
    return;
  }

  if (method == "syncTaskbarShortcuts") {
    const std::string raw_path = GetStringArg(args, "launcherPath");
    const std::wstring decoded_path =
        raw_path.empty() ? std::wstring() : Utf16FromUtf8(raw_path);
    const std::wstring explicit_path =
        IsSafeLocalExePath(decoded_path) ? decoded_path : std::wstring();
    std::wstring stable_exe = explicit_path;
    if (HWND hwnd = GetHandle()) {
      stable_exe = ApplyTaskbarWindowProperties(hwnd, explicit_path);
    }
    ScheduleBackgroundShellSync(stable_exe);
    result->Success();
    return;
  }

  result->NotImplemented();
}

void FlutterWindow::EmitWindowStateChanged(bool maximized,
                                           bool minimized,
                                           bool focused) {
  if (!windows_channel_) {
    return;
  }
  HWND hwnd = GetHandle();
  const bool visible = hwnd != nullptr && ::IsWindowVisible(hwnd) != FALSE;
  InvokeChannelMethod(
      "onWindowStateChanged",
      MakeWindowStatePayload(maximized, minimized, focused, visible));
}

void FlutterWindow::InvokeChannelMethod(
    const std::string& method,
    std::unique_ptr<flutter::EncodableValue> arguments) {
  if (!windows_channel_) {
    return;
  }
  windows_channel_->InvokeMethod(method, std::move(arguments));
}

void FlutterWindow::InitTray(const std::wstring& tooltip) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }

  if (tray_icon_ == nullptr) {
    HINSTANCE instance = ::GetModuleHandleW(nullptr);
    tray_icon_ = static_cast<HICON>(::LoadImageW(
        instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        ::GetSystemMetrics(SM_CXSMICON), ::GetSystemMetrics(SM_CYSMICON),
        LR_DEFAULTCOLOR | LR_SHARED));
    if (tray_icon_ == nullptr) {
      tray_icon_ = ::LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
    }
  }

  tray_tooltip_ = TruncateTooltip(tooltip);

  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(NOTIFYICONDATAW);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kWmTrayCallback;
  nid.hIcon = tray_icon_;
  CopyWStringToBuffer(tray_tooltip_, nid.szTip,
                      sizeof(nid.szTip) / sizeof(nid.szTip[0]));

  if (tray_added_) {
    ::Shell_NotifyIconW(NIM_MODIFY, &nid);
  } else if (::Shell_NotifyIconW(NIM_ADD, &nid)) {
    tray_added_ = true;
  }
}

void FlutterWindow::UpdateTrayTooltip(const std::wstring& tooltip) {
  tray_tooltip_ = TruncateTooltip(tooltip);
  if (!tray_added_) {
    return;
  }
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(NOTIFYICONDATAW);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_TIP;
  CopyWStringToBuffer(tray_tooltip_, nid.szTip,
                      sizeof(nid.szTip) / sizeof(nid.szTip[0]));
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_added_) {
    return;
  }
  HWND hwnd = GetHandle();
  if (hwnd != nullptr) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    ::Shell_NotifyIconW(NIM_DELETE, &nid);
  }
  tray_added_ = false;
}

void FlutterWindow::ShowTrayMenu(HWND hwnd) {
  HMENU menu = ::CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }
  // "Открыть Poly Music"
  ::AppendMenuW(menu, MF_STRING, kTrayCmdShow,
                L"\u041E\u0442\u043A\u0440\u044B\u0442\u044C Poly Music");
  // "Мини-плеер"
  ::AppendMenuW(menu, MF_STRING, kTrayCmdMiniPlayer,
                L"\u041C\u0438\u043D\u0438-\u043F\u043B\u0435\u0435\u0440");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  // "Плей / Пауза"
  ::AppendMenuW(
      menu, MF_STRING, kTrayCmdPlayPause,
      L"\u041F\u043B\u0435\u0439 / \u041F\u0430\u0443\u0437\u0430");
  // "Следующий трек"
  ::AppendMenuW(
      menu, MF_STRING, kTrayCmdNext,
      L"\u0421\u043B\u0435\u0434\u0443\u044E\u0449\u0438\u0439 "
      L"\u0442\u0440\u0435\u043A");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  // "Выход"
  ::AppendMenuW(menu, MF_STRING, kTrayCmdQuit,
                L"\u0412\u044B\u0445\u043E\u0434");
  ::SetMenuDefaultItem(menu, kTrayCmdShow, FALSE);

  POINT pt{};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);
  const UINT cmd = static_cast<UINT>(::TrackPopupMenu(
      menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, pt.x, pt.y, 0,
      hwnd, nullptr));
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);

  switch (cmd) {
    case kTrayCmdShow:
      ShowAndFocusWindow();
      break;
    case kTrayCmdMiniPlayer:
      InvokeChannelMethod(
          "onMediaAction",
          std::make_unique<flutter::EncodableValue>("toggleMiniPlayer"));
      break;
    case kTrayCmdPlayPause:
      InvokeChannelMethod(
          "onMediaAction",
          std::make_unique<flutter::EncodableValue>("playPause"));
      break;
    case kTrayCmdNext:
      InvokeChannelMethod("onMediaAction",
                          std::make_unique<flutter::EncodableValue>("next"));
      break;
    case kTrayCmdQuit:
      quitting_ = true;
      ::PostMessageW(hwnd, kWmDeferredQuit, 0, 0);
      break;
    default:
      break;
  }
}

flutter::EncodableMap FlutterWindow::RegisterMediaHotkeys(
    bool enabled,
    const std::vector<CustomHotkeySpec>* custom_bindings) {
  UnregisterMediaHotkeys();
  hotkeys_enabled_ = enabled;
  flutter::EncodableMap status;
  if (!enabled) {
    return status;
  }
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return status;
  }

  std::set<std::pair<UINT, UINT>> registered_combos;
  if (custom_bindings != nullptr) {
    int next_id = kCustomHotkeyIdBase;
    for (const auto& spec : *custom_bindings) {
      const UINT mods = spec.modifiers & kAllowedWinModMask;
      const auto combo_key = std::make_pair(mods, spec.vk);
      if (registered_combos.count(combo_key) > 0) {
        status[flutter::EncodableValue(spec.action)] =
            flutter::EncodableValue(false);
        continue;
      }
      const int hotkey_id = next_id++;
      const BOOL ok =
          ::RegisterHotKey(hwnd, hotkey_id, mods | MOD_NOREPEAT, spec.vk);
      if (ok != FALSE) {
        custom_hotkey_actions_[hotkey_id] = spec.action;
        registered_combos.insert(combo_key);
      }
      status[flutter::EncodableValue(spec.action)] =
          flutter::EncodableValue(ok != FALSE);
    }
  } else {
    // Legacy fallback when Dart doesn't pass explicit custom bindings.
    ::RegisterHotKey(hwnd, kHotkeyCtrlAltSpace,
                     MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_SPACE);
    ::RegisterHotKey(hwnd, kHotkeyCtrlAltRight,
                     MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_RIGHT);
    ::RegisterHotKey(hwnd, kHotkeyCtrlAltLeft,
                     MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_LEFT);
  }

  // Always keep hardware Media Keys working unless explicitly overridden by a
  // custom binding using the exact same (0, VK_MEDIA_*) key.
  const std::pair<int, UINT> hw_keys[] = {
      {kHotkeyPlayPause, VK_MEDIA_PLAY_PAUSE},
      {kHotkeyNext, VK_MEDIA_NEXT_TRACK},
      {kHotkeyPrev, VK_MEDIA_PREV_TRACK},
      {kHotkeyStop, VK_MEDIA_STOP},
  };
  for (const auto& [id, vk] : hw_keys) {
    if (registered_combos.count(std::make_pair(0u, vk)) == 0) {
      ::RegisterHotKey(hwnd, id, MOD_NOREPEAT, vk);
    }
  }
  return status;
}

void FlutterWindow::UnregisterMediaHotkeys() {
  if (HWND hwnd = GetHandle()) {
    ::UnregisterHotKey(hwnd, kHotkeyPlayPause);
    ::UnregisterHotKey(hwnd, kHotkeyNext);
    ::UnregisterHotKey(hwnd, kHotkeyPrev);
    ::UnregisterHotKey(hwnd, kHotkeyStop);
    ::UnregisterHotKey(hwnd, kHotkeyCtrlAltSpace);
    ::UnregisterHotKey(hwnd, kHotkeyCtrlAltRight);
    ::UnregisterHotKey(hwnd, kHotkeyCtrlAltLeft);
    for (const auto& [id, _] : custom_hotkey_actions_) {
      ::UnregisterHotKey(hwnd, id);
    }
  }
  custom_hotkey_actions_.clear();
  hotkeys_enabled_ = false;
}

void FlutterWindow::ShowAndFocusWindow() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  if (mini_player_active_) {
    ExitMiniPlayer(true);
    return;
  }
  ::RemovePropW(hwnd, kPolyHiddenToTrayProp);
  if (!::IsWindowVisible(hwnd)) {
    ::ShowWindow(hwnd, SW_SHOW);
  }
  if (::IsIconic(hwnd)) {
    ::ShowWindow(hwnd, SW_RESTORE);
  }
  ::SetForegroundWindow(hwnd);
  ::BringWindowToTop(hwnd);
  if (flutter_controller_) {
    if (flutter_controller_->view()) {
      ::SetFocus(flutter_controller_->view()->GetNativeWindow());
    }
    SyncAndRedrawFlutterView(hwnd, flutter_controller_.get(), true);
  }
  window_focused_ = true;
  EmitWindowStateChanged(::IsZoomed(hwnd) != FALSE, false, true);
  InvokeChannelMethod("onTrayShow", nullptr);
}

void FlutterWindow::TrimProcessMemory() {
  struct PolyHeapOptimizeInfo {
    DWORD version;
    DWORD flags;
  } heap_opt{1, 0};
  ::HeapSetInformation(nullptr, static_cast<HEAP_INFORMATION_CLASS>(3),
                       &heap_opt, sizeof(heap_opt));
  ::SetProcessWorkingSetSizeEx(::GetCurrentProcess(), static_cast<SIZE_T>(-1),
                               static_cast<SIZE_T>(-1), 0);
}

void FlutterWindow::HideToTray() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  if (mini_player_active_) {
    RECT cur_rect{};
    if (::GetWindowRect(hwnd, &cur_rect)) {
      saved_mini_pos_.x = cur_rect.left;
      saved_mini_pos_.y = cur_rect.top;
      has_saved_mini_pos_ = true;
    }
    ::KillTimer(hwnd, kTimerMiniTopmostId);
  }
  if (!tray_added_) {
    InitTray(tray_tooltip_);
  }
  ::SetPropW(hwnd, kPolyHiddenToTrayProp, reinterpret_cast<HANDLE>(1));
  ::ShowWindow(hwnd, SW_HIDE);
  TrimProcessMemory();
  window_focused_ = false;
  InvokeChannelMethod("onHiddenToTray", nullptr);
}

void FlutterWindow::ApplyMiniPlayerMode(bool enabled,
                                        bool always_on_top,
                                        bool click_through,
                                        double opacity,
                                        int width_logical,
                                        int height_logical) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  if (!enabled) {
    ExitMiniPlayer(true);
    return;
  }

  const bool entering = !mini_player_active_;
  if (entering) {
    saved_was_maximized_ = ::IsZoomed(hwnd) != FALSE;
    WINDOWPLACEMENT wp{};
    wp.length = sizeof(WINDOWPLACEMENT);
    if (::GetWindowPlacement(hwnd, &wp)) {
      saved_normal_rect_ = wp.rcNormalPosition;
      has_saved_normal_rect_ = true;
    } else if (::GetWindowRect(hwnd, &saved_normal_rect_)) {
      has_saved_normal_rect_ = true;
    }
    if (saved_was_maximized_ || ::IsIconic(hwnd)) {
      ::ShowWindow(hwnd, SW_RESTORE);
    }
  }

  mini_player_active_ = true;
  mini_player_on_top_ = always_on_top;
  mini_player_click_through_ = click_through;

  const HMONITOR mon = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  const UINT dpi = ::FlutterDesktopGetDpiForMonitor(mon);
  const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
  const int clamped_w_log = std::clamp(width_logical, kMinMiniWidthLogical, 640);
  const int clamped_h_log = std::clamp(height_logical, kMinMiniHeightLogical, 260);
  const int px_w = static_cast<int>(clamped_w_log * scale);
  const int px_h = static_cast<int>(clamped_h_log * scale);

  MONITORINFO mi{};
  mi.cbSize = sizeof(MONITORINFO);
  RECT work{0, 0, 1920, 1040};
  if (::GetMonitorInfoW(mon, &mi)) {
    work = mi.rcWork;
  }

  int target_x = 0;
  int target_y = 0;
  if (!entering) {
    RECT cur{};
    if (::GetWindowRect(hwnd, &cur)) {
      target_x = cur.left;
      target_y = cur.top;
    }
  } else if (has_saved_mini_pos_) {
    target_x = saved_mini_pos_.x;
    target_y = saved_mini_pos_.y;
  } else {
    const int margin = static_cast<int>(24 * scale);
    target_x = work.right - px_w - margin;
    target_y = work.bottom - px_h - margin;
  }
  // Keep mini-player fully inside the current monitor work area.
  const int min_x = work.left;
  const int min_y = work.top;
  const int max_x = std::max(min_x, static_cast<int>(work.right) - px_w);
  const int max_y = std::max(min_y, static_cast<int>(work.bottom) - px_h);
  target_x = std::clamp(target_x, min_x, max_x);
  target_y = std::clamp(target_y, min_y, max_y);

  const double clamped_opacity = std::clamp(opacity, 0.35, 1.0);
  const BYTE alpha = static_cast<BYTE>(clamped_opacity * 255.0 + 0.5);
  const bool need_layered = (alpha < 255) || click_through;

  LONG_PTR ex = ::GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
  if (need_layered) {
    ex |= WS_EX_LAYERED;
  } else {
    ex &= ~static_cast<LONG_PTR>(WS_EX_LAYERED);
  }
  if (click_through) {
    ex |= WS_EX_TRANSPARENT;
  } else {
    ex &= ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT);
  }
  ::SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex);
  if (need_layered) {
    ::SetLayeredWindowAttributes(hwnd, 0, alpha, LWA_ALPHA);
  }

  ::RemovePropW(hwnd, kPolyHiddenToTrayProp);
  if (!::IsWindowVisible(hwnd)) {
    ::ShowWindow(hwnd, SW_SHOWNOACTIVATE);
  }
  HWND insert_after = always_on_top ? HWND_TOPMOST : HWND_NOTOPMOST;
  ::SetWindowPos(hwnd, insert_after, target_x, target_y, px_w, px_h,
                 SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_FRAMECHANGED);

  if (always_on_top) {
    ::SetTimer(hwnd, kTimerMiniTopmostId, kMiniTopmostDelayMs, nullptr);
  } else {
    ::KillTimer(hwnd, kTimerMiniTopmostId);
  }

  SyncAndRedrawFlutterView(hwnd, flutter_controller_.get(), true);
}

void FlutterWindow::ExitMiniPlayer(bool restore_focus) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    mini_player_active_ = false;
    return;
  }
  const bool was_mini = mini_player_active_;
  if (was_mini) {
    RECT cur{};
    if (::GetWindowRect(hwnd, &cur)) {
      saved_mini_pos_.x = cur.left;
      saved_mini_pos_.y = cur.top;
      has_saved_mini_pos_ = true;
    }
  }
  ::KillTimer(hwnd, kTimerMiniTopmostId);
  mini_player_active_ = false;
  mini_player_click_through_ = false;

  LONG_PTR ex = ::GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
  ex &= ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT | WS_EX_LAYERED);
  ::SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex);

  ::RemovePropW(hwnd, kPolyHiddenToTrayProp);
  if (has_saved_normal_rect_) {
    const int w = std::max(kMinWindowWidthLogical,
                           static_cast<int>(saved_normal_rect_.right -
                                            saved_normal_rect_.left));
    const int h = std::max(kMinWindowHeightLogical,
                           static_cast<int>(saved_normal_rect_.bottom -
                                            saved_normal_rect_.top));
    ::SetWindowPos(hwnd, HWND_NOTOPMOST, saved_normal_rect_.left,
                   saved_normal_rect_.top, w, h,
                   SWP_SHOWWINDOW | SWP_FRAMECHANGED);
  } else {
    ::SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW | SWP_FRAMECHANGED);
  }
  if (saved_was_maximized_) {
    ::ShowWindow(hwnd, SW_MAXIMIZE);
  } else if (!::IsWindowVisible(hwnd) || ::IsIconic(hwnd)) {
    ::ShowWindow(hwnd, SW_RESTORE);
  }
  if (restore_focus) {
    ::SetForegroundWindow(hwnd);
    ::BringWindowToTop(hwnd);
    if (flutter_controller_ && flutter_controller_->view()) {
      ::SetFocus(flutter_controller_->view()->GetNativeWindow());
    }
    window_focused_ = true;
  }
  SyncAndRedrawFlutterView(hwnd, flutter_controller_.get(), true);
  EmitWindowStateChanged(::IsZoomed(hwnd) != FALSE, false, window_focused_);
  if (was_mini) {
    InvokeChannelMethod("onMiniPlayerChanged",
                        std::make_unique<flutter::EncodableValue>(false));
  }
}

std::wstring FlutterWindow::ApplyTaskbarWindowProperties(
    HWND hwnd,
    const std::wstring& explicit_launcher) {
  if (hwnd == nullptr) {
    return {};
  }
  const std::wstring stable_exe =
      ResolveStableLauncherExePath(explicit_launcher);
  Microsoft::WRL::ComPtr<IPropertyStore> prop_store;
  if (SUCCEEDED(::SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(&prop_store))) &&
      prop_store != nullptr) {
    SetPropStoreString(prop_store.Get(), PKEY_AppUserModel_ID,
                       kPolyAppUserModelId);
    SetPropStoreString(prop_store.Get(),
                       PKEY_AppUserModel_RelaunchDisplayNameResource,
                       kPolyWindowTitle);
    if (!stable_exe.empty()) {
      SetPropStoreString(prop_store.Get(), PKEY_AppUserModel_RelaunchCommand,
                         L"\"" + stable_exe + L"\"");
      SetPropStoreString(prop_store.Get(),
                         PKEY_AppUserModel_RelaunchIconResource,
                         stable_exe + L",0");
    }
    prop_store->Commit();
    taskbar_props_applied_ = true;
  }
  return stable_exe;
}

void FlutterWindow::ScheduleBackgroundShellSync(
    const std::wstring& explicit_launcher) {
  std::wstring stable_exe = explicit_launcher;
  if (stable_exe.empty()) {
    stable_exe = ResolveStableLauncherExePath();
  }
  try {
    std::thread([stable_exe = std::move(stable_exe)]() {
      ScopedComApartment com;
      RegisterAppUserModelIdIdentity();
      RepairStalePolyShortcuts(stable_exe);
    }).detach();
  } catch (...) {
    // Best-effort only: never crash startup if thread creation fails.
  }
}

void FlutterWindow::ClearTaskbarWindowProperties(HWND hwnd) {
  if (!taskbar_props_applied_ || hwnd == nullptr) {
    return;
  }
  taskbar_props_applied_ = false;
  Microsoft::WRL::ComPtr<IPropertyStore> prop_store;
  if (SUCCEEDED(::SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(&prop_store))) &&
      prop_store != nullptr) {
    ClearPropStoreKey(prop_store.Get(), PKEY_AppUserModel_ID);
    ClearPropStoreKey(prop_store.Get(), PKEY_AppUserModel_RelaunchCommand);
    ClearPropStoreKey(prop_store.Get(),
                      PKEY_AppUserModel_RelaunchDisplayNameResource);
    ClearPropStoreKey(prop_store.Get(), PKEY_AppUserModel_RelaunchIconResource);
    prop_store->Commit();
  }
}

void FlutterWindow::QuitApplication() {
  if (destroy_started_) {
    return;
  }
  destroy_started_ = true;
  quitting_ = true;
  ReleaseWindowsPlaybackLocks(this, false);
  win_smtc_.Shutdown();
  UnregisterMediaHotkeys();
  RemoveTrayIcon();
  ::AllowSetForegroundWindow(ASFW_ANY);
  if (HWND hwnd = GetHandle()) {
    ::DestroyWindow(hwnd);
  } else {
    ::PostQuitMessage(0);
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Intercept WM_COPYDATA BEFORE Flutter/plugin HandleTopLevelWindowProc so
  // third-party plugins (e.g., AppLinksPlugin WM_USER+2) can never queue
  // unbounded untrusted payloads, and enforce sender process verification.
  if (message == WM_COPYDATA) {
    const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (cds == nullptr || cds->dwData != kPolyDeepLinkCopyDataId) {
      return FALSE;
    }
    HWND sender_hwnd = reinterpret_cast<HWND>(wparam);
    if (sender_hwnd == nullptr || ::IsWindow(sender_hwnd) == FALSE) {
      return FALSE;
    }
    DWORD sender_pid = 0;
    ::GetWindowThreadProcessId(sender_hwnd, &sender_pid);
    if (sender_pid == 0 || !IsTrustedPolyMusicProcess(sender_pid)) {
      return FALSE;
    }
    if (cds->lpData == nullptr || cds->cbData == 0 ||
        cds->cbData > kMaxDeepLinkCopyDataBytes) {
      return FALSE;
    }
    const auto* raw = static_cast<const char*>(cds->lpData);
    const void* nul_ptr = std::memchr(raw, '\0', cds->cbData);
    if (nul_ptr == nullptr) {
      return FALSE;
    }
    const size_t link_len =
        static_cast<size_t>(static_cast<const char*>(nul_ptr) - raw);
    std::string link(raw, link_len);
    if (!IsPolyDeepLinkArg(link)) {
      return FALSE;
    }
    if (tray_initialized_ && windows_channel_ && !quitting_) {
      InvokeChannelMethod(
          "onDeepLink",
          std::make_unique<flutter::EncodableValue>(std::move(link)));
    } else if (!quitting_) {
      pending_deep_link_ = std::move(link);
    }
    ShowAndFocusWindow();
    return TRUE;
  }

  // Observe visibility, activation, focus, and size state BEFORE Flutter's
  // HandleTopLevelWindowProc can swallow those messages and return early.
  bool need_surface_redraw = false;
  bool schedule_followup_redraw = false;
  switch (message) {
    case WM_SHOWWINDOW: {
      if (wparam != FALSE && ::IsIconic(hwnd) == FALSE) {
        const bool was_hidden =
            ::RemovePropW(hwnd, kPolyHiddenToTrayProp) != nullptr;
        window_focused_ = IsWindowOrChildForeground(hwnd);
        InvokeChannelMethod(
            "onWindowStateChanged",
            MakeWindowStatePayload(::IsZoomed(hwnd) != FALSE, false,
                                   window_focused_, true));
        need_surface_redraw = true;
        schedule_followup_redraw = true;
        if (was_hidden) {
          InvokeChannelMethod("onTrayShow", nullptr);
        }
      }
      break;
    }
    case WM_ACTIVATE: {
      const bool became_active = (LOWORD(wparam) != WA_INACTIVE) &&
                                 (::IsWindowVisible(hwnd) != FALSE) &&
                                 (::IsIconic(hwnd) == FALSE) &&
                                 (HIWORD(wparam) == 0);
      window_focused_ = became_active;
      EmitWindowStateChanged(::IsZoomed(hwnd) != FALSE,
                             ::IsIconic(hwnd) != FALSE, window_focused_);
      if (became_active) {
        need_surface_redraw = true;
        schedule_followup_redraw = true;
      }
      break;
    }
    case WM_ACTIVATEAPP: {
      if (wparam == FALSE) {
        window_focused_ = false;
      } else {
        window_focused_ =
            (::IsWindowVisible(hwnd) != FALSE) && (::IsIconic(hwnd) == FALSE);
        if (window_focused_) {
          need_surface_redraw = true;
          schedule_followup_redraw = true;
        }
      }
      EmitWindowStateChanged(::IsZoomed(hwnd) != FALSE,
                             ::IsIconic(hwnd) != FALSE, window_focused_);
      break;
    }
    case WM_MOUSEACTIVATE: {
      if (!window_focused_ && ::IsWindowVisible(hwnd) != FALSE &&
          ::IsIconic(hwnd) == FALSE) {
        window_focused_ = true;
        EmitWindowStateChanged(::IsZoomed(hwnd) != FALSE, false, true);
        need_surface_redraw = true;
      }
      break;
    }
    case WM_PARENTNOTIFY: {
      const UINT child_msg = LOWORD(wparam);
      if ((child_msg == WM_LBUTTONDOWN || child_msg == WM_RBUTTONDOWN ||
           child_msg == WM_MBUTTONDOWN) &&
          !window_focused_ && ::IsWindowVisible(hwnd) != FALSE &&
          ::IsIconic(hwnd) == FALSE) {
        window_focused_ = true;
        EmitWindowStateChanged(::IsZoomed(hwnd) != FALSE, false, true);
        need_surface_redraw = true;
      }
      break;
    }
    case WM_SIZE: {
      bool restored_from_tray = false;
      bool restored_from_minimized = false;
      if (wparam == SIZE_MINIMIZED) {
        window_focused_ = false;
        ::SetPropW(hwnd, kPolyWasMinimizedProp, reinterpret_cast<HANDLE>(1));
        TrimProcessMemory();
      } else if (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED) {
        const bool visible = ::IsWindowVisible(hwnd) != FALSE;
        window_focused_ = visible && IsWindowOrChildForeground(hwnd);
        if (visible &&
            ::RemovePropW(hwnd, kPolyHiddenToTrayProp) != nullptr) {
          restored_from_tray = true;
        }
        if (visible &&
            ::RemovePropW(hwnd, kPolyWasMinimizedProp) != nullptr) {
          restored_from_minimized = true;
        }
        if (visible && (restored_from_tray || restored_from_minimized ||
                        wparam == SIZE_MAXIMIZED)) {
          need_surface_redraw = true;
          schedule_followup_redraw = true;
        }
      }
      EmitWindowStateChanged(wparam == SIZE_MAXIMIZED,
                             wparam == SIZE_MINIMIZED,
                             window_focused_);
      if (restored_from_tray) {
        InvokeChannelMethod("onTrayShow", nullptr);
      }
      break;
    }
    case WM_DISPLAYCHANGE:
    case WM_DWMCOMPOSITIONCHANGED: {
      if (::IsWindowVisible(hwnd) != FALSE && ::IsIconic(hwnd) == FALSE) {
        need_surface_redraw = true;
        schedule_followup_redraw = true;
      }
      break;
    }
    case WM_POWERBROADCAST: {
      if (wparam == PBT_APMRESUMEAUTOMATIC ||
          wparam == PBT_APMRESUMESUSPEND) {
        if (!quitting_) {
          NotifyWindowsSystemResume(
              this, wparam == PBT_APMRESUMESUSPEND ? "resume_suspend"
                                                   : "resume_automatic");
        }
        if (::IsWindowVisible(hwnd) != FALSE && ::IsIconic(hwnd) == FALSE) {
          need_surface_redraw = true;
          schedule_followup_redraw = true;
        }
      }
      break;
    }
    default:
      break;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      if (need_surface_redraw) {
        SyncAndRedrawFlutterView(hwnd, flutter_controller_.get(),
                                 schedule_followup_redraw);
      }
      return *result;
    }
  }

  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    if (tray_added_) {
      tray_added_ = false;
      InitTray(tray_tooltip_);
    }
    return 0;
  }

  switch (message) {
    case WM_NCCALCSIZE: {
      if (wparam == TRUE && lparam != 0) {
        if (::IsZoomed(hwnd)) {
          auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
          HMONITOR mon = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
          MONITORINFO mi{};
          mi.cbSize = sizeof(MONITORINFO);
          if (::GetMonitorInfoW(mon, &mi)) {
            params->rgrc[0] = mi.rcWork;
          }
        }
        return 0;
      }
      break;
    }

    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    case WM_GETMINMAXINFO: {
      auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
      if (info != nullptr) {
        const UINT dpi = ::FlutterDesktopGetDpiForMonitor(
            ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST));
        const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
        const int min_w = mini_player_active_ ? kMinMiniWidthLogical
                                              : kMinWindowWidthLogical;
        const int min_h = mini_player_active_ ? kMinMiniHeightLogical
                                              : kMinWindowHeightLogical;
        info->ptMinTrackSize.x = static_cast<LONG>(min_w * scale);
        info->ptMinTrackSize.y = static_cast<LONG>(min_h * scale);
      }
      return 0;
    }

    case WM_TIMER:
      if (wparam == kTimerStartupTrimId) {
        ::KillTimer(hwnd, kTimerStartupTrimId);
        TrimProcessMemory();
        return 0;
      }
      if (wparam == kTimerRestoreRedrawId) {
        ::KillTimer(hwnd, kTimerRestoreRedrawId);
        SyncAndRedrawFlutterView(hwnd, flutter_controller_.get(), false);
        return 0;
      }
      if (wparam == kTimerMiniTopmostId) {
        if (mini_player_active_ && mini_player_on_top_ &&
            ::IsWindowVisible(hwnd) != FALSE) {
          ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        } else {
          ::KillTimer(hwnd, kTimerMiniTopmostId);
        }
        return 0;
      }
      break;

    case WM_CLOSE:
      if (!quitting_) {
        if (close_to_mini_player_ && !mini_player_active_) {
          InvokeChannelMethod("onCloseToMiniPlayer", nullptr);
          return 0;
        }
        if (close_to_tray_ && tray_added_) {
          HideToTray();
          return 0;
        }
      }
      break;

    case WM_NCDESTROY:
      ReleaseWindowsPlaybackLocks(this, false);
      ClearTaskbarWindowProperties(hwnd);
      ::KillTimer(hwnd, kTimerStartupTrimId);
      ::KillTimer(hwnd, kTimerRestoreRedrawId);
      ::KillTimer(hwnd, kTimerMiniTopmostId);
      win_smtc_.Shutdown();
      UnregisterMediaHotkeys();
      RemoveTrayIcon();
      ::RemovePropW(hwnd, kPolyMainWindowProp);
      ::RemovePropW(hwnd, kPolyHiddenToTrayProp);
      ::RemovePropW(hwnd, kPolyWasMinimizedProp);
      break;

    case kWmTrayCallback: {
      const UINT tray_event = LOWORD(lparam);
      if (tray_event == WM_LBUTTONUP || tray_event == WM_LBUTTONDBLCLK) {
        ShowAndFocusWindow();
        return 0;
      }
      if (tray_event == WM_RBUTTONUP || tray_event == WM_CONTEXTMENU) {
        ShowTrayMenu(hwnd);
        return 0;
      }
      return 0;
    }

    case kWmSmtcButton: {
      if (!quitting_) {
        const char* action = WinSmtc::TranslateButton(wparam);
        if (action != nullptr) {
          InvokeChannelMethod(
              "onMediaAction",
              std::make_unique<flutter::EncodableValue>(action));
        }
      }
      return 0;
    }

    case kWmSmtcThumbReady: {
      if (!quitting_) {
        win_smtc_.ApplyPendingThumbnail();
      }
      return 0;
    }

    case kWmDeferredQuit: {
      QuitApplication();
      return 0;
    }

    case WM_HOTKEY: {
      const int hotkey_id = static_cast<int>(wparam);
      const auto custom_it = custom_hotkey_actions_.find(hotkey_id);
      if (custom_it != custom_hotkey_actions_.end()) {
        InvokeChannelMethod(
            "onMediaAction",
            std::make_unique<flutter::EncodableValue>(custom_it->second));
        return 0;
      }
      const char* action = nullptr;
      switch (hotkey_id) {
        case kHotkeyPlayPause:
        case kHotkeyCtrlAltSpace:
          action = "playPause";
          break;
        case kHotkeyNext:
        case kHotkeyCtrlAltRight:
          action = "next";
          break;
        case kHotkeyPrev:
        case kHotkeyCtrlAltLeft:
          action = "previous";
          break;
        case kHotkeyStop:
          action = "stop";
          break;
        default:
          break;
      }
      if (action != nullptr) {
        InvokeChannelMethod("onMediaAction",
                            std::make_unique<flutter::EncodableValue>(action));
        return 0;
      }
      break;
    }

    case WM_APPCOMMAND: {
      const int app_cmd = GET_APPCOMMAND_LPARAM(lparam);
      const char* action = nullptr;
      switch (app_cmd) {
        case APPCOMMAND_MEDIA_PLAY_PAUSE:
        case APPCOMMAND_MEDIA_PLAY:
        case APPCOMMAND_MEDIA_PAUSE:
          action = "playPause";
          break;
        case APPCOMMAND_MEDIA_NEXTTRACK:
          action = "next";
          break;
        case APPCOMMAND_MEDIA_PREVIOUSTRACK:
          action = "previous";
          break;
        case APPCOMMAND_MEDIA_STOP:
          action = "stop";
          break;
        default:
          break;
      }
      if (action != nullptr) {
        InvokeChannelMethod("onMediaAction",
                            std::make_unique<flutter::EncodableValue>(action));
        return TRUE;
      }
      break;
    }
  }

  const LRESULT base_result =
      Win32Window::MessageHandler(hwnd, message, wparam, lparam);
  if (need_surface_redraw) {
    SyncAndRedrawFlutterView(hwnd, flutter_controller_.get(),
                             schedule_followup_redraw);
  }
  return base_result;
}

bool IsPolyDeepLinkArg(const std::string& arg) {
  return IsDeepLinkArg(arg);
}

bool IsTrustedPolyMusicProcess(DWORD pid) {
  if (pid == 0) {
    return false;
  }
  if (pid == ::GetCurrentProcessId()) {
    return true;
  }
  std::vector<BYTE> self_sid;
  if (!GetProcessUserSidBytes(::GetCurrentProcess(), self_sid)) {
    return false;
  }
  HANDLE proc = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (proc == nullptr) {
    return false;
  }
  std::vector<BYTE> target_sid;
  const bool got_target_sid = GetProcessUserSidBytes(proc, target_sid);
  const std::wstring target_image = QueryProcessImagePathW(proc);
  ::CloseHandle(proc);
  if (!got_target_sid || target_image.empty()) {
    return false;
  }
  if (::EqualSid(self_sid.data(), target_sid.data()) == FALSE) {
    return false;
  }
  if (!IsSafeLocalExePath(target_image)) {
    return false;
  }
  const std::wstring target_lower = NormalizeWinPathLower(target_image);
  const std::wstring self_lower = NormalizeWinPathLower(GetCurrentModulePathW());
  if (!self_lower.empty() && target_lower == self_lower) {
    return true;
  }
  const std::wstring local_app_data = GetKnownFolderPathW(FOLDERID_LocalAppData);
  if (!local_app_data.empty()) {
    const std::wstring runtime_prefix =
        NormalizeWinPathLower(local_app_data + L"\\PolyMusic\\runtime\\v-");
    constexpr const wchar_t kExeSuffix[] = L"\\poly_music.exe";
    constexpr size_t kSuffixLen = (sizeof(kExeSuffix) / sizeof(wchar_t)) - 1;
    if (target_lower.rfind(runtime_prefix, 0) == 0 &&
        target_lower.size() > runtime_prefix.size() + kSuffixLen &&
        target_lower.compare(target_lower.size() - kSuffixLen, kSuffixLen,
                             kExeSuffix) == 0) {
      return true;
    }
  }
  return false;
}
