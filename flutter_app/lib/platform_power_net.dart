// OS-level power lock & network/resume recovery bridge over MethodChannel('poly.music/power_net').
//
// - Android: holds WifiLock (LOW_LATENCY / HIGH_PERF) + auto-renewed PARTIAL_WAKE_LOCK
//   while playing/buffering/loading, and listens to ConnectivityManager default network changes.
// - Windows: holds SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED) while active
//   and reacts to WM_POWERBROADCAST wake events.
// - Linux: holds systemd-logind sleep inhibitor fd while active and reacts to PrepareForSleep(false).
import 'dart:async';

import 'package:audio_service/audio_service.dart'
    show AudioProcessingState, PlaybackState;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

import 'api.dart' show Api;
import 'http_proxy.dart' show refreshSystemHttpProxy;
import 'local_http.dart' show createLocalDirectHttpClient;
import 'src/rust/api/core.dart' show start, trackFromLink;
import 'ws_client.dart' show WsClient;

typedef ProxyEndpoint = ({int port, String token});

/// Cross-platform bridge for OS playback sleep/Wi-Fi locks and network/resume pool resets.
class PlatformPowerNet {
  PlatformPowerNet._();

  static final PlatformPowerNet instance = PlatformPowerNet._();

  static const String channelName = 'poly.music/power_net';
  static const MethodChannel _channel = MethodChannel(channelName);
  static const Duration defaultDebounceDuration = Duration(milliseconds: 800);
  static const Duration _localProxyResetTimeout = Duration(seconds: 3);

  bool _inited = false;
  bool? _lastLockActive;
  StreamSubscription<PlaybackState>? _playbackSub;
  String? Function()? _proxyUrlProvider;
  ProxyEndpoint? _cachedEndpoint;
  Future<ProxyEndpoint?>? _resolvingEndpoint;

  Timer? _debounceTimer;
  String? _pendingReason;
  bool _resetInFlight = false;
  String? _queuedReasonAfterInFlight;

  /// Test hooks (null in production, falling back to real singletons/HTTP).
  @visibleForTesting
  Duration debugDebounceDuration = defaultDebounceDuration;

  @visibleForTesting
  void Function()? debugOnResetHttpClient;

  @visibleForTesting
  Future<void> Function()? debugOnRefreshSystemProxy;

  @visibleForTesting
  void Function()? debugOnPokeWs;

  @visibleForTesting
  Future<void> Function(Uri uri, Map<String, String> headers)? debugPostNetReset;

  @visibleForTesting
  Future<ProxyEndpoint?> Function()? debugResolveProxyEndpoint;

  @visibleForTesting
  bool? debugForceWebOverride;

  bool get _isWeb => debugForceWebOverride ?? kIsWeb;

  bool get _isSupportedPlatform {
    if (_isWeb) return false;
    return defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;
  }

  /// True when playback requires OS CPU/Wi-Fi/sleep locks to stay alive.
  static bool isActivePlaybackState(PlaybackState state) =>
      state.playing ||
      state.processingState == AudioProcessingState.buffering ||
      state.processingState == AudioProcessingState.loading;

