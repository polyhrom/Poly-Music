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

class OwnedHString {
 public:
  OwnedHString() = default;

  ~OwnedHString() {
    if (handle_ != nullptr) {
      ::WindowsDeleteString(handle_);
    }
  }

  OwnedHString(const OwnedHString&) = delete;
  OwnedHString& operator=(const OwnedHString&) = delete;

  HSTRING* Put() noexcept {
    if (handle_ != nullptr) {
      ::WindowsDeleteString(handle_);
      handle_ = nullptr;
    }
    return &handle_;
  }

  std::wstring ToWString() const {
    if (handle_ == nullptr) {
      return {};
    }
    UINT32 len = 0;
    const wchar_t* raw = ::WindowsGetStringRawBuffer(handle_, &len);
    if (raw == nullptr || len == 0) {
      return {};
    }
    return std::wstring(raw, len);
  }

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

bool EndsWithDomainLabel(const std::wstring& host, const wchar_t* domain) {
  const size_t domain_len = std::wcslen(domain);
  if (host.size() == domain_len) {
    return host.compare(0, domain_len, domain) == 0;
  }
  if (host.size() > domain_len + 1 &&
      host[host.size() - domain_len - 1] == L'.') {
    return host.compare(host.size() - domain_len, domain_len, domain) == 0;
  }
  return false;
}

bool IsNumericOrHexLabel(const std::wstring& label) {
  if (label.empty()) {
    return false;
  }
  if (label.size() >= 3 && label[0] == L'0' && label[1] == L'x') {
    for (size_t i = 2; i < label.size(); ++i) {
      const wchar_t c = label[i];
      const bool is_hex = (c >= L'0' && c <= L'9') || (c >= L'a' && c <= L'f');
      if (!is_hex) {
        return false;
      }
    }
    return true;
  }
  for (wchar_t c : label) {
    if (c < L'0' || c > L'9') {
      return false;
    }
  }
  return true;
}

// Defense-in-depth remote artwork host check matching Dart `art.dart` + Rust
// `core.rs` + server `util.rs` CDN allowlists. Rejects IP literals, loopback,
// private/local suffixes, and any untrusted host.
bool IsAllowedRemoteArtHost(const std::wstring& raw_host) {
  if (raw_host.empty() || raw_host.size() > 253) {
    return false;
  }
  std::wstring host;
  host.reserve(raw_host.size());
  for (wchar_t ch : raw_host) {
    if (ch >= L'A' && ch <= L'Z') {
      ch = static_cast<wchar_t>(ch - L'A' + L'a');
    }
    const bool ok = (ch >= L'a' && ch <= L'z') || (ch >= L'0' && ch <= L'9') ||
                    ch == L'.' || ch == L'-';
    if (!ok) {
      return false;
    }
    host.push_back(ch);
  }
  if (host.front() == L'.' || host.back() == L'.') {
    return false;
  }
  if (host == L"localhost" || EndsWithDomainLabel(host, L"localhost") ||
      EndsWithDomainLabel(host, L"local") ||
      EndsWithDomainLabel(host, L"internal") ||
      EndsWithDomainLabel(host, L"arpa")) {
    return false;
  }

  // Reject empty labels ("..") and IPv4 / octal / hex / shorthand numeric hosts.
  bool all_numeric_labels = true;
  size_t pos = 0;
  while (pos < host.size()) {
    size_t dot = host.find(L'.', pos);
    if (dot == std::wstring::npos) {
      dot = host.size();
    }
    if (dot == pos) {
      return false;
    }
    if (all_numeric_labels &&
        !IsNumericOrHexLabel(host.substr(pos, dot - pos))) {
      all_numeric_labels = false;
    }
    if (dot == host.size()) {
      break;
    }
    pos = dot + 1;
  }
  if (all_numeric_labels) {
    return false;
  }

  static constexpr const wchar_t* kExactPipedProxyHosts[] = {
      L"pipedproxy.kavin.rocks",
      L"pipedproxy.adminforge.de",
      L"proxy.piped.private.coffee",
      L"pipedproxy.private.coffee",
      L"pipedproxy.drgns.space",
  };
  for (const wchar_t* exact : kExactPipedProxyHosts) {
    if (host == exact) {
      return true;
    }
  }

  static constexpr const wchar_t* kAllowedRemoteArtDomains[] = {
      L"music.polyhrome.online",
      L"ytimg.com",
      L"sndcdn.com",
      L"spotifycdn.com",
      L"scdn.co",
      L"bcbits.com",
      L"googleusercontent.com",
      L"ggpht.com",
      L"mzstatic.com",
      L"deezer.com",
      L"dzcdn.net",
      L"archive.org",
      L"audius.co",
      L"hearthis.at",
      L"hearthis.app",
      L"hdslb.com",
      L"bilivideo.com",
      L"yandex.net",
  };
  for (const wchar_t* domain : kAllowedRemoteArtDomains) {
    if (EndsWithDomainLabel(host, domain)) {
      return true;
    }
  }
  return false;
}

bool HasHttpsScheme(const std::wstring& uri) {
  constexpr size_t kHttpsLen = 8;
  constexpr const wchar_t kHttpsPrefix[] = L"https://";
  if (uri.size() <= kHttpsLen || uri.size() > 2048) {
    return false;
  }
  for (size_t i = 0; i < kHttpsLen; ++i) {
    wchar_t a = uri[i];
    if (a >= L'A' && a <= L'Z') {
      a = static_cast<wchar_t>(a - L'A' + L'a');
    }
    if (a != kHttpsPrefix[i]) {
      return false;
    }
  }
  return true;
}

bool IsSafeHttpsArtworkUri(const std::wstring& uri_text) {
  if (!HasHttpsScheme(uri_text)) {
    return false;
  }
  for (wchar_t ch : uri_text) {
    if (ch <= 0x20 || ch == 0x7F || ch == L'\\') {
      return false;
    }
  }
  constexpr size_t kAuthorityStart = 8;
  const size_t auth_end = uri_text.find_first_of(L"/?#", kAuthorityStart);
  const std::wstring authority =
      (auth_end == std::wstring::npos)
          ? uri_text.substr(kAuthorityStart)
          : uri_text.substr(kAuthorityStart, auth_end - kAuthorityStart);
  if (authority.empty()) {
    return false;
  }
  if (authority.find(L'@') != std::wstring::npos ||
      authority.find(L'[') != std::wstring::npos ||
      authority.find(L']') != std::wstring::npos) {
    return false;
  }
  std::wstring host = authority;
  const size_t colon = authority.find(L':');
  if (colon != std::wstring::npos) {
    if (authority.substr(colon + 1) != L"443") {
      return false;
    }
    host = authority.substr(0, colon);
  }
  return IsAllowedRemoteArtHost(host);
}

// Only allows canonical local drive paths (e.g. C:\...) without traversal.
// Rejects UNC (\\... / //...), extended/device paths (\\?\, \\.\), relative
// paths, alternate data streams, and "." / ".." segments.
bool IsSafeLocalDriveFilePath(const std::wstring& path) {
  if (path.size() < 4 || path.size() > 32767) {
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
  return true;
}

ComPtr<WinStreams::IRandomAccessStreamReference> CreateThumbnailFromHttpUri(
    const std::wstring& uri_text) {
  if (!IsSafeHttpsArtworkUri(uri_text)) {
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

  // Re-verify parsed WinRT URI fields to prevent any parser differential.
  OwnedHString scheme;
  OwnedHString parsed_host;
  OwnedHString user_name;
  OwnedHString password;
  INT32 port = 0;
  if (FAILED(uri->get_SchemeName(scheme.Put())) ||
      FAILED(uri->get_Host(parsed_host.Put())) ||
      FAILED(uri->get_UserName(user_name.Put())) ||
      FAILED(uri->get_Password(password.Put())) ||
      FAILED(uri->get_Port(&port))) {
    return nullptr;
  }
  std::wstring scheme_lower = scheme.ToWString();
  for (wchar_t& ch : scheme_lower) {
    if (ch >= L'A' && ch <= L'Z') {
      ch = static_cast<wchar_t>(ch - L'A' + L'a');
    }
  }
  if (scheme_lower != L"https" || port != 443 ||
      !user_name.ToWString().empty() || !password.ToWString().empty() ||
      !IsAllowedRemoteArtHost(parsed_host.ToWString())) {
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
    if (!IsSafeLocalDriveFilePath(file_path)) {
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
