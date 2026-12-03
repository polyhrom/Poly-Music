// Windows desktop OS integration over MethodChannel('poly/windows'):
// tray icon & tooltip, close-to-tray lifecycle, global media hotkeys, and
// single-instance deep-link handoff (polymusic:// and music.polyhrome.online).
import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../anim_settings.dart' show AnimPausePolicy, animPausePolicy;
import '../aod_studio.dart' show appNavigatorKey;
import '../api.dart' show Api;
import '../art.dart' show desktopSkiaCacheBytesForQuality;
import '../main.dart' show audio;
import '../shared_playlist_page.dart' show SharedPlaylistPage;
import '../social.dart' show openUserProfile;
import '../src/rust/api/core.dart' show trackFromLink;
import '../src/rust/api/library.dart' show getSetting, setSetting;
import '../ws_client.dart' show WsClient;

enum WinDeepLinkKind { track, shortTrack, playlist, profile }

class WinDeepLink {
  const WinDeepLink({
    required this.uri,
    required this.kind,
    this.code,
    this.source,
    this.id,
    this.title = '',
    this.artist = '',
    this.artwork,
    this.username,
  });

  final Uri uri;
  final WinDeepLinkKind kind;
  final String? code;
  final String? source;
  final String? id;
  final String title;
  final String artist;
  final String? artwork;
  final String? username;
}

class WinPlatformService {
  WinPlatformService._();
  static final WinPlatformService instance = WinPlatformService._();

  static const MethodChannel _channel = MethodChannel('poly/windows');
  static const String _closeToTrayKey = 'win_close_to_tray';
  static const String _globalHotkeysKey = 'win_global_hotkeys';
  static const Duration idleTimeout = Duration(seconds: 10);

  final ValueNotifier<bool> closeToTray = ValueNotifier<bool>(true);
  final ValueNotifier<bool> globalHotkeys = ValueNotifier<bool>(true);
  final ValueNotifier<bool> hiddenToTray = ValueNotifier<bool>(false);
  final ValueNotifier<bool> windowMaximized = ValueNotifier<bool>(false);
  final ValueNotifier<bool> windowMinimized = ValueNotifier<bool>(false);
  final ValueNotifier<bool> windowFocused = ValueNotifier<bool>(true);
  final ValueNotifier<bool> userIdle = ValueNotifier<bool>(false);
  final ValueNotifier<WinDeepLink?> pendingDeepLink =
      ValueNotifier<WinDeepLink?>(null);

  /// Optional override hook for handling parsed deep links in the desktop shell.
  FutureOr<void> Function(WinDeepLink link)? onDeepLink;

  bool _inited = false;
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playingSub;
  String? _lastTitle;
  String? _lastArtist;
  bool? _lastPlaying;
  int _lastActivityMs = 0;
  Timer? _idleTimer;

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  bool get _isWidgetTest =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  bool get isWindowVisible => !hiddenToTray.value && !windowMinimized.value;

  bool get isWindowForeground => isWindowVisible && windowFocused.value;

  bool get shouldRunAmbientMotion => switch (animPausePolicy.value) {
    AnimPausePolicy.never => true,
    AnimPausePolicy.minimized => isWindowVisible,
    AnimPausePolicy.unfocused => isWindowForeground,
  };

  int scrubDistinctStepMs({
    required bool reducedMotion,
    required bool interactive,
    int activeMs = 250,
  }) {
    if (!windowFocused.value) return 1000;
    if (reducedMotion || userIdle.value) return 500;
    if (interactive) return 50;
    return activeMs;
  }

  void _setSkiaCacheBytes(int bytes) {
    if (!_isDesktopNative || _isWidgetTest) return;
    unawaited(
      SystemChannels.skia
          .invokeMethod<void>('Skia.setResourceCacheMaxBytes', bytes)
          .catchError((_) {}),
    );
  }

  void markUserActivity() {
    _lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    if (userIdle.value) {
      userIdle.value = false;
    }
    if (_idleTimer == null &&
        _isDesktopNative &&
        isWindowForeground &&
        !_isWidgetTest) {
      _scheduleIdleCheck(idleTimeout);
    }
  }

  void _scheduleIdleCheck(Duration delay) {
    _idleTimer?.cancel();
    _idleTimer = Timer(delay, () {
      _idleTimer = null;
      if (!isWindowForeground) return;
      final elapsed = DateTime.now().millisecondsSinceEpoch - _lastActivityMs;
      if (elapsed >= idleTimeout.inMilliseconds) {
        if (!userIdle.value) {
          userIdle.value = true;
        }
      } else {
        _scheduleIdleCheck(
          Duration(milliseconds: idleTimeout.inMilliseconds - elapsed),
        );
      }
    });
  }

