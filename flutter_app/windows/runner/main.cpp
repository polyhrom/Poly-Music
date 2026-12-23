#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <windows.h>

#include <algorithm>
#include <cctype>
#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\PolyMusicWindowsInstance";
constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

std::string ToAsciiLower(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) {
    return static_cast<char>(std::tolower(c));
  });
  return s;
}

bool IsDeepLinkArg(const std::string& arg) {
  const std::string lower = ToAsciiLower(arg);
  return lower.rfind("polymusic://", 0) == 0 ||
         lower.rfind("https://music.polyhrome.online/", 0) == 0;
}

HWND FindExistingPolyMusicWindow() {
  HWND hwnd = ::FindWindowW(kWindowClassName, kPolyWindowTitle);
  if (hwnd != nullptr) {
    return hwnd;
  }
  HWND candidate = nullptr;
  while ((candidate = ::FindWindowExW(nullptr, candidate, kWindowClassName,
                                      nullptr)) != nullptr) {
    if (::GetPropW(candidate, kPolyMainWindowProp) != nullptr) {
      return candidate;
    }
  }
  return nullptr;
}

void ForwardDeepLinkToExisting(HWND existing,
                               const std::vector<std::string>& args) {
  if (existing == nullptr) {
    return;
  }
  DWORD existing_pid = 0;
  ::GetWindowThreadProcessId(existing, &existing_pid);
  if (existing_pid != 0) {
    ::AllowSetForegroundWindow(existing_pid);
  }
  for (const std::string& arg : args) {
    if (IsDeepLinkArg(arg)) {
      COPYDATASTRUCT cds{};
      cds.dwData = kPolyDeepLinkCopyDataId;
      cds.cbData = static_cast<DWORD>(arg.size() + 1);
      cds.lpData = const_cast<char*>(arg.c_str());
      ::SendMessageTimeoutW(existing, WM_COPYDATA, 0,
                            reinterpret_cast<LPARAM>(&cds), SMTO_ABORTIFHUNG,
                            3000, nullptr);
      break;
    }
  }
  ::ShowWindow(existing, SW_RESTORE);
  ::SetForegroundWindow(existing);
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
  if (has_wait_pid && instance_mutex != nullptr &&
      mutex_err == ERROR_ALREADY_EXISTS) {
    for (int attempt = 0; attempt < 20; ++attempt) {
      ::CloseHandle(instance_mutex);
      ::Sleep(100);
      instance_mutex =
          ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutexName);
      mutex_err = ::GetLastError();
      if (instance_mutex == nullptr || mutex_err != ERROR_ALREADY_EXISTS) {
        break;
      }
    }
  }
  if (instance_mutex != nullptr && mutex_err == ERROR_ALREADY_EXISTS) {
    HWND existing = FindExistingPolyMusicWindow();
    ForwardDeepLinkToExisting(existing, command_line_arguments);
    ::CloseHandle(instance_mutex);
    return 0;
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
    if (IsDeepLinkArg(arg)) {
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
