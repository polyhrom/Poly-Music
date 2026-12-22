#include "win_smtc.h"

#include <SystemMediaTransportControlsInterop.h>
#include <roapi.h>
#include <windows.foundation.h>
#include <windows.media.h>
#include <windows.storage.h>
#include <windows.storage.streams.h>
#include <winstring.h>
#include <wrl/client.h>
#include <wrl/event.h>

#include <algorithm>
#include <cwchar>
#include <mutex>
#include <string>

namespace {

using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;

namespace WinFoundation = ABI::Windows::Foundation;
namespace WinMedia = ABI::Windows::Media;
namespace WinStorage = ABI::Windows::Storage;
namespace WinStreams = ABI::Windows::Storage::Streams;

using ButtonPressedHandler = WinFoundation::ITypedEventHandler<
    WinMedia::SystemMediaTransportControls*,
    WinMedia::SystemMediaTransportControlsButtonPressedEventArgs*>;
using StorageFileAsyncOp =
    WinFoundation::IAsyncOperation<WinStorage::StorageFile*>;
using StorageFileCompletedHandler =
    WinFoundation::IAsyncOperationCompletedHandler<WinStorage::StorageFile*>;

class ScopedHString {
 public:
  explicit ScopedHString(const std::wstring& value) {
    if (!value.empty()) {
      ::WindowsCreateString(value.c_str(), static_cast<UINT32>(value.size()),
                            &handle_);
    }
  }

  ~ScopedHString() {
    if (handle_ != nullptr) {
      ::WindowsDeleteString(handle_);
    }
  }

  ScopedHString(const ScopedHString&) = delete;
  ScopedHString& operator=(const ScopedHString&) = delete;

  HSTRING Get() const noexcept { return handle_; }

 private:
  HSTRING handle_ = nullptr;
};

template <typename Interface>
HRESULT ActivateFactory(const wchar_t* runtime_class,
                        ComPtr<Interface>& out_factory) {
  if (runtime_class == nullptr) {
    return E_INVALIDARG;
  }
  HSTRING_HEADER header{};
  HSTRING class_name = nullptr;
  const UINT32 len = static_cast<UINT32>(std::wcslen(runtime_class));
  HRESULT hr = ::WindowsCreateStringReference(runtime_class, len, &header,
                                              &class_name);
  if (FAILED(hr)) {
    return hr;
  }
  return ::RoGetActivationFactory(class_name, IID_PPV_ARGS(&out_factory));
}

bool HasHttpScheme(const std::wstring& uri) {
  if (uri.size() < 7) {
    return false;
  }
  auto starts_with_ci = [&](const wchar_t* prefix, size_t n) {
    if (uri.size() < n) return false;
    for (size_t i = 0; i < n; ++i) {
      wchar_t a = uri[i];
      if (a >= L'A' && a <= L'Z') {
        a = static_cast<wchar_t>(a - L'A' + L'a');
      }
      if (a != prefix[i]) return false;
    }
    return true;
  };
  return starts_with_ci(L"https://", 8) || starts_with_ci(L"http://", 7);
}

ComPtr<WinStreams::IRandomAccessStreamReference> CreateThumbnailFromHttpUri(
    const std::wstring& uri_text) {
  if (!HasHttpScheme(uri_text)) {
    return nullptr;
  }
  ComPtr<WinFoundation::IUriRuntimeClassFactory> uri_factory;
  if (FAILED(ActivateFactory(RuntimeClass_Windows_Foundation_Uri,
                             uri_factory))) {
    return nullptr;
  }
  ScopedHString uri_hstr(uri_text);
  ComPtr<WinFoundation::IUriRuntimeClass> uri;
  if (FAILED(uri_factory->CreateUri(uri_hstr.Get(), &uri)) || !uri) {
    return nullptr;
  }
  ComPtr<WinStreams::IRandomAccessStreamReferenceStatics> stream_statics;
  if (FAILED(ActivateFactory(
          RuntimeClass_Windows_Storage_Streams_RandomAccessStreamReference,
          stream_statics))) {
    return nullptr;
  }
  ComPtr<WinStreams::IRandomAccessStreamReference> stream_ref;
  if (FAILED(stream_statics->CreateFromUri(uri.Get(), &stream_ref))) {
    return nullptr;
  }
  return stream_ref;
}

}  // namespace

