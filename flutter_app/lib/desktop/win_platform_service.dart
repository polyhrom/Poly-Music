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
import '../art.dart' show configureArtCache, resolveAllowedLocalArtFilePath, sanitizeRemoteArtUrl;
import '../audio.dart' show opaqueTrackMediaId;
import '../main.dart' show audio;
import '../player_extras.dart' show favoritesVersion;
import '../shared_playlist_page.dart' show SharedPlaylistPage;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../social.dart' show openUserProfile;
import '../src/rust/api/core.dart' show Track, trackFromLink;
import '../src/rust/api/library.dart' show getSetting, setSetting;
import '../sync.dart' show scheduleSync;
import '../ws_client.dart' show WsClient;
import 'desktop_hotkeys.dart';
import 'discord_rpc_service.dart';

enum WinDeepLinkKind { track, shortTrack, playlist, profile }

enum DesktopCloseAction {
  tray('tray'),
  miniPlayer('miniPlayer'),
  quit('quit');

  const DesktopCloseAction(this.wire);
  final String wire;

  static DesktopCloseAction fromWire(String? raw, {bool fallbackTray = true}) {
    switch (raw?.trim()) {
      case 'miniPlayer':
        return DesktopCloseAction.miniPlayer;
      case 'tray':
        return DesktopCloseAction.tray;
      case 'quit':
        return DesktopCloseAction.quit;
      default:
        return fallbackTray ? DesktopCloseAction.tray : DesktopCloseAction.quit;
    }
  }
}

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
  static const String _closeActionKey = 'win_close_action_v1';
  static const String _miniOnTopKey = 'win_mini_on_top_v1';
  static const String _miniGameModeKey = 'win_mini_game_mode_v1';
  static const String _miniOpacityKey = 'win_mini_opacity_v1';
  static const String _globalHotkeysKey = 'win_global_hotkeys';
  static const String _globalHotkeysBindingsKey =
      'win_global_hotkeys_bindings_v1';
  static const Duration idleTimeout = Duration(seconds: 10);

  final ValueNotifier<bool> closeToTray = ValueNotifier<bool>(true);
  final ValueNotifier<DesktopCloseAction> closeAction =
      ValueNotifier<DesktopCloseAction>(DesktopCloseAction.tray);
  final ValueNotifier<bool> miniPlayerActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> miniPlayerAlwaysOnTop = ValueNotifier<bool>(true);
  final ValueNotifier<bool> miniPlayerGameMode = ValueNotifier<bool>(false);
  final ValueNotifier<bool> miniPlayerClickThrough = ValueNotifier<bool>(false);
  final ValueNotifier<double> miniPlayerOpacity = ValueNotifier<double>(0.86);
  final ValueNotifier<bool> globalHotkeys = ValueNotifier<bool>(true);
  final ValueNotifier<Map<GlobalHotkeyAction, DesktopHotkeyCombo?>>
      globalHotkeyBindings =
      ValueNotifier<Map<GlobalHotkeyAction, DesktopHotkeyCombo?>>(
        defaultGlobalHotkeys(),
      );
  final ValueNotifier<Map<GlobalHotkeyAction, bool>> globalHotkeyStatus =
      ValueNotifier<Map<GlobalHotkeyAction, bool>>(const {});
  final ValueNotifier<bool> hiddenToTray = ValueNotifier<bool>(false);
  final ValueNotifier<bool> windowMaximized = ValueNotifier<bool>(false);
  final ValueNotifier<bool> windowMinimized = ValueNotifier<bool>(false);
  final ValueNotifier<bool> windowFocused = ValueNotifier<bool>(true);
  final ValueNotifier<bool> userIdle = ValueNotifier<bool>(false);
  final ValueNotifier<WinDeepLink?> pendingDeepLink =
      ValueNotifier<WinDeepLink?>(null);

  /// Optional override hook for handling parsed deep links in the desktop shell.
  FutureOr<void> Function(WinDeepLink link)? onDeepLink;

  /// Optional hook for executing media/global hotkey actions in DesktopShell
  /// (returns true if handled).
  FutureOr<bool> Function(String action)? onMediaActionHook;

  bool _inited = false;
  bool _hotkeysSuspendedForCapture = false;
  @visibleForTesting
  int debugForegroundRepaintCount = 0;
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration?>? _durationSub;
  int _smtcMetaSeq = 0;
  String? _lastTitle;
  String? _lastArtist;
  String? _lastAlbum;
  String? _lastArtworkUrl;
  String? _lastArtworkPath;
  bool? _lastPlaying;
  bool? _lastStopped;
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

  void _scheduleForegroundRepaint() {
    debugForegroundRepaintCount++;
    try {
      WidgetsBinding.instance.scheduleForcedFrame();
    } catch (_) {}
    if (_isDesktopNative && !_isWidgetTest) {
      unawaited(_invoke<void>('forceRedraw'));
    }
  }

  void _applyWindowStateMap(Map<Object?, Object?> m) {
    final wasVisible = isWindowVisible;
    final wasForeground = isWindowForeground;
    final maxVal = m['maximized'];
    if (maxVal is bool && windowMaximized.value != maxVal) {
      windowMaximized.value = maxVal;
    }
    final minVal = m['minimized'];
    final prevMin = windowMinimized.value;
    if (minVal is bool && prevMin != minVal) {
      windowMinimized.value = minVal;
      if (minVal) {
        _setSkiaCacheBytes(8 * 1024 * 1024);
      } else if (!_isWidgetTest) {
        configureArtCache();
      }
    }
    final focusedVal = m['focused'];
    if (focusedVal is bool && windowFocused.value != focusedVal) {
      windowFocused.value = focusedVal;
    }
    final visibleVal = m['visible'];
    if (hiddenToTray.value &&
        (visibleVal == true || (minVal == false && focusedVal == true))) {
      hiddenToTray.value = false;
      if (!windowMinimized.value && !_isWidgetTest) {
        configureArtCache();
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
    if ((!wasVisible && isWindowVisible) || (!wasForeground && isWindowForeground)) {
      _scheduleForegroundRepaint();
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
    unawaited(DiscordRpcService.instance.init());

    try {
      final legacyTray = (await getSetting(key: _closeToTrayKey)) != '0';
      final rawAction = await getSetting(key: _closeActionKey);
      final parsed =
          DesktopCloseAction.fromWire(rawAction, fallbackTray: legacyTray);
      closeAction.value = parsed;
      closeToTray.value = parsed != DesktopCloseAction.quit;
    } catch (_) {}
    try {
      miniPlayerAlwaysOnTop.value =
          (await getSetting(key: _miniOnTopKey)) != '0';
    } catch (_) {}
    try {
      miniPlayerGameMode.value =
          (await getSetting(key: _miniGameModeKey)) == '1';
    } catch (_) {}
    try {
      final rawOp = double.tryParse((await getSetting(key: _miniOpacityKey)) ?? '');
      if (rawOp != null && rawOp.isFinite) {
        miniPlayerOpacity.value = rawOp.clamp(0.40, 1.0);
      }
    } catch (_) {}
    try {
      globalHotkeys.value = (await getSetting(key: _globalHotkeysKey)) != '0';
    } catch (_) {}
    try {
      final rawBindings = await getSetting(key: _globalHotkeysBindingsKey);
      globalHotkeyBindings.value = decodeGlobalHotkeys(rawBindings);
    } catch (_) {}
    await DesktopLocalHotkeys.instance.ensureLoaded();

    await _invoke<void>('initTray', {'tooltip': 'Poly Music'});
    await _invoke<void>('setCloseToTray', {'enabled': closeToTray.value});
    await _invoke<void>('setCloseAction', {'action': closeAction.value.wire});
    await _syncHotkeysToNative();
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
    // Re-check native window focus once after cold-boot window activation
    // settles so animations never remain paused from an early unfocused probe.
    if (!_isWidgetTest) {
      Timer(const Duration(milliseconds: 650), () {
        unawaited(
          _invoke<Map<Object?, Object?>>('getWindowState').then((st) {
            if (st != null) _applyWindowStateMap(st);
          }),
        );
      });
    }

    try {
      _mediaSub ??= audio.mediaItem.listen((_) => _pushTrayState());
      _playingSub ??=
          audio.player.playingStream.distinct().listen((_) => _pushTrayState());
      _positionSub ??=
          audio.player.positionStream.listen((_) => _pushDiscordRpcOnly());
      _durationSub ??=
          audio.player.durationStream.listen((_) => _pushDiscordRpcOnly());
      _pushTrayState(force: true);
    } catch (_) {
      // `audio` may be uninitialized in isolated widget tests.
    }
  }

  Future<void> setCloseToTray(bool enabled) async {
    await setCloseAction(
      enabled ? DesktopCloseAction.tray : DesktopCloseAction.quit,
    );
  }

  Future<void> setCloseAction(DesktopCloseAction action) async {
    if (!_isDesktopNative) return;
    closeAction.value = action;
    closeToTray.value = action != DesktopCloseAction.quit;
    try {
      await setSetting(key: _closeActionKey, value: action.wire);
      await setSetting(
        key: _closeToTrayKey,
        value: action == DesktopCloseAction.quit ? '0' : '1',
      );
    } catch (_) {}
    await _invoke<void>('setCloseAction', {'action': action.wire});
  }

  Future<void> _pushMiniPlayerNative() async {
    if (!_isDesktopNative) return;
    final active = miniPlayerActive.value;
    final gameMode = miniPlayerGameMode.value;
    final clickThrough = active && gameMode && miniPlayerClickThrough.value;
    if (!clickThrough && miniPlayerClickThrough.value) {
      miniPlayerClickThrough.value = false;
    }
    final opacity = gameMode ? miniPlayerOpacity.value.clamp(0.40, 1.0) : 1.0;
    await _invoke<void>('setMiniPlayerMode', {
      'enabled': active,
      'alwaysOnTop': miniPlayerAlwaysOnTop.value,
      'clickThrough': clickThrough,
      'opacity': opacity,
      'width': gameMode ? 332 : 364,
      'height': gameMode ? 76 : 104,
    });
  }

  Future<void> setMiniPlayerMode(bool enabled) async {
    if (!_isDesktopNative) return;
    if (!enabled) {
      miniPlayerClickThrough.value = false;
    }
    if (miniPlayerActive.value != enabled) {
      miniPlayerActive.value = enabled;
    }
    if (enabled && hiddenToTray.value) {
      hiddenToTray.value = false;
    }
    await _pushMiniPlayerNative();
    _scheduleForegroundRepaint();
  }

  Future<void> toggleMiniPlayer() =>
      setMiniPlayerMode(!miniPlayerActive.value);

  Future<void> setMiniPlayerAlwaysOnTop(bool enabled) async {
    if (miniPlayerAlwaysOnTop.value != enabled) {
      miniPlayerAlwaysOnTop.value = enabled;
    }
    try {
      await setSetting(key: _miniOnTopKey, value: enabled ? '1' : '0');
    } catch (_) {}
    if (miniPlayerActive.value) {
      await _pushMiniPlayerNative();
    }
  }

  Future<void> setMiniPlayerGameMode(bool enabled) async {
    if (miniPlayerGameMode.value != enabled) {
      miniPlayerGameMode.value = enabled;
    }
    if (!enabled && miniPlayerClickThrough.value) {
      miniPlayerClickThrough.value = false;
    }
    try {
      await setSetting(key: _miniGameModeKey, value: enabled ? '1' : '0');
    } catch (_) {}
    if (miniPlayerActive.value) {
      await _pushMiniPlayerNative();
    }
  }

  Future<void> setMiniPlayerClickThrough(bool enabled) async {
    if (!miniPlayerActive.value) return;
    if (enabled && !miniPlayerGameMode.value) {
      miniPlayerGameMode.value = true;
    }
    if (miniPlayerClickThrough.value != enabled) {
      miniPlayerClickThrough.value = enabled;
    }
    await _pushMiniPlayerNative();
  }

  Future<void> toggleMiniPlayerClickThrough() async {
    if (!miniPlayerActive.value) {
      miniPlayerGameMode.value = true;
      miniPlayerActive.value = true;
      miniPlayerClickThrough.value = true;
      await _pushMiniPlayerNative();
      return;
    }
    await setMiniPlayerClickThrough(!miniPlayerClickThrough.value);
  }

  Future<void> setMiniPlayerOpacity(double value) async {
    final clamped = value.clamp(0.40, 1.0);
    if ((miniPlayerOpacity.value - clamped).abs() > 0.005) {
      miniPlayerOpacity.value = clamped;
    }
    try {
      await setSetting(
        key: _miniOpacityKey,
        value: clamped.toStringAsFixed(2),
      );
    } catch (_) {}
    if (miniPlayerActive.value && miniPlayerGameMode.value) {
      await _pushMiniPlayerNative();
    }
  }

  Future<Map<GlobalHotkeyAction, bool>> _syncHotkeysToNative() async {
    if (!_isDesktopNative) return const {};
    final enabled = globalHotkeys.value && !_hotkeysSuspendedForCapture;
    final payload = enabled
        ? toNativeGlobalBindingsPayload(globalHotkeyBindings.value)
        : const <Map<String, Object>>[];
    final raw = await _invoke<Object?>('registerHotkeys', {
      'enabled': enabled,
      'bindings': payload,
    });
    if (!enabled) {
      if (!_hotkeysSuspendedForCapture) {
        globalHotkeyStatus.value = const {};
      }
      return const {};
    }
    final status = parseNativeHotkeyStatus(raw);
    globalHotkeyStatus.value = status;
    return status;
  }

  Future<void> setGlobalHotkeys(bool enabled) async {
    if (globalHotkeys.value != enabled) {
      globalHotkeys.value = enabled;
    }
    try {
      await setSetting(key: _globalHotkeysKey, value: enabled ? '1' : '0');
    } catch (_) {}
    await _syncHotkeysToNative();
  }

  Future<Map<GlobalHotkeyAction, bool>> setGlobalHotkeyBinding(
    GlobalHotkeyAction action,
    DesktopHotkeyCombo? combo,
  ) async {
    final next =
        Map<GlobalHotkeyAction, DesktopHotkeyCombo?>.of(globalHotkeyBindings.value);
    if (combo != null) {
      for (final other in GlobalHotkeyAction.values) {
        if (other != action && next[other] == combo) {
          next[other] = null;
        }
      }
    }
    next[action] = combo;
    globalHotkeyBindings.value = next;
    try {
      await setSetting(
        key: _globalHotkeysBindingsKey,
        value: encodeGlobalHotkeys(next),
      );
    } catch (_) {}
    return _syncHotkeysToNative();
  }

  Future<Map<GlobalHotkeyAction, bool>> resetGlobalHotkeyBindings() async {
    final defaults = defaultGlobalHotkeys();
    globalHotkeyBindings.value = defaults;
    try {
      await setSetting(
        key: _globalHotkeysBindingsKey,
        value: encodeGlobalHotkeys(defaults),
      );
    } catch (_) {}
    return _syncHotkeysToNative();
  }

  /// Temporarily unregisters native Win32 global hotkeys while the user is
  /// recording a new key combo inside the Keybinds dialog so existing combos
  /// do not get intercepted by Windows before reaching Flutter.
  Future<void> suspendGlobalHotkeysForCapture(bool suspended) async {
    if (_hotkeysSuspendedForCapture == suspended) return;
    _hotkeysSuspendedForCapture = suspended;
    await _syncHotkeysToNative();
  }

  Future<void> updateSmtcMetadata({
    required String title,
    required String artist,
    String album = '',
    String artworkUrl = '',
    String artworkPath = '',
  }) async {
    if (!_isDesktopNative) return;
    await _invoke<void>('updateSmtcMetadata', {
      'title': title,
      'artist': artist,
      'album': album,
      'artworkUrl': artworkUrl,
      'artworkPath': artworkPath,
    });
  }

  Future<void> updateSmtcPlaybackState({
    required bool playing,
    bool stopped = false,
  }) async {
    if (!_isDesktopNative) return;
    await _invoke<void>('updateSmtcPlaybackState', {
      'playing': playing,
      'stopped': stopped,
    });
  }

  /// Synchronizes tray tooltip, Windows SMTC metadata/playback state, and
  /// desktop Discord Rich Presence from the active [MediaItem] and playing flag.
  void syncMediaState({
    MediaItem? item,
    required bool playing,
    bool force = false,
    String? source,
    String? trackId,
    Duration? position,
    Duration? duration,
  }) {
    if (!_isDesktopNative) return;
    final title = item?.title ?? '';
    final artist = item?.artist ?? '';
    final album = item?.album ?? '';
    var artworkUrl = '';
    var artworkPath = '';
    String? rawFileArtUri;
    final artUri = item?.artUri;
    if (artUri != null) {
      final scheme = artUri.scheme.toLowerCase();
      if (scheme == 'file') {
        // Block UNC file://host/share before touching the filesystem.
        if (artUri.host.isEmpty) {
          rawFileArtUri = artUri.toString();
        }
      } else if (scheme == 'https' || scheme == 'http') {
        artworkUrl = sanitizeRemoteArtUrl(artUri.toString()) ?? '';
      }
    }
    final stopped = !playing && title.isEmpty && artist.isEmpty;
    final effectiveArtKey = rawFileArtUri ?? '';

    final trayChanged = force ||
        title != _lastTitle ||
        artist != _lastArtist ||
        playing != _lastPlaying;
    final metaChanged = force ||
        title != _lastTitle ||
        artist != _lastArtist ||
        album != _lastAlbum ||
        artworkUrl != _lastArtworkUrl ||
        effectiveArtKey != _lastArtworkPath;
    final stateChanged =
        force || playing != _lastPlaying || stopped != _lastStopped;

    _lastTitle = title;
    _lastArtist = artist;
    _lastAlbum = album;
    _lastArtworkUrl = artworkUrl;
    _lastArtworkPath = effectiveArtKey;
    _lastPlaying = playing;
    _lastStopped = stopped;

    if (trayChanged) {
      unawaited(_invoke<void>('updateTrayState', {
        'title': title,
        'artist': artist,
        'playing': playing,
      }));
    }
    if (metaChanged) {
      final metaSeq = ++_smtcMetaSeq;
      if (rawFileArtUri != null) {
        final fileUri = rawFileArtUri;
        unawaited(() async {
          final safePath = await resolveAllowedLocalArtFilePath(fileUri);
          if (metaSeq != _smtcMetaSeq) return;
          await updateSmtcMetadata(
            title: title,
            artist: artist,
            album: album,
            artworkUrl: '',
            artworkPath: safePath ?? '',
          );
        }());
      } else {
        unawaited(updateSmtcMetadata(
          title: title,
          artist: artist,
          album: album,
          artworkUrl: artworkUrl,
          artworkPath: artworkPath,
        ));
      }
    }
    if (stateChanged) {
      unawaited(updateSmtcPlaybackState(
        playing: playing,
        stopped: stopped,
      ));
    }

    _syncDiscordRpc(
      item: item,
      playing: playing,
      source: source,
      trackId: trackId,
      position: position,
      duration: duration,
      sanitizedArtworkUrl: artworkUrl,
    );
  }

  void _syncDiscordRpc({
    required MediaItem? item,
    required bool playing,
    String? source,
    String? trackId,
    Duration? position,
    Duration? duration,
    String? sanitizedArtworkUrl,
  }) {
    if (!_isDesktopNative) return;
    Track? curTrack;
    Duration? audioPos;
    Duration? audioDur;
    try {
      curTrack = audio.current;
      audioPos = audio.player.position;
      audioDur = audio.player.duration;
    } catch (_) {}

    if (item == null) {
      if (source == null && trackId == null) {
        DiscordRpcService.instance.syncTrackState(
          title: '',
          artist: '',
          source: '',
          id: '',
          artwork: null,
          playing: false,
          position: Duration.zero,
          duration: Duration.zero,
          proxyUrlHint: curTrack?.url,
        );
        return;
      }
    }

    final title = item?.title ?? '';
    final artist = item?.artist ?? '';
    final matchesCurrent = curTrack != null &&
        item != null &&
        (item.id == opaqueTrackMediaId(curTrack) ||
            (curTrack.url.isNotEmpty && item.id == curTrack.url) ||
            (item.title == curTrack.title &&
                (item.artist ?? '') == curTrack.artist));

    final extraSource = item?.extras?['source'];
    final extraId = item?.extras?['id'];
    final resolvedSource = source ??
        (extraSource is String ? extraSource : null) ??
        (matchesCurrent ? curTrack.source : '');
    final resolvedId = trackId ??
        (extraId is String ? extraId : null) ??
        (matchesCurrent ? curTrack.id : '');
    final resolvedArtwork = (sanitizedArtworkUrl != null &&
            sanitizedArtworkUrl.isNotEmpty)
        ? sanitizedArtworkUrl
        : (item?.artUri?.toString() ??
            (matchesCurrent ? curTrack.artwork : null));
    final resolvedPosition =
        position ?? (matchesCurrent ? (audioPos ?? Duration.zero) : Duration.zero);
    final resolvedDuration = duration ??
        (matchesCurrent ? audioDur : null) ??
        item?.duration ??
        (matchesCurrent &&
                curTrack.durationSec.isFinite &&
                curTrack.durationSec > 0
            ? Duration(milliseconds: (curTrack.durationSec * 1000).round())
            : Duration.zero);
    final proxyHint = (item != null && item.id.startsWith('http://127.0.0.1:'))
        ? item.id
        : curTrack?.url;

    DiscordRpcService.instance.syncTrackState(
      title: title,
      artist: artist,
      source: resolvedSource,
      id: resolvedId,
      artwork: resolvedArtwork,
      playing: playing,
      position: resolvedPosition,
      duration: resolvedDuration,
      proxyUrlHint: proxyHint,
    );
  }

  void _pushDiscordRpcOnly() {
    if (!_isDesktopNative) return;
    MediaItem? item;
    var playing = false;
    try {
      item = audio.mediaItem.valueOrNull;
      playing = audio.player.playing;
    } catch (_) {
      return;
    }
    _syncDiscordRpc(item: item, playing: playing);
  }

  void dispose() {
    unawaited(_mediaSub?.cancel());
    unawaited(_playingSub?.cancel());
    unawaited(_positionSub?.cancel());
    unawaited(_durationSub?.cancel());
    _mediaSub = null;
    _playingSub = null;
    _positionSub = null;
    _durationSub = null;
    _cancelIdleTimer();
    unawaited(DiscordRpcService.instance.clear());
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
    unawaited(DiscordRpcService.instance.clear());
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

  /// Updates the native Windows taskbar AppUserModelID/RelaunchCommand and
  /// repairs any stale taskbar/Start Menu/Desktop `.lnk` shortcuts that point
  /// to ephemeral extracted `runtime/v-*` or `ota_update` binaries.
  Future<void> syncTaskbarShortcuts(String launcherPath) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    if (launcherPath.trim().isEmpty) return;
    await _invoke<void>('syncTaskbarShortcuts', {
      'launcherPath': launcherPath.trim(),
    });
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
    syncMediaState(item: item, playing: playing, force: force);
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
        if (!_isWidgetTest) {
          configureArtCache();
        }
        if (!wasForeground && isWindowForeground && !_isWidgetTest) {
          WsClient.instance.notifyForegroundActivity();
        }
        _scheduleForegroundRepaint();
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
      case 'onCloseToMiniPlayer':
        unawaited(setMiniPlayerMode(true));
        return null;
      case 'onMiniPlayerChanged':
        final active = switch (call.arguments) {
          final bool b => b,
          final Map m => m['active'] == true || m['enabled'] == true,
          _ => false,
        };
        if (!active) {
          miniPlayerClickThrough.value = false;
        }
        if (miniPlayerActive.value != active) {
          miniPlayerActive.value = active;
        }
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
    final hook = onMediaActionHook;
    if (hook != null) {
      try {
        final handled = await hook(action);
        if (handled) return;
      } catch (_) {}
    }
    try {
      switch (action) {
        case 'playPause':
          if (audio.player.playing) {
            await audio.pause();
          } else {
            await audio.play();
          }
        case 'play':
          await audio.play();
        case 'pause':
          await audio.pause();
        case 'next':
        case 'nextTrack':
          await audio.skipToNext();
        case 'previous':
        case 'prevTrack':
          await audio.skipToPrevious();
        case 'stop':
          await audio.stop();
        case 'volumeUp':
          final nextUp = (audio.masterVolume.value + 0.05).clamp(0.0, 1.0);
          await audio.setMasterVolume(nextUp);
        case 'volumeDown':
          final nextDown = (audio.masterVolume.value - 0.05).clamp(0.0, 1.0);
          await audio.setMasterVolume(nextDown);
        case 'mute':
          await audio.toggleMute();
        case 'likeTrack':
          final cur = audio.current;
          if (cur != null) {
            await toggleTrackFavoriteWithWave(cur);
            favoritesVersion.value++;
            scheduleSync();
          }
        case 'toggleMiniPlayer':
          await toggleMiniPlayer();
        case 'toggleMiniPlayerClickThrough':
          await toggleMiniPlayerClickThrough();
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
    if (uri.scheme == 'https') {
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
      if (!const {'youtube', 'soundcloud', 'bandcamp', 'spotify'}.contains(source)) {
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
    // On desktop native (Windows/Linux), never fall through to mobile Navigator
    // routes before DesktopShell mounts its `onDeepLink` hook (prevents pushing
    // mobile routes onto AuthPage during cold-start / `_setSession` races).
    if (_isDesktopNative ||
        !Api.instance.signedIn ||
        Api.instance.account.value == null ||
        appNavigatorKey.currentState == null) {
      pendingDeepLink.value = link;
      return;
    }
    await dispatchDeepLink(link);
  }

  Future<void> dispatchDeepLink(WinDeepLink link) async {
    if (!Api.instance.signedIn || Api.instance.account.value == null) {
      pendingDeepLink.value = link;
      return;
    }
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
            artwork: sanitizeRemoteArtUrl(r['artwork'] as String?),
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
            artwork: sanitizeRemoteArtUrl(link.artwork),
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
    await _positionSub?.cancel();
    await _durationSub?.cancel();
    _mediaSub = null;
    _playingSub = null;
    _positionSub = null;
    _durationSub = null;
    _inited = false;
    // ignore: invalid_use_of_visible_for_testing_member
    DiscordRpcService.instance.resetForTest();
    _hotkeysSuspendedForCapture = false;
    _lastTitle = null;
    _lastArtist = null;
    _lastAlbum = null;
    _lastArtworkUrl = null;
    _lastArtworkPath = null;
    _lastPlaying = null;
    _lastStopped = null;
    onDeepLink = null;
    onMediaActionHook = null;
    closeToTray.value = true;
    closeAction.value = DesktopCloseAction.tray;
    miniPlayerActive.value = false;
    miniPlayerAlwaysOnTop.value = true;
    miniPlayerGameMode.value = false;
    miniPlayerClickThrough.value = false;
    miniPlayerOpacity.value = 0.86;
    globalHotkeys.value = true;
    globalHotkeyBindings.value = defaultGlobalHotkeys();
    globalHotkeyStatus.value = const {};
    debugResetWindowState();
    pendingDeepLink.value = null;
    _channel.setMethodCallHandler(null);
  }
}