  void _cancelIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  void _applyWindowStateMap(Map<Object?, Object?> m) {
    final wasForeground = isWindowForeground;
    final maxVal = m['maximized'];
    if (maxVal is bool && windowMaximized.value != maxVal) {
      windowMaximized.value = maxVal;
    }
    final minVal = m['minimized'];
    final prevMin = windowMinimized.value;
    if (minVal is bool && prevMin != minVal) {
      windowMinimized.value = minVal;
      _setSkiaCacheBytes(
        minVal ? 8 * 1024 * 1024 : desktopSkiaCacheBytesForQuality(),
      );
    }
    final focusedVal = m['focused'];
    if (focusedVal is bool && windowFocused.value != focusedVal) {
      windowFocused.value = focusedVal;
    }
    final visibleVal = m['visible'];
    if (hiddenToTray.value &&
        (visibleVal == true || (minVal == false && focusedVal == true))) {
      hiddenToTray.value = false;
      if (!windowMinimized.value) {
        _setSkiaCacheBytes(desktopSkiaCacheBytesForQuality());
      }
    }
    if (isWindowForeground) {
      markUserActivity();
      if (!wasForeground && !_isWidgetTest) {
        WsClient.instance.notifyForegroundActivity();
      }
    } else {
      _cancelIdleTimer();
    }
  }