struct WinSmtc::Impl {
  struct SharedState {
    std::mutex mutex;
    bool alive = true;
    uint64_t thumb_gen = 0;
    HWND hwnd = nullptr;
    UINT button_msg = 0;
    UINT thumb_ready_msg = 0;
    ComPtr<WinStreams::IRandomAccessStreamReference> pending_thumb;
  };

  bool ro_initialized = false;
  bool initialized = false;
  bool has_button_token = false;
  EventRegistrationToken button_token{};
  std::wstring last_artwork_key;
  std::shared_ptr<SharedState> shared = std::make_shared<SharedState>();
  ComPtr<WinMedia::ISystemMediaTransportControls> smtc;
  ComPtr<WinMedia::ISystemMediaTransportControlsDisplayUpdater> updater;

  void StartLocalFileThumbnailLoad(const std::wstring& file_path,
                                   uint64_t expected_gen) {
    if (file_path.empty()) {
      return;
    }
    ComPtr<WinStorage::IStorageFileStatics> file_statics;
    if (FAILED(ActivateFactory(RuntimeClass_Windows_Storage_StorageFile,
                               file_statics))) {
      return;
    }
    ScopedHString path_hstr(file_path);
    ComPtr<StorageFileAsyncOp> async_op;
    if (FAILED(file_statics->GetFileFromPathAsync(path_hstr.Get(), &async_op)) ||
        !async_op) {
      return;
    }

    auto state = shared;
    auto completed = Callback<StorageFileCompletedHandler>(
        [state, expected_gen](StorageFileAsyncOp* op,
                              WinFoundation::AsyncStatus status) -> HRESULT {
          if (status != WinFoundation::AsyncStatus::Completed ||
              op == nullptr) {
            return S_OK;
          }
          ComPtr<WinStorage::IStorageFile> file;
          if (FAILED(op->GetResults(&file)) || !file) {
            return S_OK;
          }
          ComPtr<WinStreams::IRandomAccessStreamReferenceStatics>
              stream_statics;
          if (FAILED(ActivateFactory(
                  RuntimeClass_Windows_Storage_Streams_RandomAccessStreamReference,
                  stream_statics))) {
            return S_OK;
          }
          ComPtr<WinStreams::IRandomAccessStreamReference> stream_ref;
          if (FAILED(stream_statics->CreateFromFile(file.Get(), &stream_ref)) ||
              !stream_ref) {
            return S_OK;
          }
          HWND notify_hwnd = nullptr;
          UINT notify_msg = 0;
          {
            std::lock_guard<std::mutex> lock(state->mutex);
            if (!state->alive || state->thumb_gen != expected_gen) {
              return S_OK;
            }
            state->pending_thumb = stream_ref;
            notify_hwnd = state->hwnd;
            notify_msg = state->thumb_ready_msg;
          }
          if (notify_hwnd != nullptr && notify_msg != 0) {
            ::PostMessageW(notify_hwnd, notify_msg, 0, 0);
          }
          return S_OK;
        });

    if (completed) {
      async_op->put_Completed(completed.Get());
    }
  }
};

WinSmtc::WinSmtc() : impl_(std::make_unique<Impl>()) {}

WinSmtc::~WinSmtc() {
  Shutdown();
}