  /// Extracts `(port, token)` from a local Rust proxy URL of the form
  /// `http://127.0.0.1:<port>/t/<token>/<source>/<hex_id>`.
  static ProxyEndpoint? parseProxyEndpoint(String? rawUrl) {
    if (rawUrl == null || rawUrl.isEmpty) return null;
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        uri.port <= 0 ||
        uri.pathSegments.length < 4 ||
        uri.pathSegments[0] != 't' ||
        uri.pathSegments[1].length < 16) {
      return null;
    }
    return (port: uri.port, token: uri.pathSegments[1]);
  }

  /// Caches loopback proxy port and auth token from any Rust-generated track URL.
  static void registerProxyUrl(String? rawUrl) {
    instance._registerProxyUrl(rawUrl);
  }

  /// Initializes the native MethodChannel bridge and optionally subscribes to
  /// [playbackStateStream] so locks automatically track playback state.
  static Future<void> init({
    Stream<PlaybackState>? playbackStateStream,
    PlaybackState? initialPlaybackState,
    String? Function()? proxyUrlProvider,
  }) =>
      instance._init(
        playbackStateStream: playbackStateStream,
        initialPlaybackState: initialPlaybackState,
        proxyUrlProvider: proxyUrlProvider,
      );

  /// Directly updates OS playback power/Wi-Fi locks (`active == true` acquires,
  /// `false` releases). Safe no-op on Web and unsupported platforms.
  static Future<void> setPlaybackActive(bool active) =>
      instance._setPlaybackActive(active);

  /// Queries Android's Doze battery-optimization exemption state (returns `true`
  /// on non-Android platforms or if unavailable).
  static Future<bool> isIgnoringBatteryOptimizations() async {
    if (instance._isWeb || defaultTargetPlatform != TargetPlatform.android) {
      return true;
    }
    try {
      final res =
          await _channel.invokeMethod<bool>('isIgnoringBatteryOptimizations');
      return res ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Opens Android's system dialog/settings to exempt Poly Music from Doze
  /// battery restrictions (no-op returning `false` on non-Android).
  static Future<bool> requestIgnoreBatteryOptimizations() async {
    if (instance._isWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    try {
      final res =
          await _channel.invokeMethod<bool>('requestIgnoreBatteryOptimizations');
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  void _registerProxyUrl(String? rawUrl) {
    final parsed = parseProxyEndpoint(rawUrl);
    if (parsed != null) {
      _cachedEndpoint = parsed;
    }
  }

  Future<void> _init({
    Stream<PlaybackState>? playbackStateStream,
    PlaybackState? initialPlaybackState,
    String? Function()? proxyUrlProvider,
  }) async {
    if (proxyUrlProvider != null) {
      _proxyUrlProvider = proxyUrlProvider;
      try {
        _registerProxyUrl(proxyUrlProvider());
      } catch (_) {}
    }

    if (!_isSupportedPlatform) return;

    if (!_inited) {
      _inited = true;
      try {
        _channel.setMethodCallHandler(_handleMethodCall);
      } catch (_) {
        // Safe in non-binding unit test environments.
      }
    }

    if (playbackStateStream != null) {
      await _playbackSub?.cancel();
      _playbackSub = playbackStateStream.listen(
        (state) {
          try {
            _registerProxyUrl(_proxyUrlProvider?.call());
          } catch (_) {}
          unawaited(_setPlaybackActive(isActivePlaybackState(state)));
        },
        onError: (_) {},
      );
    }

    if (initialPlaybackState != null) {
      await _setPlaybackActive(isActivePlaybackState(initialPlaybackState));
    }
  }

  Future<void> _setPlaybackActive(bool active) async {
    if (!_isSupportedPlatform) return;
    if (_lastLockActive == active) return;
    _lastLockActive = active;
    try {
      await _channel.invokeMethod<void>(
        'setPlaybackLocks',
        <String, Object>{'active': active},
      );
    } catch (_) {
      // MissingPluginException or test environment without channel mock: never crash.
    }
  }

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onNetworkChanged':
        final reason = _extractReason(call.arguments, fallback: 'network_changed');
        _scheduleNetworkReset(reason);
        return true;
      case 'onSystemResume':
        final reason = _extractReason(call.arguments, fallback: 'system_resume');
        _scheduleNetworkReset(reason);
        return true;
      default:
        return null;
    }
  }

  String _extractReason(Object? args, {required String fallback}) {
    if (args is String && args.isNotEmpty) return args;
    if (args is Map) {
      final r = args['reason'];
      if (r is String && r.isNotEmpty) return r;
    }
    return fallback;
  }

  void _scheduleNetworkReset(String reason) {
    if (!_isSupportedPlatform) return;
    _pendingReason = reason;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debugDebounceDuration, () {
      _debounceTimer = null;
      final r = _pendingReason ?? reason;
      _pendingReason = null;
      unawaited(_runNetworkReset(r));
    });
  }

  Future<void> _runNetworkReset(String reason) async {
    if (!_isSupportedPlatform) return;
    if (_resetInFlight) {
      _queuedReasonAfterInFlight = reason;
      return;
    }
    _resetInFlight = true;
    try {
      // 1. Refresh OS system proxy (VPN / Wi-Fi proxy switches).
      try {
        final proxyFn = debugOnRefreshSystemProxy;
        if (proxyFn != null) {
          await proxyFn().timeout(const Duration(seconds: 2));
        } else {
          await refreshSystemHttpProxy(force: true)
              .timeout(const Duration(seconds: 2));
        }
      } catch (_) {}

      // 2. Drop dead Dart keep-alive HTTP sockets immediately.
      try {
        final resetHttp = debugOnResetHttpClient;
        if (resetHttp != null) {
          resetHttp();
        } else {
          Api.resetHttpClient();
        }
      } catch (_) {}

      // 3. Flush Rust local proxy DNS cache & HTTP/HLS pools via POST /net-reset/<tok>.
      await _postRustProxyNetReset();

      // 4. Poke WebSocket to reconnect or probe for half-open sockets.
      try {
        final pokeWs = debugOnPokeWs;
        if (pokeWs != null) {
          pokeWs();
        } else {
          WsClient.instance.notifyForegroundActivity();
        }
      } catch (_) {}
    } finally {
      _resetInFlight = false;
      final nextReason = _queuedReasonAfterInFlight;
      _queuedReasonAfterInFlight = null;
      if (nextReason != null && _isSupportedPlatform) {
        unawaited(_runNetworkReset(nextReason));
      }
    }
  }

  Future<ProxyEndpoint?> _resolveProxyEndpoint() async {
    final override = debugResolveProxyEndpoint;
    if (override != null) {
      try {
        return await override();
      } catch (_) {
        return null;
      }
    }

    if (_cachedEndpoint != null) return _cachedEndpoint;

    try {
      _registerProxyUrl(_proxyUrlProvider?.call());
      if (_cachedEndpoint != null) return _cachedEndpoint;
    } catch (_) {}

    final pending = _resolvingEndpoint;
    if (pending != null) return pending;

    final future = () async {
      try {
        final port = await start();
        if (port <= 0) return null;
        final probe = await trackFromLink(
          source: 'youtube',
          id: '00000000000',
          title: '',
          artist: '',
        );
        _registerProxyUrl(probe.url);
        return _cachedEndpoint;
      } catch (_) {
        return null;
      } finally {
        _resolvingEndpoint = null;
      }
    }();
    _resolvingEndpoint = future;
    return future;
  }

  Future<void> _postRustProxyNetReset() async {
    try {
      final ep = await _resolveProxyEndpoint();
      if (ep == null || ep.port <= 0 || ep.token.isEmpty) return;

      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: ep.port,
        pathSegments: <String>['net-reset', ep.token],
      );
      final headers = <String, String>{
        'X-Poly-Token': ep.token,
      };

      final mockPost = debugPostNetReset;
      if (mockPost != null) {
        await mockPost(uri, headers);
        return;
      }

      final client = createLocalDirectHttpClient();
      try {
        await client
            .post(uri, headers: headers)
            .timeout(_localProxyResetTimeout);
      } finally {
        try {
          client.close();
        } catch (_) {}
      }
    } catch (_) {
      // Local proxy reset is best-effort and must never throw on network events or tests.
    }
  }

  @visibleForTesting
  Future<dynamic> debugHandleMethodCall(MethodCall call) =>
      _handleMethodCall(call);

  @visibleForTesting
  Future<void> resetForTest() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _pendingReason = null;
    _resetInFlight = false;
    _queuedReasonAfterInFlight = null;
    await _playbackSub?.cancel();
    _playbackSub = null;
    _proxyUrlProvider = null;
    _cachedEndpoint = null;
    _resolvingEndpoint = null;
    _lastLockActive = null;
    if (_inited) {
      _inited = false;
      try {
        _channel.setMethodCallHandler(null);
      } catch (_) {}
    }
    debugDebounceDuration = defaultDebounceDuration;
    debugOnResetHttpClient = null;
    debugOnRefreshSystemProxy = null;
    debugOnPokeWs = null;
    debugPostNetReset = null;
    debugResolveProxyEndpoint = null;
    debugForceWebOverride = null;
  }
}