  Future<T?> _invoke<T>(String method, [dynamic arguments]) async {
    if (!_isDesktopNative) return null;
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } catch (_) {
      return null;
    }
  }

  Future<void> init() async {
    if (!_isDesktopNative || _inited) return;
    _inited = true;
    _channel.setMethodCallHandler(_handleMethodCall);

    try {
      closeToTray.value = (await getSetting(key: _closeToTrayKey)) != '0';
    } catch (_) {}
    try {
      globalHotkeys.value = (await getSetting(key: _globalHotkeysKey)) != '0';
    } catch (_) {}

    await _invoke<void>('initTray', {'tooltip': 'Poly Music'});
    await _invoke<void>('setCloseToTray', {'enabled': closeToTray.value});
    await _invoke<void>('registerHotkeys', {'enabled': globalHotkeys.value});
    final stateNow = await _invoke<Map<Object?, Object?>>('getWindowState');
    if (stateNow != null) {
      _applyWindowStateMap(stateNow);
    } else {
      final maxNow = await _invoke<bool>('isWindowMaximized');
      if (maxNow != null && windowMaximized.value != maxNow) {
        windowMaximized.value = maxNow;
      }
      if (isWindowForeground) {
        markUserActivity();
      }
    }

    try {
      _mediaSub ??= audio.mediaItem.listen((_) => _pushTrayState());
      _playingSub ??=
          audio.player.playingStream.distinct().listen((_) => _pushTrayState());
      _pushTrayState(force: true);
    } catch (_) {
      // `audio` may be uninitialized in isolated widget tests.
    }
  }

  Future<void> setCloseToTray(bool enabled) async {
    if (!_isDesktopNative) return;
    if (closeToTray.value != enabled) {
      closeToTray.value = enabled;
    }
    try {
      await setSetting(key: _closeToTrayKey, value: enabled ? '1' : '0');
    } catch (_) {}
    await _invoke<void>('setCloseToTray', {'enabled': enabled});
  }

  Future<void> setGlobalHotkeys(bool enabled) async {
    if (!_isDesktopNative) return;
    if (globalHotkeys.value != enabled) {
      globalHotkeys.value = enabled;
    }
    try {
      await setSetting(key: _globalHotkeysKey, value: enabled ? '1' : '0');
    } catch (_) {}
    await _invoke<void>('registerHotkeys', {'enabled': enabled});
  }

  Future<void> showMainWindow() async {
    if (!_isDesktopNative) return;
    hiddenToTray.value = false;
    await _invoke<void>('showWindow');
  }

  Future<void> hideToTray() async {
    if (!_isDesktopNative) return;
    await _invoke<void>('hideToTray');
  }

  Future<void> quitApp() async {
    if (!_isDesktopNative) return;
    try {
      await audio.flushPlaybackState().timeout(const Duration(seconds: 1));
    } catch (_) {}
    await _invoke<void>('quitApp');
  }

  Future<void> startWindowDrag() async {
    if (!_isDesktopNative) return;
    await _invoke<void>('startWindowDrag');
  }

  Future<void> startWindowResize(int htCode) async {
    if (!_isDesktopNative) return;
    await _invoke<void>('startWindowResize', {'ht': htCode});
  }

  Future<void> minimizeWindow() async {
    if (!_isDesktopNative) return;
    await _invoke<void>('minimizeWindow');
  }

  Future<void> toggleMaximizeWindow() async {
    if (!_isDesktopNative) return;
    await _invoke<void>('toggleMaximizeWindow');
  }

  Future<void> closeWindow() async {
    if (!_isDesktopNative) return;
    await _invoke<void>('closeWindow');
  }

  void _pushTrayState({bool force = false}) {
    if (!_isDesktopNative) return;
    MediaItem? item;
    var playing = false;
    try {
      item = audio.mediaItem.valueOrNull;
      playing = audio.player.playing;
    } catch (_) {
      return;
    }
    final title = item?.title ?? '';
    final artist = item?.artist ?? '';
    if (!force &&
        title == _lastTitle &&
        artist == _lastArtist &&
        playing == _lastPlaying) {
      return;
    }
    _lastTitle = title;
    _lastArtist = artist;
    _lastPlaying = playing;
    unawaited(_invoke<void>('updateTrayState', {
      'title': title,
      'artist': artist,
      'playing': playing,
    }));
  }

  @visibleForTesting
  Future<dynamic> handleMethodCall(MethodCall call) => _handleMethodCall(call);

  @visibleForTesting
  Future<dynamic> debugHandleMethodCall(MethodCall call) =>
      _handleMethodCall(call);

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onMediaAction':
        final action = switch (call.arguments) {
          final String s => s,
          final Map m => m['action'] as String?,
          _ => null,
        };
        if (action != null) {
          await _handleMediaAction(action);
        }
        return null;
      case 'onTrayShow':
        final wasForeground = isWindowForeground;
        hiddenToTray.value = false;
        windowMinimized.value = false;
        windowFocused.value = true;
        markUserActivity();
        _pushTrayState(force: true);
        _setSkiaCacheBytes(desktopSkiaCacheBytesForQuality());
        if (!wasForeground && isWindowForeground && !_isWidgetTest) {
          WsClient.instance.notifyForegroundActivity();
        }
        try {
          FocusManager.instance.primaryFocus?.requestFocus();
        } catch (_) {}
        return null;
      case 'onHiddenToTray':
        hiddenToTray.value = true;
        windowFocused.value = false;
        _cancelIdleTimer();
        _setSkiaCacheBytes(8 * 1024 * 1024);
        try {
          unawaited(audio.flushPlaybackState().catchError((_) {}));
        } catch (_) {}
        return null;
      case 'onWindowStateChanged':
        if (call.arguments case final Map m) {
          _applyWindowStateMap(m);
        }
        return null;
      case 'onDeepLink':
        final raw = switch (call.arguments) {
          final String s => s,
          final Map m =>
            (m['url'] ?? m['link'] ?? m['uri']) as String?,
          _ => null,
        };
        if (raw != null && raw.isNotEmpty) {
          await _handleDeepLink(raw);
        }
        return null;
      default:
        return null;
    }
  }

  Future<void> _handleMediaAction(String action) async {
    try {
      switch (action) {
        case 'playPause':
          if (audio.player.playing) {
            await audio.pause();
          } else {
            await audio.play();
          }
        case 'next':
          await audio.skipToNext();
        case 'previous':
          await audio.skipToPrevious();
        case 'stop':
          await audio.stop();
      }
    } catch (_) {}
  }

  /// Parses `polymusic://` or `https://music.polyhrome.online/(p|s|u|t|playlist|track)/...`.
  static WinDeepLink? parseDeepLink(String raw) {
    var s = raw.trim();
    if (s.length >= 2 &&
        ((s.startsWith('"') && s.endsWith('"')) ||
            (s.startsWith("'") && s.endsWith("'")))) {
      s = s.substring(1, s.length - 1).trim();
    }
    if (s.isEmpty) return null;
    final uri = Uri.tryParse(s);
    if (uri == null) return null;

    final List<String> seg;
    if (uri.scheme == 'https' || uri.scheme == 'http') {
      if (uri.host.toLowerCase() != 'music.polyhrome.online') return null;
      seg = uri.pathSegments.where((p) => p.isNotEmpty).toList();
    } else if (uri.scheme == 'polymusic') {
      final host = uri.host;
      final pathSegs = uri.pathSegments.where((p) => p.isNotEmpty).toList();
      if (host.isEmpty || host.toLowerCase() == 'music.polyhrome.online') {
        seg = pathSegs;
      } else {
        seg = [host, ...pathSegs];
      }
    } else {
      return null;
    }

    if (seg.length == 2 && seg[0] == 's') {
      return WinDeepLink(
        uri: uri,
        kind: WinDeepLinkKind.shortTrack,
        code: seg[1],
      );
    }
    if (seg.length == 2 && (seg[0] == 'p' || seg[0] == 'playlist')) {
      return WinDeepLink(
        uri: uri,
        kind: WinDeepLinkKind.playlist,
        code: seg[1],
      );
    }
    if (seg.length == 2 && seg[0] == 'u') {
      return WinDeepLink(
        uri: uri,
        kind: WinDeepLinkKind.profile,
        username: seg[1],
      );
    }
    if (seg.length == 3 && (seg[0] == 't' || seg[0] == 'track')) {
      final source = seg[1];
      if (!const {'youtube', 'soundcloud', 'bandcamp'}.contains(source)) {
        return null;
      }
      final rawId = seg[2];
      String? decodedId;
      if (rawId.startsWith('https://')) {
        decodedId = rawId;
      } else {
        try {
          decodedId = utf8.decode(base64Url.decode(base64Url.normalize(rawId)));
        } catch (_) {
          if (seg[0] == 'track' && source == 'youtube') {
            decodedId = rawId;
          }
        }
      }
      if (decodedId == null || decodedId.isEmpty) return null;
      final q = uri.queryParameters;
      return WinDeepLink(
        uri: uri,
        kind: WinDeepLinkKind.track,
        source: source,
        id: decodedId,
        title: q['t'] ?? q['title'] ?? '',
        artist: q['a'] ?? q['artist'] ?? '',
        artwork: q['i'] ?? q['artwork'],
      );
    }
    return null;
  }

  Future<void> _handleDeepLink(String raw) async {
    final link = parseDeepLink(raw);
    if (link == null) return;
    final hook = onDeepLink;
    if (hook != null) {
      try {
        await hook(link);
      } catch (_) {}
      return;
    }
    await dispatchDeepLink(link);
  }

  Future<void> dispatchDeepLink(WinDeepLink link) async {
    try {
      switch (link.kind) {
        case WinDeepLinkKind.shortTrack:
          final code = link.code;
          if (code == null || code.isEmpty) return;
          final r = await Api.instance.resolveShort(code);
          final t = await trackFromLink(
            source: r['source'] as String,
            id: r['id'] as String,
            title: r['title'] as String? ?? '',
            artist: r['artist'] as String? ?? '',
            artwork: r['artwork'] as String?,
          );
          await audio.playList([t], 0);
        case WinDeepLinkKind.track:
          final source = link.source;
          final id = link.id;
          if (source == null || id == null) return;
          final t = await trackFromLink(
            source: source,
            id: id,
            title: link.title,
            artist: link.artist,
            artwork: link.artwork,
          );
          await audio.playList([t], 0);
        case WinDeepLinkKind.playlist:
          final code = link.code;
          final nav = appNavigatorKey.currentState;
          if (code == null || code.isEmpty) return;
          if (nav == null) {
            pendingDeepLink.value = link;
            return;
          }
          unawaited(
            nav.push(
              MaterialPageRoute<void>(
                builder: (_) => SharedPlaylistPage(code: code),
              ),
            ),
          );
        case WinDeepLinkKind.profile:
          final username = link.username;
          final ctx = appNavigatorKey.currentContext;
          if (username == null || username.isEmpty) return;
          if (ctx == null || !ctx.mounted) {
            pendingDeepLink.value = link;
            return;
          }
          openUserProfile(ctx, username);
      }
    } catch (_) {}
  }

  @visibleForTesting
  void debugResetWindowState() {
    _cancelIdleTimer();
    _lastActivityMs = 0;
    hiddenToTray.value = false;
    windowMinimized.value = false;
    windowMaximized.value = false;
    windowFocused.value = true;
    userIdle.value = false;
  }

  @visibleForTesting
  Future<void> resetForTest() async {
    await _mediaSub?.cancel();
    await _playingSub?.cancel();
    _mediaSub = null;
    _playingSub = null;
    _inited = false;
    _lastTitle = null;
    _lastArtist = null;
    _lastPlaying = null;
    onDeepLink = null;
    closeToTray.value = true;
    globalHotkeys.value = true;
    debugResetWindowState();
    pendingDeepLink.value = null;
    _channel.setMethodCallHandler(null);
  }
}
