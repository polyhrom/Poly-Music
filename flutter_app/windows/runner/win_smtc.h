#ifndef RUNNER_WIN_SMTC_H_
#define RUNNER_WIN_SMTC_H_

#include <windows.h>

#include <cstdint>
#include <memory>
#include <string>

// Native Windows System Media Transport Controls (SMTC) integration using
// WinRT COM ABI (zero C++ exceptions; safe under /W4 /WX and _HAS_EXCEPTIONS=0).
// Gracefully degrades to a no-op if SMTC / WinRT is unavailable.
class WinSmtc {
 public:
  WinSmtc();
  ~WinSmtc();

  WinSmtc(const WinSmtc&) = delete;
  WinSmtc& operator=(const WinSmtc&) = delete;

  // Initializes SMTC for |hwnd|. Button presses post |button_msg| with the
  // SystemMediaTransportControlsButton enum value in WPARAM. Async local
  // thumbnail loads post |thumb_ready_msg| to apply on the UI thread.
  bool Init(HWND hwnd, UINT button_msg, UINT thumb_ready_msg);

  // Detaches callbacks, clears SMTC display state, and releases COM objects.
  void Shutdown();

  bool IsInitialized() const noexcept;

  // Updates SMTC playback status (Playing, Paused, Stopped).
  void UpdatePlaybackState(bool playing, bool stopped);

  // Updates SMTC track metadata (title, artist, album) and thumbnail.
  // |artwork_url| supports http(s):// URIs; |artwork_path| supports local
  // Windows file paths.
  void UpdateMetadata(const std::wstring& title,
                      const std::wstring& artist,
                      const std::wstring& album,
                      const std::wstring& artwork_url,
                      const std::wstring& artwork_path);

  // Applies any thumbnail loaded asynchronously from a local file path.
  // Must be called on the UI thread upon receiving |thumb_ready_msg|.
  void ApplyPendingThumbnail();

  // Translates the WPARAM posted via |button_msg| into a Dart media action
  // string ("play", "pause", "next", "previous", "stop") or nullptr.
  static const char* TranslateButton(WPARAM wparam) noexcept;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_WIN_SMTC_H_
