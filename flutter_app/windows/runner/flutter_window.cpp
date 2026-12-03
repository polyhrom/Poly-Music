#include "flutter_window.h"

#include <dwmapi.h>
#include <shellapi.h>

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <optional>
#include <string>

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
constexpr UINT_PTR kTimerStartupTrimId = 1;
constexpr UINT kStartupTrimDelayMs = 2000;

constexpr UINT kTrayCmdShow = 1001;
constexpr UINT kTrayCmdPlayPause = 1002;
constexpr UINT kTrayCmdNext = 1003;
constexpr UINT kTrayCmdQuit = 1004;

constexpr int kHotkeyPlayPause = 1;
constexpr int kHotkeyNext = 2;
constexpr int kHotkeyPrev = 3;
constexpr int kHotkeyStop = 4;
constexpr int kHotkeyCtrlAltSpace = 5;
constexpr int kHotkeyCtrlAltRight = 6;
constexpr int kHotkeyCtrlAltLeft = 7;

constexpr int kMinWindowWidthLogical = 920;
constexpr int kMinWindowHeightLogical = 600;
constexpr size_t kMaxTrayTooltipChars = 127;
constexpr const wchar_t kPolyHiddenToTrayProp[] = L"PolyMusicHiddenToTray";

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

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  HWND hwnd = GetHandle();
  ::SetPropW(hwnd, kPolyMainWindowProp, reinterpret_cast<HANDLE>(1));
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
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  UnregisterMediaHotkeys();
  RemoveTrayIcon();

  if (HWND hwnd = GetHandle()) {
    ::KillTimer(hwnd, kTimerStartupTrimId);
    ::RemovePropW(hwnd, kPolyMainWindowProp);
    ::RemovePropW(hwnd, kPolyHiddenToTrayProp);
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
    InitTray(tooltip);
    result->Success();
    return;
  }

  if (method == "setCloseToTray") {
    const std::optional<bool> enabled = GetBoolArg(args, "enabled");
    if (!enabled.has_value()) {
      result->Error("invalid_args", "Expected boolean 'enabled'");
      return;
    }
    close_to_tray_ = *enabled;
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
    result->Success();
    QuitApplication();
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
    RegisterMediaHotkeys(*enabled);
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
      QuitApplication();
      break;
    default:
      break;
  }
}

void FlutterWindow::RegisterMediaHotkeys(bool enabled) {
  UnregisterMediaHotkeys();
  hotkeys_enabled_ = enabled;
  if (!enabled) {
    return;
  }
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  ::RegisterHotKey(hwnd, kHotkeyPlayPause, MOD_NOREPEAT, VK_MEDIA_PLAY_PAUSE);
  ::RegisterHotKey(hwnd, kHotkeyNext, MOD_NOREPEAT, VK_MEDIA_NEXT_TRACK);
  ::RegisterHotKey(hwnd, kHotkeyPrev, MOD_NOREPEAT, VK_MEDIA_PREV_TRACK);
  ::RegisterHotKey(hwnd, kHotkeyStop, MOD_NOREPEAT, VK_MEDIA_STOP);
  ::RegisterHotKey(hwnd, kHotkeyCtrlAltSpace,
                   MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_SPACE);
  ::RegisterHotKey(hwnd, kHotkeyCtrlAltRight,
                   MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_RIGHT);
  ::RegisterHotKey(hwnd, kHotkeyCtrlAltLeft,
                   MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_LEFT);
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
  }
  hotkeys_enabled_ = false;
}

void FlutterWindow::ShowAndFocusWindow() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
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
    flutter_controller_->ForceRedraw();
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
  if (!tray_added_) {
    InitTray(tray_tooltip_);
  }
  ::SetPropW(hwnd, kPolyHiddenToTrayProp, reinterpret_cast<HANDLE>(1));
  ::ShowWindow(hwnd, SW_HIDE);
  TrimProcessMemory();
  window_focused_ = false;
  InvokeChannelMethod("onHiddenToTray", nullptr);
}

void FlutterWindow::QuitApplication() {
  quitting_ = true;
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
  // Observe visibility, activation, focus, and size state BEFORE Flutter's
  // HandleTopLevelWindowProc can swallow those messages and return early.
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
        if (was_hidden) {
          if (flutter_controller_) {
            flutter_controller_->ForceRedraw();
          }
          InvokeChannelMethod("onTrayShow", nullptr);
        }
      }
      break;
    }
    case WM_ACTIVATE: {
      window_focused_ = (LOWORD(wparam) != WA_INACTIVE) &&
                        (::IsWindowVisible(hwnd) != FALSE) &&
                        (::IsIconic(hwnd) == FALSE) &&
                        (HIWORD(wparam) == 0);
      EmitWindowStateChanged(::IsZoomed(hwnd) != FALSE,
                             ::IsIconic(hwnd) != FALSE, window_focused_);
      break;
    }
    case WM_ACTIVATEAPP: {
      if (wparam == FALSE) {
        window_focused_ = false;
      } else {
        window_focused_ =
            (::IsWindowVisible(hwnd) != FALSE) && (::IsIconic(hwnd) == FALSE);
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
      }
      break;
    }
    case WM_SIZE: {
      bool restored_from_tray = false;
      if (wparam == SIZE_MINIMIZED) {
        window_focused_ = false;
        TrimProcessMemory();
      } else if (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED) {
        const bool visible = ::IsWindowVisible(hwnd) != FALSE;
        window_focused_ = visible && IsWindowOrChildForeground(hwnd);
        if (visible &&
            ::RemovePropW(hwnd, kPolyHiddenToTrayProp) != nullptr) {
          restored_from_tray = true;
        }
      }
      EmitWindowStateChanged(wparam == SIZE_MAXIMIZED,
                             wparam == SIZE_MINIMIZED,
                             window_focused_);
      if (restored_from_tray) {
        if (flutter_controller_) {
          flutter_controller_->ForceRedraw();
        }
        InvokeChannelMethod("onTrayShow", nullptr);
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
        info->ptMinTrackSize.x =
            static_cast<LONG>(kMinWindowWidthLogical * scale);
        info->ptMinTrackSize.y =
            static_cast<LONG>(kMinWindowHeightLogical * scale);
      }
      return 0;
    }

    case WM_TIMER:
      if (wparam == kTimerStartupTrimId) {
        ::KillTimer(hwnd, kTimerStartupTrimId);
        TrimProcessMemory();
        return 0;
      }
      break;

    case WM_CLOSE:
      if (close_to_tray_ && !quitting_ && tray_added_) {
        HideToTray();
        return 0;
      }
      break;

    case WM_NCDESTROY:
      ::KillTimer(hwnd, kTimerStartupTrimId);
      UnregisterMediaHotkeys();
      RemoveTrayIcon();
      ::RemovePropW(hwnd, kPolyMainWindowProp);
      ::RemovePropW(hwnd, kPolyHiddenToTrayProp);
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

    case WM_HOTKEY: {
      const char* action = nullptr;
      switch (static_cast<int>(wparam)) {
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

    case WM_COPYDATA: {
      const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      if (cds != nullptr && cds->dwData == kPolyDeepLinkCopyDataId &&
          cds->lpData != nullptr && cds->cbData > 0) {
        std::string link(static_cast<const char*>(cds->lpData), cds->cbData);
        const size_t nul = link.find('\0');
        if (nul != std::string::npos) {
          link.resize(nul);
        }
        if (!link.empty()) {
          InvokeChannelMethod("onDeepLink",
                              std::make_unique<flutter::EncodableValue>(link));
        }
        ShowAndFocusWindow();
        return TRUE;
      }
      break;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