bool WinSmtc::Init(HWND hwnd, UINT button_msg, UINT thumb_ready_msg) {
  if (hwnd == nullptr || button_msg == 0) {
    return false;
  }
  if (impl_->initialized) {
    return true;
  }

  const HRESULT ro_hr = ::RoInitialize(RO_INIT_SINGLETHREADED);
  if (SUCCEEDED(ro_hr)) {
    impl_->ro_initialized = true;
  } else if (ro_hr != RPC_E_CHANGED_MODE) {
    return false;
  }

  ComPtr<ISystemMediaTransportControlsInterop> interop;
  HRESULT hr = ActivateFactory(
      RuntimeClass_Windows_Media_SystemMediaTransportControls, interop);
  if (FAILED(hr) || !interop) {
    Shutdown();
    return false;
  }

  ComPtr<WinMedia::ISystemMediaTransportControls> smtc;
  hr = interop->GetForWindow(hwnd, IID_PPV_ARGS(&smtc));
  if (FAILED(hr) || !smtc) {
    Shutdown();
    return false;
  }

  ComPtr<WinMedia::ISystemMediaTransportControlsDisplayUpdater> updater;
  hr = smtc->get_DisplayUpdater(&updater);
  if (FAILED(hr) || !updater) {
    Shutdown();
    return false;
  }

  {
    std::lock_guard<std::mutex> lock(impl_->shared->mutex);
    impl_->shared->alive = true;
    impl_->shared->hwnd = hwnd;
    impl_->shared->button_msg = button_msg;
    impl_->shared->thumb_ready_msg = thumb_ready_msg;
    impl_->shared->pending_thumb.Reset();
  }

  auto state = impl_->shared;
  auto handler = Callback<ButtonPressedHandler>(
      [state](WinMedia::ISystemMediaTransportControls* /*sender*/,
              WinMedia::ISystemMediaTransportControlsButtonPressedEventArgs*
                  args) -> HRESULT {
        if (args == nullptr) {
          return S_OK;
        }
        WinMedia::SystemMediaTransportControlsButton button{};
        if (FAILED(args->get_Button(&button))) {
          return S_OK;
        }
        HWND target_hwnd = nullptr;
        UINT target_msg = 0;
        {
          std::lock_guard<std::mutex> lock(state->mutex);
          if (!state->alive) {
            return S_OK;
          }
          target_hwnd = state->hwnd;
          target_msg = state->button_msg;
        }
        if (target_hwnd != nullptr && target_msg != 0) {
          ::PostMessageW(target_hwnd, target_msg,
                         static_cast<WPARAM>(button), 0);
        }
        return S_OK;
      });

  if (handler) {
    EventRegistrationToken token{};
    if (SUCCEEDED(smtc->add_ButtonPressed(handler.Get(), &token))) {
      impl_->button_token = token;
      impl_->has_button_token = true;
    }
  }

  smtc->put_IsEnabled(TRUE);
  smtc->put_IsPlayEnabled(TRUE);
  smtc->put_IsPauseEnabled(TRUE);
  smtc->put_IsNextEnabled(TRUE);
  smtc->put_IsPreviousEnabled(TRUE);
  smtc->put_IsStopEnabled(TRUE);
  smtc->put_PlaybackStatus(WinMedia::MediaPlaybackStatus_Closed);

  impl_->smtc = std::move(smtc);
  impl_->updater = std::move(updater);
  impl_->initialized = true;
  return true;
}

void WinSmtc::Shutdown() {
  if (!impl_) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(impl_->shared->mutex);
    impl_->shared->alive = false;
    impl_->shared->thumb_gen++;
    impl_->shared->pending_thumb.Reset();
    impl_->shared->hwnd = nullptr;
  }
  if (impl_->smtc) {
    if (impl_->has_button_token) {
      impl_->smtc->remove_ButtonPressed(impl_->button_token);
      impl_->has_button_token = false;
    }
    if (impl_->updater) {
      impl_->updater->ClearAll();
      impl_->updater->Update();
    }
    impl_->smtc->put_PlaybackStatus(WinMedia::MediaPlaybackStatus_Closed);
    impl_->smtc->put_IsEnabled(FALSE);
  }
  impl_->updater.Reset();
  impl_->smtc.Reset();
  impl_->last_artwork_key.clear();
  impl_->initialized = false;

  if (impl_->ro_initialized) {
    ::RoUninitialize();
    impl_->ro_initialized = false;
  }
}

bool WinSmtc::IsInitialized() const noexcept {
  return impl_ && impl_->initialized;
}

void WinSmtc::UpdatePlaybackState(bool playing, bool stopped) {
  if (!impl_ || !impl_->initialized || !impl_->smtc) {
    return;
  }
  impl_->smtc->put_IsEnabled(TRUE);
  const WinMedia::MediaPlaybackStatus status =
      playing ? WinMedia::MediaPlaybackStatus_Playing
              : (stopped ? WinMedia::MediaPlaybackStatus_Stopped
                         : WinMedia::MediaPlaybackStatus_Paused);
  impl_->smtc->put_PlaybackStatus(status);
}

