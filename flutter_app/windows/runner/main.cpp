#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <windows.h>

#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\PolyMusicWindowsInstance";
constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

bool IsVerifiedExistingPolyWindow(HWND candidate) {
  if (candidate == nullptr || ::IsWindow(candidate) == FALSE) {
    return false;
  }
  DWORD pid = 0;
  ::GetWindowThreadProcessId(candidate, &pid);
  if (pid == 0 || pid == ::GetCurrentProcessId()) {
    return false;
  }
  return IsTrustedPolyMusicProcess(pid);
}

HWND FindExistingPolyMusicWindow() {
  HWND candidate = nullptr;
  while ((candidate = ::FindWindowExW(nullptr, candidate, kWindowClassName,
                                      nullptr)) != nullptr) {
    if (!IsVerifiedExistingPolyWindow(candidate)) {
      continue;
    }
    if (::GetPropW(candidate, kPolyMainWindowProp) != nullptr) {
      return candidate;
    }
    wchar_t title[64] = {};
    const int len = ::GetWindowTextW(candidate, title, 64);
    if (len > 0 && std::wstring(title, static_cast<size_t>(len))
                           .rfind(kPolyWindowTitle, 0) == 0) {
      return candidate;
    }
  }
  return nullptr;
}

void ForwardDeepLinkToExisting(HWND existing,
                               const std::vector<std::string>& args) {
  if (!IsVerifiedExistingPolyWindow(existing)) {
    return;
  }
  DWORD existing_pid = 0;
  ::GetWindowThreadProcessId(existing, &existing_pid);
  if (existing_pid != 0) {
    ::AllowSetForegroundWindow(existing_pid);
  }
  for (const std::string& arg : args) {
    if (IsPolyDeepLinkArg(arg)) {
      // Pass a real message-only sender HWND so the receiving FlutterWindow
      // can verify our PID image path and user SID before accepting WM_COPYDATA.
      HWND sender_hwnd = ::CreateWindowExW(
          0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
          ::GetModuleHandleW(nullptr), nullptr);
      COPYDATASTRUCT cds{};
      cds.dwData = kPolyDeepLinkCopyDataId;
      cds.cbData = static_cast<DWORD>(arg.size() + 1);
      cds.lpData = const_cast<char*>(arg.c_str());
      ::SendMessageTimeoutW(existing, WM_COPYDATA,
                            reinterpret_cast<WPARAM>(sender_hwnd),
                            reinterpret_cast<LPARAM>(&cds), SMTO_ABORTIFHUNG,
                            3000, nullptr);
      if (sender_hwnd != nullptr) {
        ::DestroyWindow(sender_hwnd);
      }
      break;
    }
  }
  if (::IsWindowVisible(existing) == FALSE) {
    ::ShowWindow(existing, ::IsIconic(existing) != FALSE ? SW_RESTORE : SW_SHOW);
  } else if (::IsIconic(existing) != FALSE) {
    ::ShowWindow(existing, SW_RESTORE);
  }
  ::SetForegroundWindow(existing);
  ::BringWindowToTop(existing);
}

DWORD ConsumeWaitPidFromEnv() {
  wchar_t buf[32] = {};
  constexpr DWORD kBufCap = static_cast<DWORD>(sizeof(buf) / sizeof(buf[0]));
  const DWORD len = ::GetEnvironmentVariableW(L"POLY_WAIT_PID", buf, kBufCap);
  ::SetEnvironmentVariableW(L"POLY_WAIT_PID", nullptr);
  if (len == 0 || len >= kBufCap) {
    return 0;
  }
  unsigned long long parsed = 0;
  for (DWORD i = 0; i < len; ++i) {
    const wchar_t ch = buf[i];
    if (ch < L'0' || ch > L'9') {
      return 0;
    }
    parsed = parsed * 10ULL + static_cast<unsigned long long>(ch - L'0');
    if (parsed > 0xFFFFFFFFULL) {
      return 0;
    }
  }
  return static_cast<DWORD>(parsed);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  // Lock down runtime DLL search order before any shell, COM, ANGLE, or plugin load.
  ::SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_APPLICATION_DIR |
                             LOAD_LIBRARY_SEARCH_SYSTEM32);
  ::SetDllDirectoryW(L"");

  // Pin taskbar grouping and relaunch identity to a stable AppUserModelID
  // before creating any UI or Shell objects (Ticket #39).
  ::SetCurrentProcessExplicitAppUserModelID(kPolyAppUserModelId);

  std::vector<std::string> command_line_arguments = GetCommandLineArguments();

  const DWORD wait_pid = ConsumeWaitPidFromEnv();
  const bool has_wait_pid =
      wait_pid != 0 && wait_pid != ::GetCurrentProcessId();
  if (has_wait_pid) {
    HANDLE prev_proc = ::OpenProcess(SYNCHRONIZE, FALSE, wait_pid);
    if (prev_proc != nullptr) {
      ::WaitForSingleObject(prev_proc, 15000);
      ::CloseHandle(prev_proc);
    }
  }

  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutexName);
  DWORD mutex_err = ::GetLastError();
  auto is_mutex_contended = [](HANDLE h, DWORD err) {
    return (h != nullptr && err == ERROR_ALREADY_EXISTS) ||
           (h == nullptr && err == ERROR_ACCESS_DENIED);
  };
  if (has_wait_pid && is_mutex_contended(instance_mutex, mutex_err)) {
    for (int attempt = 0; attempt < 20; ++attempt) {
      if (instance_mutex != nullptr) {
        ::CloseHandle(instance_mutex);
      }
      ::Sleep(100);
      instance_mutex =
          ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutexName);
      mutex_err = ::GetLastError();
      if (!is_mutex_contended(instance_mutex, mutex_err)) {
        break;
      }
    }
  }
  if (is_mutex_contended(instance_mutex, mutex_err)) {
    HWND existing = FindExistingPolyMusicWindow();
    for (int retry = 0; existing == nullptr && retry < 6; ++retry) {
      ::Sleep(50);
      existing = FindExistingPolyMusicWindow();
    }
    if (existing != nullptr) {
      ForwardDeepLinkToExisting(existing, command_line_arguments);
      if (instance_mutex != nullptr) {
        ::CloseHandle(instance_mutex);
      }
      return 0;
    }
    // Mutex was held by an unrelated/unverified process (squatter): proceed to launch.
    if (instance_mutex != nullptr) {
      ::CloseHandle(instance_mutex);
      instance_mutex = nullptr;
    }
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  std::string initial_deep_link;
  for (const std::string& arg : command_line_arguments) {
    if (IsPolyDeepLinkArg(arg)) {
      initial_deep_link = arg;
      break;
    }
  }

  flutter::DartProject project(L"data");
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  project.set_gpu_preference(flutter::GpuPreference::LowPowerPreference);
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  if (!initial_deep_link.empty()) {
    window.SetInitialDeepLink(initial_deep_link);
  }
  Win32Window::Point origin(40, 40);
  Win32Window::Size size(1280, 820);
  if (!window.Create(kPolyWindowTitle, origin, size)) {
    if (instance_mutex != nullptr) {
      ::CloseHandle(instance_mutex);
    }
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (instance_mutex != nullptr) {
    ::CloseHandle(instance_mutex);
  }
  return EXIT_SUCCESS;
}