void WinSmtc::UpdateMetadata(const std::wstring& title,
                             const std::wstring& artist,
                             const std::wstring& album,
                             const std::wstring& artwork_url,
                             const std::wstring& artwork_path) {
  if (!impl_ || !impl_->initialized || !impl_->smtc || !impl_->updater) {
    return;
  }

  if (title.empty() && artist.empty()) {
    {
      std::lock_guard<std::mutex> lock(impl_->shared->mutex);
      impl_->shared->thumb_gen++;
      impl_->shared->pending_thumb.Reset();
    }
    impl_->last_artwork_key.clear();
    impl_->updater->ClearAll();
    impl_->updater->Update();
    impl_->smtc->put_PlaybackStatus(WinMedia::MediaPlaybackStatus_Closed);
    return;
  }

  impl_->smtc->put_IsEnabled(TRUE);
  impl_->smtc->put_IsPlayEnabled(TRUE);
  impl_->smtc->put_IsPauseEnabled(TRUE);
  impl_->smtc->put_IsNextEnabled(TRUE);
  impl_->smtc->put_IsPreviousEnabled(TRUE);
  impl_->smtc->put_IsStopEnabled(TRUE);

  impl_->updater->put_Type(WinMedia::MediaPlaybackType_Music);

  ComPtr<WinMedia::IMusicDisplayProperties> music_props;
  if (SUCCEEDED(impl_->updater->get_MusicProperties(&music_props)) &&
      music_props) {
    ScopedHString title_hstr(title);
    ScopedHString artist_hstr(artist);
    music_props->put_Title(title_hstr.Get());
    music_props->put_Artist(artist_hstr.Get());
    ComPtr<WinMedia::IMusicDisplayProperties2> music_props2;
    if (SUCCEEDED(music_props.As(&music_props2)) && music_props2) {
      ScopedHString album_hstr(album);
      music_props2->put_AlbumTitle(album_hstr.Get());
    }
  }

  const std::wstring artwork_key =
      !artwork_path.empty() ? (L"path:" + artwork_path)
                            : (!artwork_url.empty() ? (L"url:" + artwork_url)
                                                    : std::wstring());
  if (artwork_key != impl_->last_artwork_key) {
    impl_->last_artwork_key = artwork_key;
    uint64_t next_gen = 0;
    {
      std::lock_guard<std::mutex> lock(impl_->shared->mutex);
      next_gen = ++impl_->shared->thumb_gen;
      impl_->shared->pending_thumb.Reset();
    }
    if (!artwork_path.empty()) {
      impl_->updater->put_Thumbnail(nullptr);
      impl_->StartLocalFileThumbnailLoad(artwork_path, next_gen);
    } else if (!artwork_url.empty()) {
      ComPtr<WinStreams::IRandomAccessStreamReference> thumb =
          CreateThumbnailFromHttpUri(artwork_url);
      impl_->updater->put_Thumbnail(thumb.Get());
    } else {
      impl_->updater->put_Thumbnail(nullptr);
    }
  }

  impl_->updater->Update();
}

void WinSmtc::ApplyPendingThumbnail() {
  if (!impl_ || !impl_->initialized || !impl_->updater) {
    return;
  }
  ComPtr<WinStreams::IRandomAccessStreamReference> thumb;
  {
    std::lock_guard<std::mutex> lock(impl_->shared->mutex);
    if (!impl_->shared->alive) {
      return;
    }
    thumb = std::move(impl_->shared->pending_thumb);
  }
  if (thumb) {
    impl_->updater->put_Thumbnail(thumb.Get());
    impl_->updater->Update();
  }
}

const char* WinSmtc::TranslateButton(WPARAM wparam) noexcept {
  const auto button =
      static_cast<WinMedia::SystemMediaTransportControlsButton>(wparam);
  switch (button) {
    case WinMedia::SystemMediaTransportControlsButton_Play:
      return "play";
    case WinMedia::SystemMediaTransportControlsButton_Pause:
      return "pause";
    case WinMedia::SystemMediaTransportControlsButton_Next:
      return "next";
    case WinMedia::SystemMediaTransportControlsButton_Previous:
      return "previous";
    case WinMedia::SystemMediaTransportControlsButton_Stop:
      return "stop";
    default:
      return nullptr;
  }
}
