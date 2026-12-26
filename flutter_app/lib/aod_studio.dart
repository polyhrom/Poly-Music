// Minimalist Poly Music Always-On Display (AOD) Suite:
// - Layer A: AodStudioPage customizer + pure #000000 OLED AodScreen
//   with Smart Pixels (physical-pixel checkerboard & neighboring-pixel phase shift),
//   subtle micro-walk, proximity pocket blackout, and Auto-AOD on Screen Off.
// - Layer B: Native DreamService sync.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';

import 'api.dart';
import 'app_icon.dart' show iconColor, iconStyle;
import 'art.dart';
import 'avatar.dart' show AccountAvatar;
import 'i18n.dart';
import 'lyric_hit.dart'
    show
        LyricsData,
        effectiveLyricPositionSec,
        fetchLyricsWithFallback,
        getLyricsOffset,
        getLyricsTempo,
        lyricsRevision,
        lyricsTrackKey,
        peekCachedLyrics,
        peekLyricsOffset,
        peekLyricsTempo;
import 'main.dart' show audio;
import 'player_extras.dart' show PillSwitch, favoritesVersion;
import 'settings_page.dart' show SettingsGroup, SettingsIcon, settingsDivider, tick;
import 'smart_wave.dart' show smartWave, toggleTrackFavoriteWithWave, waveStreak;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart' show LyricLine, Stats, getSetting, isFavorite, setSetting, stats;
import 'theme.dart' show resolveAccentColor, themeAccent, wallpaperSeed;
import 'wave_sheet.dart' show StreakFireIcon;

/// Root Navigator key wired into `MaterialApp` so Auto-AOD can push [AodScreen] cleanly.
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

const String _aodConfigSettingKey = 'poly_aod_config_v1';

enum AodMode {
  dotMatrix,
  zoetropeVinyl,
  track,
  logo,
  combo,
  profile;

  String get id => name;

  static AodMode fromId(String? v) =>
      AodMode.values.firstWhere((e) => e.name == v, orElse: () => AodMode.dotMatrix);
}

enum AodLogoVariant {
  classic,
  pulse,
  prism;

  String get id => name;

  static AodLogoVariant fromId(String? v) =>
      AodLogoVariant.values.firstWhere((e) => e.name == v, orElse: () => AodLogoVariant.classic);
}

enum AodTint {
  theme,
  cover,
  mono,
  violet,
  cyan,
  emerald,
  amber,
  rose;

  String get id => name;

  static AodTint fromId(String? v) =>
      AodTint.values.firstWhere((e) => e.name == v, orElse: () => AodTint.theme);
}

/// crDroid-style Smart Pixels OLED burn-in & power protection:
/// turns off a repeating physical-pixel sub-grid (#000000) and periodically shifts
/// the phase across neighboring physical pixels so every subpixel rests evenly.
enum AodSmartPixels {
  off(0),
  light25(25),
  balanced50(50),
  max75(75);

  const AodSmartPixels(this.percentOff);
  final int percentOff;

  String get id => name;

  static AodSmartPixels fromId(String? v) => AodSmartPixels.values.firstWhere(
        (e) => e.name == v,
        orElse: () => AodSmartPixels.balanced50,
      );
}

/// Pure function for crDroid-style physical-pixel masking at integer pixel `(x, y)`
/// and neighboring-pixel rotation `phaseStep` (`0..3` -> `(0,0), (1,0), (1,1), (0,1)`).
bool shouldMaskSmartPixel(AodSmartPixels mode, int phaseStep, int x, int y) {
  if (mode == AodSmartPixels.off) return false;
  final step = phaseStep & 3;
  final dx = (step == 1 || step == 2) ? 1 : 0;
  final dy = (step == 2 || step == 3) ? 1 : 0;
  return switch (mode) {
    AodSmartPixels.off => false,
    AodSmartPixels.light25 => ((x + dx) & 1) == 0 && ((y + dy) & 1) == 0,
    AodSmartPixels.balanced50 => ((x + y + (step & 1)) & 1) == 0,
    AodSmartPixels.max75 => !(((x + dx) & 1) == 0 && ((y + dy) & 1) == 0),
  };
}

@immutable
class AodConfig {
  const AodConfig({
    this.mode = AodMode.dotMatrix,
    this.logoVariant = AodLogoVariant.classic,
    this.tint = AodTint.theme,
    this.smartPixels = AodSmartPixels.balanced50,
    this.showClock = true,
    this.showLyrics = true,
    this.showControls = false,
    this.vinylCoverInTrack = false,
    this.brightness = 0.12,
    this.autoScreenOff = false,
    this.autoChargingOnly = false,
    this.statusBadge = '',
  });

  final AodMode mode;
  final AodLogoVariant logoVariant;
  final AodTint tint;
  final AodSmartPixels smartPixels;
  final bool showClock;
  final bool showLyrics;
  final bool showControls;
  final bool vinylCoverInTrack;
  final double brightness;
  final bool autoScreenOff;
  final bool autoChargingOnly;
  final String statusBadge;

  AodConfig copyWith({
    AodMode? mode,
    AodLogoVariant? logoVariant,
    AodTint? tint,
    AodSmartPixels? smartPixels,
    bool? showClock,
    bool? showLyrics,
    bool? showControls,
    bool? vinylCoverInTrack,
    double? brightness,
    bool? autoScreenOff,
    bool? autoChargingOnly,
    String? statusBadge,
  }) =>
      AodConfig(
        mode: mode ?? this.mode,
        logoVariant: logoVariant ?? this.logoVariant,
        tint: tint ?? this.tint,
        smartPixels: smartPixels ?? this.smartPixels,
        showClock: showClock ?? this.showClock,
        showLyrics: showLyrics ?? this.showLyrics,
        showControls: showControls ?? this.showControls,
        vinylCoverInTrack: vinylCoverInTrack ?? this.vinylCoverInTrack,
        brightness: (brightness ?? this.brightness).clamp(0.05, 0.25),
        autoScreenOff: autoScreenOff ?? this.autoScreenOff,
        autoChargingOnly: autoChargingOnly ?? this.autoChargingOnly,
        statusBadge: statusBadge ?? this.statusBadge,
      );

  Map<String, dynamic> toJson() => {
        'mode': mode.id,
        'logoVariant': logoVariant.id,
        'tint': tint.id,
        'smartPixels': smartPixels.id,
        'showClock': showClock,
        'showLyrics': showLyrics,
        'showControls': showControls,
        'vinylCoverInTrack': vinylCoverInTrack,
        'brightness': brightness,
        'autoScreenOff': autoScreenOff,
        'autoChargingOnly': autoChargingOnly,
        'statusBadge': statusBadge,
      };

  factory AodConfig.fromJson(Map<String, dynamic> j) => AodConfig(
        mode: AodMode.fromId(j['mode'] as String?),
        logoVariant: AodLogoVariant.fromId(j['logoVariant'] as String?),
        tint: AodTint.fromId(j['tint'] as String?),
        smartPixels: AodSmartPixels.fromId(j['smartPixels'] as String?),
        showClock: j['showClock'] is bool ? j['showClock'] as bool : true,
        showLyrics: j['showLyrics'] is bool ? j['showLyrics'] as bool : true,
        showControls: j['showControls'] is bool ? j['showControls'] as bool : false,
        vinylCoverInTrack: j['vinylCoverInTrack'] == true,
        brightness: ((j['brightness'] as num?)?.toDouble() ?? 0.12).clamp(0.05, 0.25),
        autoScreenOff: j['autoScreenOff'] == true,
        autoChargingOnly: j['autoChargingOnly'] == true,
        statusBadge: (j['statusBadge'] as String? ?? '').trim(),
      );
}

String aodModeLabel(AodMode m) => switch (m) {
      AodMode.dotMatrix => tr('Глаз Poly'),
      AodMode.zoetropeVinyl => tr('Пластинка'),
      AodMode.track => tr('Плеер'),
      AodMode.logo => tr('Знак Poly'),
      AodMode.combo => tr('Часы и трек'),
      AodMode.profile => tr('Профиль'),
    };

String aodModeSubtitle(AodMode m) => switch (m) {
      AodMode.dotMatrix => tr('Точечный глазик и надпись на чистом чёрном'),
      AodMode.zoetropeVinyl => tr('Минималистичная пластинка с обложкой'),
      AodMode.track => tr('Обложка, тонкий прогресс и название'),
      AodMode.logo => tr('Тонкие часы и чистый символ Poly'),
      AodMode.combo => tr('Крупное время и компактная строка трека'),
      AodMode.profile => tr('Аватар, статус и текущий трек'),
    };

String aodLogoVariantLabel(AodLogoVariant v) => switch (v) {
      AodLogoVariant.classic => tr('Эхо'),
      AodLogoVariant.pulse => tr('Ритм'),
      AodLogoVariant.prism => tr('Тон'),
    };

String aodTintLabel(AodTint t) => switch (t) {
      AodTint.theme => tr('Цвет темы'),
      AodTint.cover => tr('Под обложку'),
      AodTint.mono => tr('Монохром'),
      AodTint.violet => tr('Фиолетовый'),
      AodTint.cyan => tr('Голубой'),
      AodTint.emerald => tr('Изумруд'),
      AodTint.amber => tr('Янтарный'),
      AodTint.rose => tr('Розовый'),
    };

String aodSmartPixelsLabel(AodSmartPixels s) => switch (s) {
      AodSmartPixels.off => tr('Выкл'),
      AodSmartPixels.light25 => '25%',
      AodSmartPixels.balanced50 => '50%',
      AodSmartPixels.max75 => '75%',
    };

Color resolveAodTintColor(AodTint tint, {Color? coverColor}) {
  final baseSeed = themeAccent.value == 'system' && wallpaperSeed != null
      ? wallpaperSeed!
      : resolveAccentColor(themeAccent.value);
  return switch (tint) {
    AodTint.theme => ColorScheme.fromSeed(
        seedColor: baseSeed,
        brightness: Brightness.dark,
        dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
      ).primary,
    AodTint.cover => ColorScheme.fromSeed(
        seedColor: coverColor ?? baseSeed,
        brightness: Brightness.dark,
        dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
      ).primary,
    AodTint.mono => Colors.white,
    AodTint.violet => const Color(0xFFCBBEFF),
    AodTint.cyan => const Color(0xFF8AD5FF),
    AodTint.emerald => const Color(0xFF7FDCA4),
    AodTint.amber => const Color(0xFFFFD580),
    AodTint.rose => const Color(0xFFFFB2C4),
  };
}

bool _isFlutterTestEnv() =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

/// Coordinates SQLite config persistence, native `SharedPreferences("poly_aod_state")`
/// synchronization, cover/avatar local PNG rendering, widget transport actions, and Auto-AOD wake.
class AodService {
  AodService._();
  static final AodService instance = AodService._();

  static const MethodChannel _channel = MethodChannel('poly/aod');
  static const EventChannel proximityChannel = EventChannel('poly/aod_proximity');

  final ValueNotifier<AodConfig> config = ValueNotifier(const AodConfig());
  final ValueNotifier<Color?> coverAccent = ValueNotifier(null);
  final ValueNotifier<ui.Image?> coverImage = ValueNotifier(null);
  final ValueNotifier<Stats?> cachedStats = ValueNotifier(null);
  final ValueNotifier<bool> currentTrackLiked = ValueNotifier(false);
  final ValueNotifier<(LyricsData?, double, double)> activeLyrics =
      ValueNotifier((null, 0.0, 1.0));

  Future<void>? _initFuture;
  int _configRev = 0;
  bool _aodOpen = false;
  PageRoute<void>? _activeAodRoute;
  String? _filesDir;
  String? _renderedCoverUrl;
  String? _renderedAvatarUrl;
  String? _lyricsKey;
  String _lastSyncedLyric1 = '';
  Timer? _syncDebounce;

  bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android && !_isFlutterTestEnv();

  Future<void> init() => _initFuture ??= _initImpl();

  Future<void> _initImpl() async {
    final revBeforeLoad = _configRev;
    try {
      final raw = await getSetting(key: _aodConfigSettingKey);
      if (_configRev == revBeforeLoad && raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          config.value = AodConfig.fromJson(Map<String, dynamic>.from(decoded));
          // «Пластинка» и «Профиль» убраны из выбора — переводим на «Глаз Poly».
          if (config.value.mode == AodMode.zoetropeVinyl || config.value.mode == AodMode.profile) {
            config.value = config.value.copyWith(mode: AodMode.dotMatrix);
          }
        }
      }
    } catch (_) {}

    if (isAndroid) {
      _channel.setMethodCallHandler(_handleNativeCall);
      try {
        final caps = await getCapabilities();
        _filesDir = caps['filesDir'] as String?;
        final pendingCmd = caps['pendingWidgetCmd'] as String?;
        if (pendingCmd != null && pendingCmd.isNotEmpty) {
          unawaited(_executeWidgetCommand(pendingCmd));
        }
        if (caps['pendingAutoAod'] == true) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (config.value.autoScreenOff &&
                audio.player.playing &&
                Api.instance.signedIn) {
              if (!openAodScreen()) {
                unawaited(exitHardwareAod());
              }
            } else {
              unawaited(exitHardwareAod());
            }
          });
        }
      } catch (_) {}
    }

    unawaited(_refreshStats());
    unawaited(_refreshTrackSideEffects(audio.current));
    unawaited(_refreshAvatarFile(Api.instance.account.value?.avatarUrl));

    audio.mediaItem.listen((_) {
      unawaited(_refreshTrackSideEffects(audio.current));
      _scheduleNativeSync();
    });
    audio.player.playingStream.distinct().listen((playing) {
      if (playing) unawaited(_refreshStats());
      _scheduleNativeSync();
    });
    audio.player.positionStream.listen((pos) {
      final (lData, off, tempo) = activeLyrics.value;
      if (lData != null && lData.synced.isNotEmpty) {
        final eff = effectiveLyricPositionSec(
          pos.inMilliseconds / 1000.0,
          offsetSec: off,
          tempo: tempo,
          leadSec: 0.20,
        );
        final (l1, _) = currentLyricPair(lData.synced, eff);
        if (l1 != _lastSyncedLyric1) {
          _lastSyncedLyric1 = l1;
          _scheduleNativeSync();
        }
      }
    });
    favoritesVersion.addListener(() {
      unawaited(_refreshLiked(audio.current));
    });
    lyricsRevision.addListener(() {
      _lyricsKey = null;
      unawaited(_refreshLyrics(audio.current));
    });
    Api.instance.account.addListener(() {
      cachedStats.value = null;
      currentTrackLiked.value = false;
      if (Api.instance.account.value == null || !Api.instance.signedIn) {
        unawaited(clearNativeState());
        return;
      }
      unawaited(_refreshAvatarFile(Api.instance.account.value?.avatarUrl));
      unawaited(_refreshStats());
      unawaited(_refreshLiked(audio.current));
      _scheduleNativeSync();
    });
    for (final n in <Listenable>[waveStreak, themeAccent, iconStyle, iconColor, appLang]) {
      n.addListener(_scheduleNativeSync);
    }

    _scheduleNativeSync();
  }

  Future<void> updateConfig(AodConfig next) async {
    _configRev++;
    config.value = next;
    try {
      await setSetting(key: _aodConfigSettingKey, value: jsonEncode(next.toJson()));
    } catch (_) {}
    _scheduleNativeSync();
  }

  Future<Map<String, dynamic>> getCapabilities() async {
    if (!isAndroid) {
      return const {
        'canDrawOverlays': true,
        'canPinWidget': false,
        'widgetCount': 0,
      };
    }
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('getCapabilities');
      if (res != null) {
        _filesDir = (res['filesDir'] as String?) ?? _filesDir;
        return res;
      }
    } catch (_) {}
    return const {
      'canDrawOverlays': false,
      'canPinWidget': false,
      'widgetCount': 0,
    };
  }

  Future<void> enterHardwareAod(double brightness) async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod('enterAodMode', {'brightness': brightness});
    } catch (_) {}
  }

  Future<void> setHardwareBrightness(double brightness) async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod('setAodBrightness', {'brightness': brightness});
    } catch (_) {}
  }

  Future<void> exitHardwareAod() async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod('exitAodMode');
    } catch (_) {}
  }

  Future<void> clearNativeState() async {
    _syncDebounce?.cancel();
    _syncDebounce = null;
    cachedStats.value = null;
    currentTrackLiked.value = false;
    activeLyrics.value = (null, 0.0, 0.0);
    _lyricsKey = null;
    _lastSyncedLyric1 = '';
    _renderedCoverUrl = null;
    _renderedAvatarUrl = null;
    coverAccent.value = null;
    _setCoverImage(null);
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod('clearAodState');
    } catch (_) {}
  }

  Future<bool> requestOverlayPermission() async {
    if (!isAndroid) return false;
    try {
      return (await _channel.invokeMethod<bool>('requestOverlayPermission')) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openDreamSettings() async {
    if (!isAndroid) return false;
    try {
      return (await _channel.invokeMethod<bool>('openDreamSettings')) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openDisplaySettings() async {
    if (!isAndroid) return false;
    try {
      return (await _channel.invokeMethod<bool>('openDisplaySettings')) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestPinWidget() async {
    if (!isAndroid) return false;
    try {
      await syncToNativeNow();
      return (await _channel.invokeMethod<bool>('requestPinWidget')) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<String?> saveAodImage(Uint8List pngBytes, {required String fileName}) async {
    if (!isAndroid) return null;
    return _channel.invokeMethod<String>('saveAodImage', {
      'bytes': pngBytes,
      'fileName': fileName,
    });
  }

  bool openAodScreen([BuildContext? context]) {
    if (_aodOpen) return true;
    final nav = (context != null ? Navigator.maybeOf(context, rootNavigator: true) : null) ??
        appNavigatorKey.currentState;
    if (nav == null) return false;
    _aodOpen = true;
    final route = PageRouteBuilder<void>(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 240),
      reverseTransitionDuration: const Duration(milliseconds: 200),
      pageBuilder: (_, _, _) => const AodScreen(),
      transitionsBuilder: (_, anim, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: anim, curve: Curves.easeOutCubic),
        child: child,
      ),
    );
    _activeAodRoute = route;
    nav.push<void>(route).whenComplete(() {
      if (identical(_activeAodRoute, route)) {
        _activeAodRoute = null;
      }
      _aodOpen = false;
    });
    return true;
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onScreenOffTrigger':
        if (config.value.autoScreenOff &&
            audio.player.playing &&
            Api.instance.signedIn &&
            !_aodOpen) {
          if (openAodScreen()) {
            return true;
          }
        }
        if (!_aodOpen) {
          // Immediately clear setShowWhenLocked(true) when AOD is declined so
          // authenticated Shell is never exposed over Keyguard.
          await exitHardwareAod();
          return false;
        }
        return true;
      case 'onExitAodTrigger':
        await exitHardwareAod();
        final route = _activeAodRoute;
        final nav = appNavigatorKey.currentState;
        if (route != null && nav != null && route.isActive) {
          nav.removeRoute(route);
        } else if (_aodOpen && nav != null) {
          nav.maybePop();
        }
        return true;
      case 'onWidgetAction':
        final args = call.arguments;
        final cmd = args is Map ? args['cmd'] as String? : null;
        if (cmd != null) {
          await _executeWidgetCommand(cmd);
        }
        return true;
    }
    return null;
  }

  Future<void> _executeWidgetCommand(String cmd) async {
    try {
      switch (cmd) {
        case 'prev':
          await audio.skipToPrevious();
        case 'next':
          await audio.skipToNext();
        case 'play_pause':
          if (audio.player.playing) {
            await audio.pause();
          } else if (audio.current != null) {
            await audio.play();
          } else {
            final list = await smartWave();
            if (list.isNotEmpty) {
              await audio.playList(list, 0, more: smartWave, wave: true);
            }
          }
        case 'like':
          final cur = audio.current;
          if (cur != null) {
            final liked = await toggleTrackFavoriteWithWave(cur);
            currentTrackLiked.value = liked;
            favoritesVersion.value++;
          }
      }
    } catch (_) {}
    _scheduleNativeSync();
  }

  Future<void> _refreshStats() async {
    final gen = Api.instance.sessionGeneration;
    try {
      final st = await stats();
      if (Api.instance.sessionGeneration != gen) return;
      cachedStats.value = st;
      _scheduleNativeSync();
    } catch (_) {}
  }

  Future<void> _refreshTrackSideEffects(Track? t) async {
    await Future.wait([
      _refreshLiked(t),
      _refreshLyrics(t),
      _refreshCoverFileAndAccent(t?.artwork ?? audio.mediaItem.valueOrNull?.artUri?.toString()),
    ]);
  }

  Future<void> _refreshLiked(Track? t) async {
    if (t == null) {
      currentTrackLiked.value = false;
      _scheduleNativeSync();
      return;
    }
    final gen = Api.instance.sessionGeneration;
    try {
      final liked = await isFavorite(source: t.source, id: t.id);
      if (Api.instance.sessionGeneration != gen) return;
      final cur = audio.current;
      if (cur == null || cur.source != t.source || cur.id != t.id) return;
      currentTrackLiked.value = liked;
    } catch (_) {
      if (Api.instance.sessionGeneration != gen) return;
      currentTrackLiked.value = false;
    }
    _scheduleNativeSync();
  }

  Future<void> _refreshLyrics(Track? t) async {
    if (t == null) {
      _lyricsKey = null;
      _lastSyncedLyric1 = '';
      activeLyrics.value = (null, 0.0, 1.0);
      _scheduleNativeSync();
      return;
    }
    final key = lyricsTrackKey(t);
    if (_lyricsKey == key && activeLyrics.value.$1 != null) return;
    _lyricsKey = key;

    final cached = peekCachedLyrics(t)?.$1;
    final off = peekLyricsOffset(key);
    final tempo = peekLyricsTempo(key);
    activeLyrics.value = (cached, off, tempo);

    try {
      final savedOff = await getLyricsOffset(key);
      final savedTempo = await getLyricsTempo(key);
      if (_lyricsKey == key) {
        activeLyrics.value = (activeLyrics.value.$1, savedOff, savedTempo);
      }
    } catch (_) {}

    if (cached == null) {
      try {
        final fetched = await fetchLyricsWithFallback(t);
        if (_lyricsKey == key && fetched != null) {
          activeLyrics.value = (fetched.$1, activeLyrics.value.$2, activeLyrics.value.$3);
        }
      } catch (_) {}
    }
    _scheduleNativeSync();
  }

  void _setCoverImage(ui.Image? next) {
    final prev = coverImage.value;
    if (identical(prev, next)) return;
    coverImage.value = next;
    if (prev != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => prev.dispose());
    }
  }

  /// Allows tests/preview harnesses to inject a real [ui.Image] cover without network I/O.
  void setTestCoverImage(ui.Image? img, {Color? accent}) {
    _setCoverImage(img);
    if (accent != null) coverAccent.value = accent;
  }

  void ensureCoverLoaded(String? artUrl) {
    if (_isFlutterTestEnv()) return;
    if ((artUrl == null || artUrl.isEmpty) && _renderedCoverUrl != null) {
      unawaited(_refreshCoverFileAndAccent(null));
      return;
    }
    if (artUrl != null && artUrl.isNotEmpty && _renderedCoverUrl != artUrl) {
      unawaited(_refreshCoverFileAndAccent(artUrl));
    }
  }

  Future<void> _refreshCoverFileAndAccent(String? artUrl) async {
    if (artUrl == null || artUrl.isEmpty) {
      _renderedCoverUrl = null;
      coverAccent.value = null;
      _setCoverImage(null);
      if (_filesDir != null) {
        try {
          final f = File('$_filesDir/aod_cover.png');
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      _scheduleNativeSync();
      return;
    }
    if (_renderedCoverUrl == artUrl && coverImage.value != null) return;
    _renderedCoverUrl = artUrl;

    final rendered = await _renderImageProviderToPng(
      artProvider(artUrl, size: 320),
      extractAccent: true,
      retainUiImage: !_isFlutterTestEnv(),
    );
    if (_renderedCoverUrl != artUrl) {
      rendered?.$3?.dispose();
      return;
    }
    if (rendered == null) {
      _renderedCoverUrl = null;
      coverAccent.value = null;
      _setCoverImage(null);
      if (_filesDir != null) {
        try {
          final f = File('$_filesDir/aod_cover.png');
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      _scheduleNativeSync();
      return;
    }
    coverAccent.value = rendered.$2;
    _setCoverImage(rendered.$3);
    final dir = _filesDir;
    if (isAndroid && dir != null) {
      await _writeAtomicFile('$dir/aod_cover.png', rendered.$1);
    }
    _scheduleNativeSync();
  }

  Future<void> _refreshAvatarFile(String? avatarUrl) async {
    if (!isAndroid) return;
    if (avatarUrl == null || avatarUrl.isEmpty) {
      _renderedAvatarUrl = null;
      final dir = _filesDir;
      if (dir != null) {
        try {
          final f = File('$dir/aod_avatar.png');
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      return;
    }
    if (_renderedAvatarUrl == avatarUrl) return;
    _renderedAvatarUrl = avatarUrl;
    final rendered = await _renderImageProviderToPng(
      artProvider(avatarUrl, size: 256),
      extractAccent: false,
      retainUiImage: false,
    );
    final dir = _filesDir;
    if (_renderedAvatarUrl == avatarUrl && rendered != null && dir != null) {
      await _writeAtomicFile('$dir/aod_avatar.png', rendered.$1);
      _scheduleNativeSync();
    }
  }

  Future<void> _writeAtomicFile(String targetPath, Uint8List bytes) async {
    try {
      final tmp = File('$targetPath.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(targetPath);
    } catch (_) {}
  }

  Future<(Uint8List, Color?, ui.Image?)?> _renderImageProviderToPng(
    ImageProvider provider, {
    required bool extractAccent,
    required bool retainUiImage,
  }) async {
    final completer = Completer<ui.Image?>();
    final stream = provider.resolve(const ImageConfiguration(size: Size(320, 320)));
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        if (!completer.isCompleted) completer.complete(info.image.clone());
        stream.removeListener(listener);
      },
      onError: (_, _) {
        if (!completer.isCompleted) completer.complete(null);
        stream.removeListener(listener);
      },
    );
    stream.addListener(listener);
    final img = await completer.future.timeout(const Duration(seconds: 8), onTimeout: () {
      stream.removeListener(listener);
      return null;
    });
    if (img == null) return null;
    try {
      Color? accent;
      if (extractAccent) {
        final rgba = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (rgba != null) {
          accent = _sampleVibrantColor(rgba.buffer.asUint8List(), img.width, img.height);
        }
      }
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      if (png == null) return null;
      final cloned = retainUiImage ? img.clone() : null;
      return (png.buffer.asUint8List(), accent, cloned);
    } catch (_) {
      return null;
    } finally {
      img.dispose();
    }
  }

  Color? _sampleVibrantColor(Uint8List rgba, int w, int h) {
    if (w <= 0 || h <= 0 || rgba.length < 4) return null;
    var bestScore = -1.0;
    Color? best;
    final stepX = math.max(1, w ~/ 20);
    final stepY = math.max(1, h ~/ 20);
    for (var y = stepY ~/ 2; y < h; y += stepY) {
      for (var x = stepX ~/ 2; x < w; x += stepX) {
        final idx = (y * w + x) * 4;
        if (idx + 3 >= rgba.length) continue;
        final a = rgba[idx + 3];
        if (a < 180) continue;
        final c = Color.fromARGB(255, rgba[idx], rgba[idx + 1], rgba[idx + 2]);
        final hsv = HSVColor.fromColor(c);
        if (hsv.value < 0.18) continue;
        final score = hsv.saturation * 1.4 + hsv.value * 0.6;
        if (score > bestScore) {
          bestScore = score;
          best = hsv.withValue(hsv.value.clamp(0.78, 0.96)).toColor();
        }
      }
    }
    return best;
  }

  void _scheduleNativeSync() {
    if (!isAndroid) return;
    _syncDebounce?.cancel();
    _syncDebounce = Timer(const Duration(milliseconds: 140), () {
      unawaited(syncToNativeNow());
    });
  }

  Future<void> syncToNativeNow() async {
    if (!isAndroid || !Api.instance.signedIn) return;
    final cfg = config.value;
    final cur = audio.current;
    final media = audio.mediaItem.valueOrNull;
    final playing = audio.player.playing;
    final durSec = cur?.durationSec.toInt() ??
        media?.duration?.inSeconds ??
        audio.player.duration?.inSeconds ??
        0;
    final posSec = audio.player.position.inSeconds;
    final (lData, lOff, lTempo) = activeLyrics.value;
    final (l1, l2) = (lData != null && lData.synced.isNotEmpty)
        ? currentLyricPair(
            lData.synced,
            effectiveLyricPositionSec(
              audio.player.position.inMilliseconds / 1000.0,
              offsetSec: lOff,
              tempo: lTempo,
              leadSec: 0.20,
            ),
          )
        : ('', '');

    final acc = Api.instance.account.value;
    final st = cachedStats.value;
    final resolvedAccent = resolveAodTintColor(cfg.tint, coverColor: coverAccent.value);
    final dir = _filesDir ?? '';

    final payload = <String, dynamic>{
      'mode': cfg.mode.id,
      'logoVariant': cfg.logoVariant.id,
      'tint': cfg.tint.id,
      'smartPixels': cfg.smartPixels.id,
      'accentColor': resolvedAccent.toARGB32().toSigned(32),
      'showClock': cfg.showClock,
      'showLyrics': cfg.showLyrics,
      'showControls': cfg.showControls,
      'vinylCoverInTrack': cfg.vinylCoverInTrack,
      'brightness': cfg.brightness,
      'autoScreenOff': cfg.autoScreenOff,
      'autoChargingOnly': cfg.autoChargingOnly,
      'iconStyle': iconStyle.value,
      'iconColor': iconColor.value,
      'playing': playing,
      'title': cur?.title ?? media?.title ?? '',
      'artist': cur?.artist ?? media?.artist ?? '',
      'durationSec': durSec,
      'positionSec': posSec,
      'positionUpdatedAtMs': DateTime.now().millisecondsSinceEpoch,
      'liked': currentTrackLiked.value,
      'lyricLine1': l1,
      'lyricLine2': l2,
      'displayName': acc?.title ?? 'Poly Music',
      'username': acc?.username ?? '',
      'statusBadge': '',
      'tester': acc?.tester == true,
      'streak': waveStreak.value.streak,
      'hours': st == null ? '0' : decimal(st.hours, st.hours >= 10 ? 0 : 1),
      'coverPath': dir.isEmpty ? '' : '$dir/aod_cover.png',
      'avatarPath': dir.isEmpty ? '' : '$dir/aod_avatar.png',
      'lang': appLang.value,
    };

    try {
      await _channel.invokeMethod('syncState', {'stateJson': jsonEncode(payload)});
    } catch (_) {}
  }

  /// Resolves the active + next synced lyric line at [posSec].
  static (String, String) currentLyricPair(List<LyricLine> lines, double posSec) {
    if (lines.isEmpty) return ('', '');
    var activeIdx = -1;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].timeSec <= posSec + 0.08) {
        activeIdx = i;
      } else {
        break;
      }
    }
    String clean(String s) => s.replaceAll('\n', ' · ').trim();
    if (activeIdx < 0) {
      return ('', clean(lines.first.text));
    }
    final first = clean(lines[activeIdx].text);
    final second = activeIdx + 1 < lines.length ? clean(lines[activeIdx + 1].text) : '';
    return (first, second);
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Canonical 24-Point Poly Star + Eye Path & Minimalist 6 Logo Variations
// ─────────────────────────────────────────────────────────────────────────────

const List<(double, double)> _authenticWebIconPts = [
  (80.9, 54.2),
  (66.7, 59.5),
  (85.1, 70.8),
  (63.3, 69.8),
  (66.1, 84.6),
  (55.9, 71.1),
  (54.3, 84.9),
  (48.5, 74.0),
  (25.8, 94.1),
  (40.5, 66.0),
  (16.8, 78.6),
  (34.3, 59.7),
  (23.6, 53.4),
  (35.4, 51.1),
  (25.4, 40.6),
  (41.4, 45.6),
  (32.6, 12.4),
  (48.1, 40.8),
  (56.0, 15.7),
  (58.3, 39.1),
  (70.4, 24.3),
  (63.8, 44.8),
  (79.9, 36.7),
  (66.4, 53.3),
];

final (Float64List, Float64List) _polyPolarTables = () {
  final angles = Float64List(_authenticWebIconPts.length);
  final radii = Float64List(_authenticWebIconPts.length);
  const cx = 52.0;
  const cy = 55.5;
  for (var i = 0; i < _authenticWebIconPts.length; i++) {
    final dx = _authenticWebIconPts[i].$1 - cx;
    final dy = _authenticWebIconPts[i].$2 - cy;
    angles[i] = math.atan2(dy, dx);
    radii[i] = math.sqrt(dx * dx + dy * dy) / 42.0;
  }
  return (angles, radii);
}();

Path _buildCanonicalPolyStarPath() {
  final star = Path()..moveTo(_authenticWebIconPts.first.$1, _authenticWebIconPts.first.$2);
  for (var i = 1; i < _authenticWebIconPts.length; i++) {
    star.lineTo(_authenticWebIconPts[i].$1, _authenticWebIconPts[i].$2);
  }
  star.close();

  final body = Path.combine(
    PathOperation.union,
    star,
    Path()..addOval(Rect.fromCircle(center: const Offset(52, 56), radius: 17)),
  );
  final eye = Path()
    ..moveTo(38, 58)
    ..quadraticBezierTo(52, 40, 66, 56)
    ..quadraticBezierTo(52, 50, 38, 58)
    ..close();
  final withCutout = Path.combine(PathOperation.difference, body, eye);
  final pupil = Path()..addOval(Rect.fromCircle(center: const Offset(54, 53), radius: 3.2));
  return Path.combine(PathOperation.union, withCutout, pupil).shift(const Offset(-9, -11));
}

final Path _canonicalPolyStarPath = _buildCanonicalPolyStarPath();

class _PolyStarburstPainter extends CustomPainter {
  const _PolyStarburstPainter({
    required this.color,
  });

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scaled = _canonicalPolyStarPath.transform(
      Matrix4.diagonal3Values(size.width / 84.0, size.height / 84.0, 1.0).storage,
    );
    canvas.drawPath(
      scaled,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant _PolyStarburstPainter old) => old.color != color;
}

/// «Эхо»: filled Poly star with thin contour echoes radiating outward.
/// Static (3 resting rings) on pause, slow ripple while music plays.
class _EchoStarPainter extends CustomPainter {
  const _EchoStarPainter({
    required this.color,
    required this.phase,
    required this.playing,
  });

  final Color color;
  final double phase;
  final bool playing;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final side = size.shortestSide;
    final base = side * 0.56;
    final center = Offset(size.width / 2, size.height / 2);
    // Canonical path lives in an 84×84 box; its visual centre is ≈ (43, 44.5).
    Path starAt(double s) {
      final k = s * base / 84.0;
      final m = Matrix4.identity()
        ..translateByDouble(center.dx, center.dy, 0, 1)
        ..scaleByDouble(k, k, 1, 1)
        ..translateByDouble(-43.0, -44.5, 0, 1);
      return _canonicalPolyStarPath.transform(m.storage);
    }

    const rings = 3;
    for (var i = 0; i < rings; i++) {
      final t = playing ? ((i / rings) + phase) % 1.0 : (i + 1) / (rings + 1);
      final s = 1.0 + 0.72 * t;
      final a = (1.0 - t) * (playing ? 0.55 : 0.38);
      if (a <= 0.01) continue;
      canvas.drawPath(
        starAt(s),
        Paint()
          ..color = color.withValues(alpha: a)
          ..style = PaintingStyle.stroke
          ..strokeWidth = (side * 0.008).clamp(0.9, 1.6)
          ..strokeJoin = StrokeJoin.round
          ..isAntiAlias = true,
      );
    }
    canvas.drawPath(
      starAt(1.0),
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant _EchoStarPainter old) =>
      old.color != color || old.phase != phase || old.playing != playing;
}

class PolyAodLogo extends StatefulWidget {
  const PolyAodLogo({
    super.key,
    required this.variant,
    required this.accent,
    required this.playing,
    this.size = 92,
  });

  final AodLogoVariant variant;
  final Color accent;
  final bool playing;
  final double size;

  @override
  State<PolyAodLogo> createState() => _PolyAodLogoState();
}

class _PolyAodLogoState extends State<PolyAodLogo> with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;

  bool get _needsTicker => widget.playing;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant PolyAodLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  void _syncTicker() {
    final disabled = _isFlutterTestEnv() || MediaQuery.disableAnimationsOf(context);
    if (disabled || !_needsTicker) {
      _ctrl?.stop();
      return;
    }
    const dur = Duration(milliseconds: 4200);
    final c = _ctrl ??= AnimationController(vsync: this, duration: dur);
    if (c.duration != dur) c.duration = dur;
    if (!c.isAnimating) c.repeat();
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _ctrl;
    if (c == null || !c.isAnimating) {
      return _buildFrame(0.25);
    }
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) => _buildFrame(c.value),
    );
  }

  Widget _buildFrame(double phase) {
    final d = widget.size;
    final accent = widget.accent;

    switch (widget.variant) {
      case AodLogoVariant.classic:
        return SizedBox.square(
          dimension: d,
          child: CustomPaint(
            size: Size.square(d),
            painter: _EchoStarPainter(
              color: accent,
              phase: phase,
              playing: widget.playing && (_ctrl?.isAnimating ?? false),
            ),
          ),
        );

      case AodLogoVariant.prism:
        // Refined M3 tonal silk gradient (crisp white -> accent -> muted accent), zero garish rainbow.
        final angle = phase * math.pi * 2.0;
        final grad = LinearGradient(
          begin: Alignment(math.cos(angle) * 0.9, math.sin(angle) * 0.9),
          end: Alignment(-math.cos(angle) * 0.9, -math.sin(angle) * 0.9),
          colors: [
            Colors.white.withValues(alpha: 0.95),
            accent,
            Color.lerp(accent, Colors.white, 0.38)!,
          ],
        );
        return SizedBox.square(
          dimension: d,
          child: ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) => grad.createShader(Offset.zero & bounds.size),
            child: CustomPaint(
              size: Size.square(d),
              painter: const _PolyStarburstPainter(color: Colors.white),
            ),
          ),
        );

      case AodLogoVariant.pulse:
        final starSide = d * 0.78;
        final dotBase = (d * 0.048).clamp(2.5, 4.5);
        return SizedBox.square(
          dimension: d,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox.square(
                dimension: starSide,
                child: CustomPaint(
                  size: Size.square(starSide),
                  painter: _PolyStarburstPainter(color: accent),
                ),
              ),
              SizedBox(height: d * 0.07),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < 3; i++) ...[
                    if (i > 0) SizedBox(width: dotBase * 1.8),
                    Builder(builder: (_) {
                      final pulse = widget.playing
                          ? (0.45 + 0.55 * (math.sin(phase * math.pi * 2.0 + i * 1.1) * 0.5 + 0.5))
                          : (i == 1 ? 0.65 : 0.32);
                      return Container(
                        width: dotBase,
                        height: dotBase,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: (i == 1 ? accent : Colors.white).withValues(alpha: pulse),
                        ),
                      );
                    }),
                  ],
                ],
              ),
            ],
          ),
        );
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Mode 1 (`AodMode.dotMatrix`) — Pure Minimalist Dot-LED Poly Eye + Caption
// Zero background dots, zero pixel-clock/spectrum clutter — pure #000000 void!
// ─────────────────────────────────────────────────────────────────────────────

final Float64List _dmPolyVx = Float64List(96);
final Float64List _dmPolyVy = Float64List(96);
final Float64List _dmScanXs = Float64List(96);
final Uint8List _dmSubHits = Uint8List(55 * 55);
final Float32List _dmStarAlpha = Float32List(55 * 55);

void _rasterizePolyStar55({
  required double wavePhase,
  required double waveAmp,
  required double eyeOpen,
  required double wobble,
  required double eyeScaleY,
  required Float32List outAlpha,
}) {
  const starGrid = 55;
  const halfGrid = 27.5;
  const radius = 24.2;
  final (angles, radii) = _polyPolarTables;
  final cosW = math.cos(wobble);
  final sinW = math.sin(wobble);

  for (var i = 0; i < 24; i++) {
    final nextI = (i + 1) % 24;
    final a0 = angles[i];
    final r0 = radii[i];
    final a1 = angles[nextI];
    final r1 = radii[nextI];

    final m0 = i.isEven
        ? 1.0 + waveAmp * math.sin(wavePhase * math.pi * 2.0 - i * 0.52)
        : 1.0 - waveAmp * 0.30 * math.cos(wavePhase * math.pi * 2.0 - i * 0.52);
    final m1 = (i + 1).isEven
        ? 1.0 + waveAmp * math.sin(wavePhase * math.pi * 2.0 - (i + 1) * 0.52)
        : 1.0 - waveAmp * 0.30 * math.cos(wavePhase * math.pi * 2.0 - (i + 1) * 0.52);

    final x0 = math.cos(a0) * radius * r0 * m0;
    final y0 = math.sin(a0) * radius * r0 * m0;
    final x1 = math.cos(a1) * radius * r1 * m1;
    final y1 = math.sin(a1) * radius * r1 * m1;

    for (var s = 0; s < 4; s++) {
      final t = s / 4.0;
      final px = x0 + (x1 - x0) * t;
      final py = y0 + (y1 - y0) * t;
      final k = i * 4 + s;
      _dmPolyVx[k] = halfGrid + (px * cosW - py * sinW);
      _dmPolyVy[k] = halfGrid + (px * sinW + py * cosW);
    }
  }

  _dmSubHits.fillRange(0, starGrid * starGrid, 0);

  const coreCy = radius * 0.012;
  const coreR2 = (radius * 0.405) * (radius * 0.405);
  const eyeHalfW = 0.335 * radius;
  const eyeLy = 0.060 * radius;
  const eyeRy = 0.012 * radius;
  const eyeMidY = 0.036 * radius;
  final topCtrlY = eyeMidY + (-0.395 * eyeScaleY * radius - eyeMidY) * eyeOpen;
  final botCtrlY =
      eyeMidY + (-0.105 * (2.0 - eyeScaleY) * radius - eyeMidY) * (0.35 + 0.65 * eyeOpen);

  for (var y = 0; y < starGrid; y++) {
    final rowOff = y * starGrid;
    for (var sy = 0; sy < 4; sy++) {
      final gy = y + (sy + 0.5) * 0.25;
      var nInt = 0;
      var prev = 95;
      for (var cur = 0; cur < 96; cur++) {
        final yA = _dmPolyVy[prev];
        final yB = _dmPolyVy[cur];
        if ((yA > gy) != (yB > gy)) {
          final xA = _dmPolyVx[prev];
          final xB = _dmPolyVx[cur];
          _dmScanXs[nInt++] = xA + (gy - yA) * (xB - xA) / (yB - yA);
        }
        prev = cur;
      }
      for (var i = 1; i < nInt; i++) {
        final v = _dmScanXs[i];
        var j = i - 1;
        while (j >= 0 && _dmScanXs[j] > v) {
          _dmScanXs[j + 1] = _dmScanXs[j];
          j--;
        }
        _dmScanXs[j + 1] = v;
      }

      var p = 0;
      final dy = gy - halfGrid;
      for (var x = 0; x < starGrid; x++) {
        var hits = 0;
        for (var sx = 0; sx < 4; sx++) {
          final gx = x + (sx + 0.5) * 0.25;
          while (p < nInt && _dmScanXs[p] < gx) {
            p++;
          }
          final inPoly = (p & 1) == 1;
          final dx = gx - halfGrid;
          final lx = dx * cosW + dy * sinW;
          final ly = -dx * sinW + dy * cosW;
          final inCore = lx * lx + (ly - coreCy) * (ly - coreCy) <= coreR2;
          if (inPoly || inCore) {
            var inEye = false;
            if (eyeOpen > 0.06 && lx >= -eyeHalfW && lx <= eyeHalfW) {
              final u = (lx / eyeHalfW + 1.0) * 0.5;
              final om = 1.0 - u;
              final yTop = om * om * eyeLy + 2.0 * om * u * topCtrlY + u * u * eyeRy;
              final yBot = om * om * eyeLy + 2.0 * om * u * botCtrlY + u * u * eyeRy;
              final lo = yTop < yBot ? yTop : yBot;
              final hi = yTop > yBot ? yTop : yBot;
              if (ly >= lo && ly <= hi) {
                inEye = true;
              }
            }
            if (!inEye) hits++;
          }
        }
        if (hits > 0) {
          _dmSubHits[rowOff + x] += hits;
        }
      }
    }
  }

  for (var i = 0; i < starGrid * starGrid; i++) {
    outAlpha[i] = _dmSubHits[i] * (1.0 / 16.0);
  }
}

class _DotEyeStarWidget extends StatefulWidget {
  const _DotEyeStarWidget({
    required this.accent,
    required this.playing,
    required this.size,
  });

  final Color accent;
  final bool playing;
  final double size;

  @override
  State<_DotEyeStarWidget> createState() => _DotEyeStarWidgetState();
}

class _DotEyeStarWidgetState extends State<_DotEyeStarWidget>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  final ValueNotifier<int> _paintTick = ValueNotifier<int>(0);
  double _timeSec = 1.4;
  Duration? _lastElapsed;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _DotEyeStarWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  void _syncTicker() {
    final disabled = _isFlutterTestEnv() || MediaQuery.disableAnimationsOf(context);
    if (disabled) {
      _ticker?.stop();
      _lastElapsed = null;
      return;
    }
    final t = _ticker ??= createTicker(_onTick);
    if (!t.isActive) {
      _lastElapsed = null;
      t.start();
    }
  }

  void _onTick(Duration elapsed) {
    final prev = _lastElapsed;
    _lastElapsed = elapsed;
    if (prev == null) return;
    final dt = ((elapsed - prev).inMicroseconds / 1000000.0).clamp(0.001, 0.08);
    _timeSec = (_timeSec + dt * (widget.playing ? 1.0 : 0.45)) % 36000.0;
    _paintTick.value++;
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _paintTick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: widget.size,
      child: CustomPaint(
        painter: _DotEyeStarPainter(
          repaint: _paintTick,
          readTimeSec: () => _timeSec,
          accent: widget.accent,
          playing: widget.playing,
        ),
      ),
    );
  }
}

class _DotEyeStarPainter extends CustomPainter {
  _DotEyeStarPainter({
    required Listenable repaint,
    required this.readTimeSec,
    required this.accent,
    required this.playing,
  }) : super(repaint: repaint);

  final double Function() readTimeSec;
  final Color accent;
  final bool playing;

  static const int _grid = 55;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final timeSec = readTimeSec();

    final blinkCycle = timeSec % 6.8;
    final blink = blinkCycle > 6.52 ? 0.08 : 1.0;
    final pupil = math.sin(timeSec * 0.85);
    final wobble = math.sin(timeSec * 0.45) * (playing ? 0.042 : 0.018);

    _rasterizePolyStar55(
      wavePhase: timeSec * 0.12,
      waveAmp: playing ? 0.085 : 0.035,
      eyeOpen: blink,
      wobble: wobble,
      eyeScaleY: 1.22,
      outAlpha: _dmStarAlpha,
    );

    final step = size.width / _grid;
    final paint = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    // Pass A: ONLY active Poly star diodes on pure #000000 (ZERO background grid dots!).
    for (var y = 0; y < _grid; y++) {
      final rowOff = y * _grid;
      final py = (y + 0.5) * step;
      for (var x = 0; x < _grid; x++) {
        final a = _dmStarAlpha[rowOff + x];
        if (a > 0.34) {
          final v = math.min(1.0, a * 1.22);
          final px = (x + 0.5) * step;
          final rDot = step * (0.28 + 0.11 * v);
          paint.color = accent.withValues(alpha: (0.55 + 0.45 * v).clamp(0.0, 1.0));
          canvas.drawCircle(Offset(px, py), rDot, paint);
        }
      }
    }

    // Pass B: Crisp white pupil strictly inside the dark eye crescent (never overlaps eyelids).
    if (blink > 0.5) {
      final localPx = 0.95 + pupil * 2.15;
      const localPy = -2.35;
      final cosW = math.cos(wobble);
      final sinW = math.sin(wobble);
      final rotPx = _grid / 2.0 + (localPx * cosW - localPy * sinW);
      final rotPy = _grid / 2.0 + (localPx * sinW + localPy * cosW);

      paint.color = Colors.white.withValues(alpha: 0.96);
      for (var y = 2; y < _grid - 2; y++) {
        final py = (y + 0.5) * step;
        for (var x = 2; x < _grid - 2; x++) {
          final dx = (x + 0.5) - rotPx;
          final dy = (y + 0.5) - rotPy;
          if (dx * dx + dy * dy <= 1.45 * 1.45) {
            final aCenter = _dmStarAlpha[y * _grid + x];
            final aUp = _dmStarAlpha[(y - 1) * _grid + x];
            final aDown = _dmStarAlpha[(y + 1) * _grid + x];
            if (aCenter < 0.14 && aUp < 0.50 && aDown < 0.50) {
              final px = (x + 0.5) * step;
              canvas.drawCircle(Offset(px, py), step * 0.39, paint);
            }
          }
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DotEyeStarPainter old) =>
      old.accent != accent || old.playing != playing;
}

// ─────────────────────────────────────────────────────────────────────────────
// Mode 2 (`AodMode.zoetropeVinyl`) — Minimalist Obsidian Vinyl Disc + Spin Inertia
// ─────────────────────────────────────────────────────────────────────────────

class _MinimalSpinningVinyl extends StatefulWidget {
  const _MinimalSpinningVinyl({
    required this.accent,
    required this.playing,
    required this.coverImage,
    required this.size,
  });

  final Color accent;
  final bool playing;
  final ui.Image? coverImage;
  final double size;

  @override
  State<_MinimalSpinningVinyl> createState() => _MinimalSpinningVinylState();
}

class _MinimalSpinningVinylState extends State<_MinimalSpinningVinyl>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  final ValueNotifier<int> _paintTick = ValueNotifier<int>(0);
  double _currentRpm = 0.0;
  double _angleRad = 0.35;
  Duration? _lastElapsed;

  @override
  void initState() {
    super.initState();
    _currentRpm = widget.playing ? 33.33 : 0.0;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _MinimalSpinningVinyl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_isFlutterTestEnv()) {
      _currentRpm = widget.playing ? 33.33 : 0.0;
    }
    _syncTicker();
  }

  void _syncTicker() {
    final disabled = _isFlutterTestEnv() || MediaQuery.disableAnimationsOf(context);
    if (disabled) {
      _ticker?.stop();
      _lastElapsed = null;
      return;
    }
    final shouldRun = widget.playing || _currentRpm > 0.08;
    if (!shouldRun) {
      _ticker?.stop();
      _lastElapsed = null;
      return;
    }
    final t = _ticker ??= createTicker(_onTick);
    if (!t.isActive) {
      _lastElapsed = null;
      t.start();
    }
  }

  void _onTick(Duration elapsed) {
    final prev = _lastElapsed;
    _lastElapsed = elapsed;
    if (prev == null) return;
    final dt = ((elapsed - prev).inMicroseconds / 1000000.0).clamp(0.001, 0.08);
    final targetRpm = widget.playing ? 33.33 : 0.0;
    final alpha = 1.0 - math.exp(-dt * (widget.playing ? 1.8 : 2.2));
    _currentRpm += (targetRpm - _currentRpm) * alpha;
    if (!widget.playing && _currentRpm < 0.05) {
      _currentRpm = 0.0;
      _ticker?.stop();
      _lastElapsed = null;
    }
    _angleRad = (_angleRad + (_currentRpm / 60.0) * math.pi * 2.0 * dt) % (math.pi * 2000.0);
    _paintTick.value++;
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _paintTick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: widget.size,
      child: CustomPaint(
        painter: _MinimalVinylPainter(
          repaint: _paintTick,
          accent: widget.accent,
          coverImage: widget.coverImage,
          rotationRad: _angleRad,
          readAngleRad: () => _angleRad,
        ),
      ),
    );
  }
}

class _MinimalVinylPainter extends CustomPainter {
  _MinimalVinylPainter({
    super.repaint,
    required this.accent,
    required this.coverImage,
    required this.rotationRad,
    this.readAngleRad,
  });

  final Color accent;
  final ui.Image? coverImage;
  final double rotationRad;
  final double Function()? readAngleRad;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final r = math.min(size.width, size.height) * 0.492;
    if (r <= 2.0) return;
    final angle = readAngleRad != null ? readAngleRad!() : rotationRad;

    canvas.save();
    canvas.translate(size.width / 2.0, size.height / 2.0);

    final discRect = Rect.fromCircle(center: Offset.zero, radius: r);

    // 1. Matte obsidian vinyl body (#060609) — ultra-low OLED power.
    canvas.drawCircle(
      Offset.zero,
      r,
      Paint()
        ..color = const Color(0xFF060609)
        ..isAntiAlias = true,
    );

    canvas.save();
    canvas.clipPath(Path()..addOval(discRect));

    // 2. Stationary subtle diagonal studio reflection across grooves.
    canvas.save();
    canvas.rotate(-0.62);
    final sheen = LinearGradient(
      begin: Alignment.centerLeft,
      end: Alignment.centerRight,
      stops: const [0.0, 0.43, 0.50, 0.57, 1.0],
      colors: [
        Colors.white.withValues(alpha: 0.0),
        Colors.white.withValues(alpha: 0.0),
        Colors.white.withValues(alpha: 0.055),
        Colors.white.withValues(alpha: 0.0),
        Colors.white.withValues(alpha: 0.0),
      ],
    ).createShader(discRect);
    canvas.drawRect(discRect, Paint()..shader = sheen);
    canvas.restore();

    // 3. Whisper-thin concentric micro-groove hairlines + 1 subtle accent lead-in groove.
    final groovePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85
      ..isAntiAlias = true;
    for (final (frac, alpha) in const [
      (0.92, 0.06),
      (0.83, 0.045),
      (0.74, 0.06),
      (0.65, 0.045),
      (0.56, 0.07),
    ]) {
      groovePaint.color = Colors.white.withValues(alpha: alpha);
      canvas.drawCircle(Offset.zero, r * frac, groovePaint);
    }

    // Subtle rotating arc accent on the outer groove so 33.3 RPM motion reads effortlessly.
    canvas.save();
    canvas.rotate(angle);
    final arcRect = Rect.fromCircle(center: Offset.zero, radius: r * 0.83);
    final arcPaint = Paint()
      ..color = accent.withValues(alpha: 0.34)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.15
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    canvas.drawArc(arcRect, -0.38, 0.76, false, arcPaint);
    canvas.drawArc(arcRect, math.pi - 0.38, 0.76, false, arcPaint);

    // 4. Generous center label (0.45 R): circular album cover OR minimal dark Poly star seal.
    final lblR = r * 0.45;
    final lblRect = Rect.fromCircle(center: Offset.zero, radius: lblR);
    final cov = coverImage;
    if (cov != null) {
      final srcMin = math.min(cov.width, cov.height).toDouble();
      final srcRect = Rect.fromCenter(
        center: Offset(cov.width / 2.0, cov.height / 2.0),
        width: srcMin,
        height: srcMin,
      );
      canvas.save();
      canvas.clipPath(Path()..addOval(lblRect));
      canvas.drawImageRect(
        cov,
        srcRect,
        lblRect,
        Paint()
          ..color = const Color.fromRGBO(255, 255, 255, 0.90)
          ..filterQuality = FilterQuality.medium
          ..isAntiAlias = true,
      );
      canvas.restore();
    } else {
      canvas.drawCircle(
        Offset.zero,
        lblR,
        Paint()
          ..color = const Color(0xFF0E0D14)
          ..isAntiAlias = true,
      );
      final starS = lblR * 1.15;
      canvas.save();
      canvas.translate(-starS / 2.0, -starS / 2.0);
      final scaledStar = _canonicalPolyStarPath.transform(
        Matrix4.diagonal3Values(starS / 84.0, starS / 84.0, 1.0).storage,
      );
      canvas.drawPath(
        scaledStar,
        Paint()
          ..color = accent.withValues(alpha: 0.86)
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
      canvas.restore();
    }

    // Label hairline ring + #000000 center spindle hole.
    canvas.drawCircle(
      Offset.zero,
      lblR,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.12)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9
        ..isAntiAlias = true,
    );
    canvas.drawCircle(
      Offset.zero,
      r * 0.048,
      Paint()
        ..color = Colors.black
        ..isAntiAlias = true,
    );
    canvas.drawCircle(
      Offset.zero,
      r * 0.048,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.22)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..isAntiAlias = true,
    );

    canvas.restore(); // end rotation
    canvas.restore(); // end disc clip

    // 5. Crisp 1px outer vinyl edge.
    canvas.drawCircle(
      Offset.zero,
      r,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.11)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..isAntiAlias = true,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _MinimalVinylPainter old) =>
      old.accent != accent ||
      old.rotationRad != rotationRad ||
      !identical(old.coverImage, coverImage);
}

// ─────────────────────────────────────────────────────────────────────────────
// crDroid-Style Smart Pixels Hardware-Aligned Overlay
// ─────────────────────────────────────────────────────────────────────────────

class SmartPixelsOverlay extends StatelessWidget {
  const SmartPixelsOverlay({
    super.key,
    required this.mode,
    required this.phaseStep,
    this.pixelScaleOverride,
  });

  final AodSmartPixels mode;
  final int phaseStep;

  /// Optional override (e.g. `> 1.0` for magnified preview cards); defaults to `1 / devicePixelRatio`
  /// so 1 mask cell equals 1 exact physical OLED pixel on the phone panel.
  final double? pixelScaleOverride;

  @override
  Widget build(BuildContext context) {
    if (mode == AodSmartPixels.off) return const SizedBox.shrink();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cellScale = pixelScaleOverride ?? (1.0 / math.max(1.0, dpr));
    return IgnorePointer(
      child: CustomPaint(
        size: Size.infinite,
        painter: _SmartPixelsPainter(
          mode: mode,
          phaseStep: phaseStep & 3,
          cellScale: cellScale,
        ),
      ),
    );
  }
}

class _SmartPixelsTileCache {
  _SmartPixelsTileCache._();
  static final Map<int, ui.Image> _tiles = <int, ui.Image>{};

  static ui.Image obtain(AodSmartPixels mode, int phaseStep) {
    final key = (mode.index << 4) | (phaseStep & 3);
    final existing = _tiles[key];
    if (existing != null) return existing;

    const side = 16;
    final rec = ui.PictureRecorder();
    final c = Canvas(rec);
    final offPaint = Paint()
      ..color = Colors.black
      ..style = PaintingStyle.fill
      ..isAntiAlias = false;

    for (var y = 0; y < side; y++) {
      for (var x = 0; x < side; x++) {
        if (shouldMaskSmartPixel(mode, phaseStep, x, y)) {
          c.drawRect(Rect.fromLTWH(x.toDouble(), y.toDouble(), 1.0, 1.0), offPaint);
        }
      }
    }
    final pic = rec.endRecording();
    final img = pic.toImageSync(side, side);
    pic.dispose();
    _tiles[key] = img;
    return img;
  }
}

class _SmartPixelsPainter extends CustomPainter {
  const _SmartPixelsPainter({
    required this.mode,
    required this.phaseStep,
    required this.cellScale,
  });

  final AodSmartPixels mode;
  final int phaseStep;
  final double cellScale;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || mode == AodSmartPixels.off) return;
    final tile = _SmartPixelsTileCache.obtain(mode, phaseStep);
    final shader = ImageShader(
      tile,
      TileMode.repeated,
      TileMode.repeated,
      Matrix4.diagonal3Values(cellScale, cellScale, 1.0).storage,
      filterQuality: FilterQuality.none,
    );
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = shader
        ..isAntiAlias = false,
    );
  }

  @override
  bool shouldRepaint(covariant _SmartPixelsPainter old) =>
      old.mode != mode || old.phaseStep != phaseStep || old.cellScale != cellScale;
}

// ─────────────────────────────────────────────────────────────────────────────
// Shared Pure #000000 Minimalist OLED Display View
// ─────────────────────────────────────────────────────────────────────────────

class AodCanvasView extends StatefulWidget {
  const AodCanvasView({
    super.key,
    required this.config,
    this.compactPreview = false,
    this.transparentBg = false,
    this.interactiveControls = true,
  });

  final AodConfig config;
  final bool compactPreview;
  final bool transparentBg;
  final bool interactiveControls;

  @override
  State<AodCanvasView> createState() => _AodCanvasViewState();
}

class _AodCanvasViewState extends State<AodCanvasView> {
  DateTime _now = DateTime.now();
  Timer? _clockTimer;

  @override
  void initState() {
    super.initState();
    if (!_isFlutterTestEnv()) {
      _clockTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (mounted) setState(() => _now = DateTime.now());
      });
    }
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  static String _fmtClock(DateTime dt) =>
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

  static String _fmtDate(DateTime dt, String lang) =>
      formatLocalizedWeekdayDate(dt, lang: lang);

  static String _fmtDur(Duration d) {
    final s = math.max(0, d.inSeconds);
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final cfg = widget.config;
    final scale = widget.compactPreview ? 0.82 : 1.0;

    return AnimatedBuilder(
      animation: Listenable.merge([
        AodService.instance.coverAccent,
        AodService.instance.coverImage,
        AodService.instance.cachedStats,
        AodService.instance.activeLyrics,
        Api.instance.account,
        waveStreak,
        themeAccent,
        appLang,
      ]),
      builder: (context, _) {
        final accent = resolveAodTintColor(
          cfg.tint,
          coverColor: AodService.instance.coverAccent.value,
        );
        return StreamBuilder<MediaItem?>(
          stream: audio.mediaItem,
          initialData: audio.mediaItem.valueOrNull,
          builder: (context, mSnap) {
            return StreamBuilder<PlaybackState>(
              stream: audio.playbackState,
              initialData: audio.playbackState.valueOrNull,
              builder: (context, pSnap) {
                final playing = pSnap.data?.playing ?? audio.player.playing;
                final cur = audio.current;
                final m = mSnap.data;
                final title = cur?.title ?? m?.title ?? '';
                final artist = cur?.artist ?? m?.artist ?? '';
                final artUrl = cur?.artwork ?? m?.artUri?.toString();
                final durSec = cur?.durationSec.toInt() ??
                    m?.duration?.inSeconds ??
                    audio.player.duration?.inSeconds ??
                    0;
                final hasTrack = title.isNotEmpty;

                if (cfg.mode == AodMode.zoetropeVinyl ||
                    cfg.mode == AodMode.track ||
                    cfg.mode == AodMode.combo ||
                    cfg.mode == AodMode.profile) {
                  AodService.instance.ensureCoverLoaded(artUrl);
                }

                // ── Mode 1: Pure Dot-LED Eye + Minimal Caption (zero background dots!) ──
                if (cfg.mode == AodMode.dotMatrix) {
                  final eyeSize = (widget.compactPreview ? 128.0 : 156.0);
                  const idleLabel = 'Poly Music';
                  return ColoredBox(
                    color: widget.transparentBg ? Colors.transparent : Colors.black,
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 24 * scale,
                        vertical: 20 * scale,
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 320),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _DotEyeStarWidget(
                                accent: accent,
                                playing: playing,
                                size: eyeSize,
                              ),
                              SizedBox(height: 22 * scale),
                              if (hasTrack) ...[
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontFamily: 'Onest',
                                    fontSize: 15 * scale,
                                    fontWeight: FontWeight.w500,
                                    letterSpacing: -0.1,
                                    color: Colors.white.withValues(alpha: 0.86),
                                  ),
                                ),
                                if (artist.isNotEmpty) ...[
                                  SizedBox(height: 4 * scale),
                                  Text(
                                    artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontFamily: 'Onest',
                                      fontSize: 12.5 * scale,
                                      fontWeight: FontWeight.w400,
                                      color: Colors.white.withValues(alpha: 0.38),
                                    ),
                                  ),
                                ],
                              ] else
                                Text(
                                  idleLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontFamily: 'Onest',
                                    fontSize: 13.5 * scale,
                                    fontWeight: FontWeight.w500,
                                    letterSpacing: 1.6,
                                    color: Colors.white.withValues(alpha: 0.44),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                }

                // ── Modes 2..6: Unified Minimalist Architectural Layout ──
                final clockSize = switch (cfg.mode) {
                  AodMode.logo => 56.0,
                  AodMode.combo => 52.0,
                  AodMode.track => 44.0,
                  AodMode.zoetropeVinyl => 40.0,
                  AodMode.profile => 38.0,
                  AodMode.dotMatrix => 40.0,
                };

                return ColoredBox(
                  color: widget.transparentBg ? Colors.transparent : Colors.black,
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: 24 * scale,
                      vertical: 16 * scale,
                    ),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 332),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (cfg.showClock) ...[
                              _buildMinimalClock(clockSize: clockSize, scale: scale),
                              SizedBox(
                                height: (cfg.mode == AodMode.combo ? 26.0 : 20.0) * scale,
                              ),
                            ],
                            _buildModeBody(
                              cfg: cfg,
                              accent: accent,
                              scale: scale,
                              playing: playing,
                              hasTrack: hasTrack,
                              title: title,
                              artist: artist,
                              artUrl: artUrl,
                              durSec: durSec,
                            ),
                            if (cfg.showLyrics &&
                                cfg.mode != AodMode.logo &&
                                hasTrack) ...[
                              _buildSyncedLyricsStrip(
                                accent,
                                scale,
                                singleLine: cfg.mode == AodMode.zoetropeVinyl ||
                                    cfg.mode == AodMode.profile,
                              ),
                            ],
                            if (cfg.showControls || cfg.mode == AodMode.combo) ...[
                              SizedBox(height: (cfg.mode == AodMode.combo ? 14 : 16) * scale),
                              _buildTransportRow(
                                accent: accent,
                                scale: scale,
                                playing: playing,
                                cur: cur,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _buildMinimalClock({required double clockSize, required double scale}) {
    final streak = waveStreak.value.streak;
    final dateStr = _fmtDate(_now, appLang.value);
    final subStyle = TextStyle(
      fontFamily: 'Onest',
      fontSize: 12 * scale,
      fontWeight: FontWeight.w400,
      letterSpacing: 0.3,
      color: Colors.white.withValues(alpha: 0.36),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          _fmtClock(_now),
          style: TextStyle(
            fontFamily: 'Onest',
            fontSize: clockSize * scale,
            fontWeight: FontWeight.w300,
            height: 1.0,
            letterSpacing: -1.8,
            fontFeatures: const [ui.FontFeature.tabularFigures()],
            color: Colors.white.withValues(alpha: 0.90),
          ),
        ),
        SizedBox(height: 6 * scale),
        if (streak > 0)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  '$dateStr  ·  ',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: subStyle,
                ),
              ),
              StreakFireIcon(
                size: 12 * scale,
                color: Colors.white.withValues(alpha: 0.44),
              ),
              SizedBox(width: 4 * scale),
              Text('$streak', style: subStyle),
            ],
          )
        else
          Text(
            dateStr,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: subStyle,
          ),
      ],
    );
  }

  Widget _buildCoverTile({
    required double side,
    required double radius,
    required Color accent,
    required String? artUrl,
  }) {
    final memImg = AodService.instance.coverImage.value;
    final innerSide = math.max(0.0, side - 1.0);
    Widget inner;
    if (memImg != null) {
      inner = RawImage(
        image: memImg,
        width: innerSide,
        height: innerSide,
        fit: BoxFit.cover,
        color: const Color.fromRGBO(255, 255, 255, 0.90),
        colorBlendMode: BlendMode.modulate,
      );
    } else if (artUrl != null && artUrl.isNotEmpty) {
      inner = Opacity(
        opacity: 0.90,
        child: artImage(artUrl, size: side),
      );
    } else {
      inner = ColoredBox(
        color: const Color(0xFF0A090F),
        child: Center(
          child: SizedBox.square(
            dimension: innerSide * 0.44,
            child: CustomPaint(
              painter: _PolyStarburstPainter(color: accent.withValues(alpha: 0.85)),
            ),
          ),
        ),
      );
    }

    return Container(
      width: side,
      height: side,
      decoration: BoxDecoration(
        color: const Color(0xFF0A090F),
        borderRadius: BorderRadius.circular(radius),
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.08),
          width: 0.9,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(0.5),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(math.max(0.0, radius - 0.5)),
          child: SizedBox.expand(child: inner),
        ),
      ),
    );
  }

  Widget _buildModeBody({
    required AodConfig cfg,
    required Color accent,
    required double scale,
    required bool playing,
    required bool hasTrack,
    required String title,
    required String artist,
    required String? artUrl,
    required int durSec,
  }) {
    final idleTitle = tr('Моя волна');
    const idleSub = 'Poly Music';

    switch (cfg.mode) {
      case AodMode.zoetropeVinyl:
        final discSize = 172 * scale;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _MinimalSpinningVinyl(
              accent: accent,
              playing: playing,
              coverImage: AodService.instance.coverImage.value,
              size: discSize,
            ),
            SizedBox(height: 18 * scale),
            Text(
              hasTrack ? title : idleTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Onest',
                fontSize: 16 * scale,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.2,
                color: Colors.white.withValues(alpha: 0.90),
              ),
            ),
            SizedBox(height: 3 * scale),
            Text(
              hasTrack ? (artist.isNotEmpty ? artist : idleSub) : idleSub,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Onest',
                fontSize: 12.5 * scale,
                fontWeight: FontWeight.w400,
                color: Colors.white.withValues(alpha: 0.40),
              ),
            ),
            if (durSec > 0 && hasTrack) ...[
              SizedBox(height: 14 * scale),
              SizedBox(
                width: 168 * scale,
                child: _buildMinimalHairlineProgress(
                  accent,
                  scale,
                  durSec,
                  showTimestamps: false,
                ),
              ),
            ],
          ],
        );

      case AodMode.track:
        final blockW = 212 * scale;
        final coverDim = 184 * scale;
        return SizedBox(
          width: blockW,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: cfg.vinylCoverInTrack
                    ? _MinimalSpinningVinyl(
                        accent: accent,
                        playing: playing,
                        coverImage: AodService.instance.coverImage.value,
                        size: coverDim,
                      )
                    : _buildCoverTile(
                        side: coverDim,
                        radius: 22 * scale,
                        accent: accent,
                        artUrl: artUrl,
                      ),
              ),
              SizedBox(height: 18 * scale),
              Text(
                hasTrack ? title : idleTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 16.5 * scale,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.25,
                  color: Colors.white.withValues(alpha: 0.94),
                ),
              ),
              SizedBox(height: 3 * scale),
              Text(
                hasTrack ? artist : idleSub,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 13 * scale,
                  fontWeight: FontWeight.w400,
                  color: Colors.white.withValues(alpha: 0.44),
                ),
              ),
              if (durSec > 0 && hasTrack) ...[
                SizedBox(height: 13 * scale),
                _buildMinimalHairlineProgress(
                  accent,
                  scale,
                  durSec,
                  showTimestamps: true,
                ),
              ],
            ],
          ),
        );

      case AodMode.logo:
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PolyAodLogo(
              variant: cfg.logoVariant,
              accent: accent,
              playing: playing,
              size: 150 * scale,
            ),
            if (hasTrack) ...[
              SizedBox(height: 18 * scale),
              Text(
                artist.isNotEmpty ? '$title  ·  $artist' : title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 13 * scale,
                  fontWeight: FontWeight.w400,
                  color: Colors.white.withValues(alpha: 0.44),
                ),
              ),
            ],
          ],
        );

      case AodMode.combo:
        return _buildBorderlessMiniTrackRow(
          accent: accent,
          scale: scale,
          hasTrack: hasTrack,
          title: hasTrack ? title : idleTitle,
          artist: hasTrack ? artist : idleSub,
          artUrl: artUrl,
          durSec: durSec,
        );

      case AodMode.profile:
        final acc = Api.instance.account.value;
        final st = AodService.instance.cachedStats.value;
        final badgeText = cfg.statusBadge.isNotEmpty
            ? cfg.statusBadge
            : (acc?.tester == true ? tr('Бета-тестер') : tr('На своей волне'));
        final hoursStr = st == null ? '0' : decimal(st.hours, st.hours >= 10 ? 0 : 1);
        final metaParts = <String>[
          if (acc?.username != null && acc!.username!.isNotEmpty) '@${acc.username}',
          badgeText,
          if (hoursStr != '0') tr('{h} ч').replaceAll('{h}', hoursStr),
        ];

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: EdgeInsets.all(1.5 * scale),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.14),
                  width: 0.9,
                ),
              ),
              child: AccountAvatar(account: acc, radius: 25 * scale),
            ),
            SizedBox(height: 10 * scale),
            Text(
              acc?.title ?? 'Poly Music',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'Onest',
                fontSize: 16 * scale,
                fontWeight: FontWeight.w600,
                color: Colors.white.withValues(alpha: 0.92),
              ),
            ),
            if (metaParts.isNotEmpty) ...[
              SizedBox(height: 3 * scale),
              Text(
                metaParts.join('  ·  '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 12 * scale,
                  fontWeight: FontWeight.w400,
                  color: Colors.white.withValues(alpha: 0.38),
                ),
              ),
            ],
            SizedBox(height: 16 * scale),
            Container(
              width: 28 * scale,
              height: 1,
              color: Colors.white.withValues(alpha: 0.08),
            ),
            SizedBox(height: 16 * scale),
            _buildBorderlessMiniTrackRow(
              accent: accent,
              scale: scale,
              hasTrack: hasTrack,
              title: hasTrack ? title : idleTitle,
              artist: hasTrack ? artist : idleSub,
              artUrl: artUrl,
              durSec: durSec,
            ),
          ],
        );

      case AodMode.dotMatrix:
        return const SizedBox.shrink();
    }
  }

  Widget _buildBorderlessMiniTrackRow({
    required Color accent,
    required double scale,
    required bool hasTrack,
    required String title,
    required String artist,
    required String? artUrl,
    required int durSec,
  }) {
    final thumbSide = 40 * scale;
    return SizedBox(
      width: 236 * scale,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              _buildCoverTile(
                side: thumbSide,
                radius: 11 * scale,
                accent: accent,
                artUrl: artUrl,
              ),
              SizedBox(width: 12 * scale),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'Onest',
                        fontSize: 14 * scale,
                        fontWeight: FontWeight.w600,
                        color: Colors.white.withValues(alpha: 0.90),
                      ),
                    ),
                    SizedBox(height: 2 * scale),
                    Text(
                      artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'Onest',
                        fontSize: 12 * scale,
                        fontWeight: FontWeight.w400,
                        color: Colors.white.withValues(alpha: 0.40),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (durSec > 0 && hasTrack) ...[
            SizedBox(height: 11 * scale),
            _buildMinimalHairlineProgress(accent, scale, durSec, showTimestamps: false),
          ],
        ],
      ),
    );
  }

  Widget _buildMinimalHairlineProgress(
    Color accent,
    double scale,
    int durSec, {
    required bool showTimestamps,
  }) {
    return StreamBuilder<Duration>(
      stream: audio.player.positionStream,
      initialData: audio.player.position,
      builder: (context, snap) {
        final pos = snap.data ?? Duration.zero;
        final frac = durSec > 0 ? (pos.inMilliseconds / (durSec * 1000.0)).clamp(0.0, 1.0) : 0.0;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 6 * scale,
              width: double.infinity,
              child: CustomPaint(
                painter: _HairlineProgressPainter(
                  frac: frac,
                  accent: accent,
                  showThumb: showTimestamps,
                ),
              ),
            ),
            if (showTimestamps) ...[
              SizedBox(height: 4 * scale),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _fmtDur(pos),
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontSize: 10.5 * scale,
                      fontWeight: FontWeight.w400,
                      fontFeatures: const [ui.FontFeature.tabularFigures()],
                      color: Colors.white.withValues(alpha: 0.32),
                    ),
                  ),
                  Text(
                    _fmtDur(Duration(seconds: durSec)),
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontSize: 10.5 * scale,
                      fontWeight: FontWeight.w400,
                      fontFeatures: const [ui.FontFeature.tabularFigures()],
                      color: Colors.white.withValues(alpha: 0.32),
                    ),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildSyncedLyricsStrip(Color accent, double scale, {bool singleLine = false}) {
    final (lData, lOff, lTempo) = AodService.instance.activeLyrics.value;
    if (lData == null || lData.synced.isEmpty) return const SizedBox.shrink();
    return StreamBuilder<Duration>(
      stream: audio.player.positionStream,
      initialData: audio.player.position,
      builder: (context, snap) {
        final posSec = effectiveLyricPositionSec(
          (snap.data ?? Duration.zero).inMilliseconds / 1000.0,
          offsetSec: lOff,
          tempo: lTempo,
          leadSec: 0.20,
        );
        final (line1, line2) = AodService.currentLyricPair(lData.synced, posSec);
        if (line1.isEmpty && line2.isEmpty) return const SizedBox.shrink();
        if (singleLine) {
          final activeText = line1.isNotEmpty ? line1 : line2;
          return Padding(
            padding: EdgeInsets.only(top: 12 * scale),
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              child: Text(
                activeText,
                key: ValueKey(activeText),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 12 * scale,
                  fontWeight: FontWeight.w500,
                  color: line1.isNotEmpty
                      ? Color.lerp(Colors.white, accent, 0.45)!.withValues(alpha: 0.80)
                      : Colors.white.withValues(alpha: 0.32),
                ),
              ),
            ),
          );
        }
        return Padding(
          padding: EdgeInsets.only(top: 14 * scale),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (line1.isNotEmpty)
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  child: Text(
                    line1,
                    key: ValueKey(line1),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontSize: 12.5 * scale,
                      fontWeight: FontWeight.w500,
                      color: Color.lerp(Colors.white, accent, 0.45)!.withValues(alpha: 0.82),
                    ),
                  ),
                ),
              if (line2.isNotEmpty) ...[
                SizedBox(height: 3 * scale),
                Text(
                  line2,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: 'Onest',
                    fontSize: 11.5 * scale,
                    fontWeight: FontWeight.w400,
                    color: Colors.white.withValues(alpha: 0.28),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildTransportRow({
    required Color accent,
    required double scale,
    required bool playing,
    required Track? cur,
  }) {
    final btnSize = 36 * scale;
    final icoSize = 20 * scale;
    final interactive = widget.interactiveControls;

    Widget ghostBtn(IconData icon, String tip, VoidCallback? onTap, {bool primary = false}) {
      return IconButton(
        tooltip: tip,
        onPressed: interactive ? onTap : null,
        style: IconButton.styleFrom(
          fixedSize: Size.square(primary ? btnSize * 1.12 : btnSize),
          minimumSize: Size.square(primary ? btnSize * 1.12 : btnSize),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          backgroundColor: Colors.transparent,
          side: BorderSide.none,
        ),
        icon: Icon(
          icon,
          size: primary ? icoSize * 1.24 : icoSize,
          color: primary
              ? Colors.white.withValues(alpha: 0.90)
              : Colors.white.withValues(alpha: 0.48),
        ),
      );
    }

    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ghostBtn(
          Icons.skip_previous_rounded,
          tr('Предыдущий'),
          cur == null
              ? null
              : () {
                  tick();
                  audio.skipToPrevious();
                },
        ),
        SizedBox(width: 14 * scale),
        ghostBtn(
          playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          playing ? tr('Пауза') : tr('Играть'),
          () async {
            tick();
            try {
              if (playing) {
                await audio.pause();
              } else if (cur != null) {
                await audio.play();
              } else {
                final list = await smartWave();
                if (list.isNotEmpty) {
                  await audio.playList(list, 0, more: smartWave, wave: true);
                }
              }
            } catch (_) {}
          },
          primary: true,
        ),
        SizedBox(width: 14 * scale),
        ghostBtn(
          Icons.skip_next_rounded,
          tr('Следующий'),
          cur == null
              ? null
              : () {
                  tick();
                  audio.skipToNext();
                },
        ),
      ],
    );

    if (!interactive) return row;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 10 * scale, vertical: 6 * scale),
        child: row,
      ),
    );
  }
}

class _HairlineProgressPainter extends CustomPainter {
  const _HairlineProgressPainter({
    required this.frac,
    required this.accent,
    this.showThumb = false,
  });

  final double frac;
  final Color accent;
  final bool showThumb;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2.0;
    final x = (size.width * frac).clamp(0.0, size.width);

    canvas.drawLine(
      Offset(0, cy),
      Offset(size.width, cy),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.11)
        ..strokeWidth = 1.6
        ..strokeCap = StrokeCap.round,
    );

    if (x > 0.5) {
      canvas.drawLine(
        Offset(0, cy),
        Offset(x, cy),
        Paint()
          ..color = accent.withValues(alpha: 0.90)
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round,
      );
    }

    if (showThumb) {
      canvas.drawCircle(
        Offset(x.clamp(2.4, math.max(2.4, size.width - 2.4)), cy),
        2.4,
        Paint()
          ..color = accent
          ..isAntiAlias = true,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HairlineProgressPainter old) =>
      old.frac != frac || old.accent != accent || old.showThumb != showThumb;
}

// ─────────────────────────────────────────────────────────────────────────────
// Layer A — Full-Screen Pure #000000 Live OLED Screen (`AodScreen`)
// ─────────────────────────────────────────────────────────────────────────────

class AodScreen extends StatefulWidget {
  const AodScreen({super.key});

  @override
  State<AodScreen> createState() => _AodScreenState();
}

class _AodScreenState extends State<AodScreen> {
  static const List<(double, double)> _neighborWalkOffsets = [
    (0.0, 0.0),
    (1.5, 0.0),
    (1.5, 1.5),
    (0.0, 1.5),
    (-1.5, 1.5),
    (-1.5, 0.0),
    (-1.5, -1.5),
    (0.0, -1.5),
  ];

  StreamSubscription<dynamic>? _proximitySub;
  Timer? _smartPixelTimer;
  Timer? _hintTimer;
  bool _pocketCovered = false;
  bool _showExitHint = true;
  int _elapsedSec = 0;
  double _dragDy = 0.0;

  @override
  void initState() {
    super.initState();
    final b = AodService.instance.config.value.brightness;
    unawaited(AodService.instance.enterHardwareAod(b));
    AodService.instance.config.addListener(_onConfigChanged);

    if (AodService.instance.isAndroid) {
      _proximitySub = AodService.proximityChannel.receiveBroadcastStream().listen((event) {
        final near = event == true;
        if (near == _pocketCovered || !mounted) return;
        setState(() => _pocketCovered = near);
        final targetB = near ? 0.01 : AodService.instance.config.value.brightness;
        unawaited(AodService.instance.setHardwareBrightness(targetB));
      }, onError: (_) {});
    }

    if (!_isFlutterTestEnv()) {
      // Every 15s advance Smart Pixels neighboring-pixel phase (swaps neighbors every 30s).
      _smartPixelTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (mounted && !_pocketCovered) {
          setState(() => _elapsedSec += 15);
        }
      });
      _hintTimer = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => _showExitHint = false);
      });
    }
  }

  void _onConfigChanged() {
    if (!_pocketCovered) {
      unawaited(
        AodService.instance.setHardwareBrightness(AodService.instance.config.value.brightness),
      );
    }
  }

  bool _exiting = false;
  bool _allowPop = false;

  Future<void> _exit() async {
    if (_exiting) return;
    _exiting = true;
    tick();
    await AodService.instance.exitHardwareAod();
    if (!mounted) return;
    setState(() => _allowPop = true);
    Navigator.of(context).pop();
  }

  @override
  void dispose() {
    AodService.instance.config.removeListener(_onConfigChanged);
    _proximitySub?.cancel();
    _smartPixelTimer?.cancel();
    _hintTimer?.cancel();
    unawaited(AodService.instance.exitHardwareAod());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Neighboring-pixel micro-walk (±1.5dp around origin every 45s) + crDroid Smart Pixels phase (every 30s).
    final walk = _neighborWalkOffsets[(_elapsedSec ~/ 45) % _neighborWalkOffsets.length];
    final smartPhase = (_elapsedSec ~/ 30) & 3;

    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          unawaited(_exit());
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: ValueListenableBuilder<AodConfig>(
          valueListenable: AodService.instance.config,
          builder: (context, cfg, _) {
            return Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _exit,
                  onVerticalDragStart: (_) => _dragDy = 0.0,
                  onVerticalDragUpdate: (d) => _dragDy += d.delta.dy,
                  onVerticalDragEnd: (d) {
                    final vel = d.primaryVelocity ?? 0.0;
                    if (vel < -220 || _dragDy < -56) {
                      _exit();
                    }
                    _dragDy = 0.0;
                  },
                  child: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 28),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Center(
                            child: Transform.translate(
                              offset: Offset(walk.$1, walk.$2),
                              child: AodCanvasView(config: cfg),
                            ),
                          ),
                          Align(
                            alignment: Alignment.bottomCenter,
                            child: IgnorePointer(
                              child: AnimatedOpacity(
                                opacity: _showExitHint ? 0.30 : 0.0,
                                duration: const Duration(milliseconds: 700),
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: Text(
                                    tr('Нажми на экран — выход'),
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontFamily: 'Onest',
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w400,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // crDroid-style Smart Pixels physical-pixel mask (swaps neighboring pixels every 30s).
                if (cfg.smartPixels != AodSmartPixels.off)
                  Positioned.fill(
                    child: SmartPixelsOverlay(
                      mode: cfg.smartPixels,
                      phaseStep: smartPhase,
                    ),
                  ),

                // Pocket / face-down proximity sensor 100% blackout curtain + touch lock.
                if (_pocketCovered)
                  const Positioned.fill(
                    child: AbsorbPointer(
                      absorbing: true,
                      child: ColoredBox(color: Colors.black),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// AOD Studio Customizer Page (`AodStudioPage`)
// ─────────────────────────────────────────────────────────────────────────────

class AodStudioPage extends StatefulWidget {
  const AodStudioPage({super.key, this.initialMode});

  final AodMode? initialMode;

  @override
  State<AodStudioPage> createState() => _AodStudioPageState();
}

class _AodStudioPageState extends State<AodStudioPage> with WidgetsBindingObserver {
  bool _canDrawOverlays = true;
  bool _userMutatedMode = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initStudio());
    _refreshCaps();
  }

  Future<void> _initStudio() async {
    await AodService.instance.init();
    if (!mounted || _userMutatedMode) return;
    final initialMode = widget.initialMode;
    if (initialMode != null) {
      final current = AodService.instance.config.value;
      if (current.mode != initialMode) {
        await AodService.instance.updateConfig(current.copyWith(mode: initialMode));
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshCaps();
    }
  }

  Future<void> _refreshCaps() async {
    final caps = await AodService.instance.getCapabilities();
    if (!mounted) return;
    setState(() {
      _canDrawOverlays = caps['canDrawOverlays'] == true;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _mutate(AodConfig Function(AodConfig c) fn) {
    final prev = AodService.instance.config.value;
    final next = fn(prev);
    if (next.mode != prev.mode) {
      _userMutatedMode = true;
    }
    unawaited(AodService.instance.updateConfig(next));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final w = MediaQuery.sizeOf(context).width;
    final narrow = w < 380;

    return ListenableBuilder(
      listenable: Listenable.merge([AodService.instance.config, appLang]),
      builder: (context, _) {
        final cfg = AodService.instance.config.value;
        final accent = resolveAodTintColor(
          cfg.tint,
          coverColor: AodService.instance.coverAccent.value,
        );
        final spLabel = cfg.smartPixels == AodSmartPixels.off
            ? tr('Мягкий сдвиг пикселей')
            : tr('Smart Pixels · {p}% выкл')
                .replaceAll('{p}', '${cfg.smartPixels.percentOff}');

        final bodyList = ListView(
          padding: EdgeInsets.fromLTRB(narrow ? 10 : 16, 8, narrow ? 10 : 16, 36),
          children: [
            // Live Pure #000000 OLED Preview Bezel
            Container(
              decoration: BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.32), width: 1.0),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 268),
                    child: AodCanvasView(
                      config: cfg,
                      compactPreview: true,
                    ),
                  ),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0A090E),
                      border: Border(
                        top: BorderSide(color: Colors.white.withValues(alpha: 0.06), width: 0.8),
                      ),
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.grid_4x4_rounded, size: 15, color: accent),
                            const SizedBox(width: 6),
                            Text(
                              spLabel,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Colors.white.withValues(alpha: 0.62),
                              ),
                            ),
                          ],
                        ),
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: cs.primary,
                            foregroundColor: cs.onPrimary,
                            visualDensity: VisualDensity.compact,
                            shape: const StadiumBorder(),
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          ),
                          onPressed: () {
                            tick();
                            AodService.instance.openAodScreen(context);
                          },
                          icon: const Icon(Icons.aod_rounded, size: 17),
                          label: Text(
                            tr('Запустить AOD'),
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            // 1. Display Mode — Clean Uniform 2×3 Grid (First 2: Глаз Poly & Пластинка)
            SettingsGroup(
              title: tr('Режим экрана'),
              rows: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: GridView.count(
                    crossAxisCount: 2,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    childAspectRatio: narrow ? 1.62 : 1.90,
                    children: [
                      for (final (m, ico) in const [
                        (AodMode.dotMatrix, Icons.blur_on_rounded),
                        (AodMode.track, Icons.music_note_rounded),
                        (AodMode.logo, Icons.auto_awesome_rounded),
                        (AodMode.combo, Icons.horizontal_split_rounded),
                      ])
                        _ModeSelectCard(
                          label: aodModeLabel(m),
                          subtitle: aodModeSubtitle(m),
                          icon: ico,
                          selected: cfg.mode == m,
                          onTap: () {
                            tick();
                            _mutate((c) => c.copyWith(mode: m));
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),

            // 2. Mode-specific options
            if (cfg.mode == AodMode.logo)
              SettingsGroup(
                title: tr('Вариация логотипа Poly'),
                rows: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 14),
                    child: GridView.count(
                      crossAxisCount: 3,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      childAspectRatio: narrow ? 0.96 : 1.10,
                      children: [
                        for (final v in AodLogoVariant.values)
                          _LogoVariantTile(
                            variant: v,
                            accent: accent,
                            selected: cfg.logoVariant == v,
                            onTap: () {
                              tick();
                              _mutate((c) => c.copyWith(logoVariant: v));
                            },
                          ),
                      ],
                    ),
                  ),
                ],
              ),

            if (cfg.mode == AodMode.track)
              SettingsGroup(
                title: tr('Вид обложки трека'),
                rows: [
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: PillSwitch(
                      dense: true,
                      items: [
                        (Icons.crop_square_rounded, tr('Матовая обложка')),
                        (Icons.album_rounded, tr('Крутящийся винил')),
                      ],
                      selected: cfg.vinylCoverInTrack ? 1 : 0,
                      onChanged: (i) {
                        tick();
                        _mutate((c) => c.copyWith(vinylCoverInTrack: i == 1));
                      },
                    ),
                  ),
                ],
              ),

            // 3. Tint, Smart Pixels Burn-In Protection & OLED Elements
            SettingsGroup(
              title: tr('Палитра и элементы OLED'),
              rows: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const SettingsIcon(Icons.palette_outlined),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              '${tr('Оттенок')}: ${aodTintLabel(cfg.tint)}',
                              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (final t in AodTint.values)
                            _TintSwatch(
                              tint: t,
                              color: resolveAodTintColor(
                                t,
                                coverColor: AodService.instance.coverAccent.value,
                              ),
                              selected: cfg.tint == t,
                              onTap: () {
                                tick();
                                _mutate((c) => c.copyWith(tint: t));
                              },
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                settingsDivider(cs),
                // crDroid-style Smart Pixels burn-in protection selector
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const SettingsIcon(Icons.grid_4x4_rounded),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  tr('Умные пиксели'),
                                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  tr('Поочерёдно гасит соседние пиксели против выгорания'),
                                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          for (var i = 0; i < AodSmartPixels.values.length; i++) ...[
                            if (i > 0) const SizedBox(width: 6),
                            Expanded(
                              child: _SmartPixelChip(
                                label: aodSmartPixelsLabel(AodSmartPixels.values[i]),
                                selected: cfg.smartPixels == AodSmartPixels.values[i],
                                onTap: () {
                                  tick();
                                  _mutate((c) => c.copyWith(smartPixels: AodSmartPixels.values[i]));
                                },
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
                if (cfg.mode != AodMode.dotMatrix) ...[
                  settingsDivider(cs),
                  SwitchListTile(
                    tileColor: Colors.transparent,
                    secondary: const SettingsIcon(Icons.schedule_rounded),
                    title: Text(tr('Часы и дата')),
                    subtitle: Text(tr('Минималистичное время и серия треков')),
                    value: cfg.showClock,
                    onChanged: (v) {
                      tick();
                      _mutate((c) => c.copyWith(showClock: v));
                    },
                  ),
                  if (cfg.mode != AodMode.logo) ...[
                    settingsDivider(cs),
                    SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.lyrics_rounded),
                      title: Text(tr('Синхронный текст (караоке)')),
                      subtitle: Text(tr('Две живые строчки песни на чёрном OLED')),
                      value: cfg.showLyrics,
                      onChanged: (v) {
                        tick();
                        _mutate((c) => c.copyWith(showLyrics: v));
                      },
                    ),
                  ],
                  if (cfg.mode != AodMode.combo) ...[
                    settingsDivider(cs),
                    SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.tune_rounded),
                      title: Text(tr('Кнопки управления')),
                      subtitle: Text(tr('Назад, пауза и вперёд прямо на AOD')),
                      value: cfg.showControls,
                      onChanged: (v) {
                        tick();
                        _mutate((c) => c.copyWith(showControls: v));
                      },
                    ),
                  ],
                ],
                settingsDivider(cs),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const SettingsIcon(Icons.brightness_low_rounded),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              tr('Яркость OLED'),
                              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                            ),
                          ),
                          Text(
                            '${(cfg.brightness * 100).round()}%',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: cs.primary,
                            ),
                          ),
                        ],
                      ),
                      Slider(
                        value: cfg.brightness.clamp(0.05, 0.25),
                        min: 0.05,
                        max: 0.25,
                        divisions: 20,
                        onChanged: (v) => _mutate((c) => c.copyWith(brightness: v)),
                      ),
                    ],
                  ),
                ),
              ],
            ),

            // 4. Auto-AOD on Screen Off
            SettingsGroup(
              title: tr('Автозапуск при блокировке'),
              rows: [
                SwitchListTile(
                  tileColor: Colors.transparent,
                  secondary: const SettingsIcon(Icons.lock_clock_rounded),
                  title: Text(tr('Включать AOD при выключении экрана')),
                  subtitle: Text(tr('Автоматически поверх блокировки, пока играет музыка')),
                  value: cfg.autoScreenOff,
                  onChanged: (v) {
                    tick();
                    _mutate((c) => c.copyWith(autoScreenOff: v));
                  },
                ),
                if (cfg.autoScreenOff) ...[
                  settingsDivider(cs),
                  SwitchListTile(
                    tileColor: Colors.transparent,
                    secondary: const SettingsIcon(Icons.bolt_rounded),
                    title: Text(tr('Только на зарядке')),
                    subtitle: Text(tr('Беречь батарею, когда кабель не подключён')),
                    value: cfg.autoChargingOnly,
                    onChanged: (v) {
                      tick();
                      _mutate((c) => c.copyWith(autoChargingOnly: v));
                    },
                  ),
                  settingsDivider(cs),
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: SettingsIcon(
                      _canDrawOverlays ? Icons.verified_rounded : Icons.layers_rounded,
                    ),
                    title: Text(
                      _canDrawOverlays
                          ? tr('Запуск из фона разрешён')
                          : tr('Разрешить показ поверх блокировки'),
                    ),
                    subtitle: Text(
                      _canDrawOverlays
                          ? tr('AOD откроется даже при блокировке с главного экрана')
                          : tr('Нужно в Android 10–16, чтобы включать AOD вне приложения'),
                    ),
                    trailing: _canDrawOverlays
                        ? Icon(Icons.check_circle_rounded, color: cs.primary)
                        : FilledButton.tonal(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              shape: const StadiumBorder(),
                            ),
                            onPressed: () {
                              tick();
                              AodService.instance.requestOverlayPermission();
                            },
                            child: Text(tr('Разрешить')),
                          ),
                  ),
                ],
              ],
            ),
          ],
        );

        return Scaffold(
          appBar: AppBar(
            title: const Text('Always-On Display'),
            actions: [
              IconButton(
                tooltip: tr('Запустить AOD'),
                onPressed: () {
                  tick();
                  AodService.instance.openAodScreen(context);
                },
                icon: const Icon(Icons.aod_rounded),
              ),
            ],
          ),
          body: w < 680
              ? bodyList
              : Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: bodyList,
                  ),
                ),
        );
      },
    );
  }
}

class _SmartPixelChip extends StatelessWidget {
  const _SmartPixelChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected ? cs.primaryContainer : cs.surfaceContainerHighest.withValues(alpha: 0.45),
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? cs.primary : cs.outlineVariant.withValues(alpha: 0.25),
              width: selected ? 1.4 : 0.8,
            ),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
              color: selected ? cs.onPrimaryContainer : cs.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

class _ModeSelectCard extends StatelessWidget {
  const _ModeSelectCard({
    required this.label,
    required this.subtitle,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String subtitle;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? cs.primaryContainer.withValues(alpha: 0.82)
          : cs.surfaceContainerHighest.withValues(alpha: 0.42),
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: selected ? cs.primary : cs.outlineVariant.withValues(alpha: 0.26),
              width: selected ? 1.5 : 0.8,
            ),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 19,
                color: selected ? cs.onPrimaryContainer : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                        color: selected ? cs.onPrimaryContainer : cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.25,
                        color: (selected ? cs.onPrimaryContainer : cs.onSurfaceVariant)
                            .withValues(alpha: 0.72),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LogoVariantTile extends StatelessWidget {
  const _LogoVariantTile({
    required this.variant,
    required this.accent,
    required this.selected,
    required this.onTap,
  });

  final AodLogoVariant variant;
  final Color accent;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: selected ? accent : cs.outlineVariant.withValues(alpha: 0.30),
            width: selected ? 1.6 : 0.8,
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Expanded(
              child: Center(
                child: PolyAodLogo(
                  variant: variant,
                  accent: accent,
                  playing: false,
                  size: 38,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              aodLogoVariantLabel(variant),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? Colors.white : Colors.white.withValues(alpha: 0.62),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TintSwatch extends StatelessWidget {
  const _TintSwatch({
    required this.tint,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final AodTint tint;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final onCol = color.computeLuminance() > 0.45 ? const Color(0xFF141318) : Colors.white;
    return Tooltip(
      message: aodTintLabel(tint),
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          width: 40,
          height: 40,
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? cs.onSurface : Colors.transparent,
              width: 2.0,
            ),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color,
            ),
            child: Center(
              child: selected
                  ? Icon(Icons.check_rounded, size: 18, color: onCol)
                  : (tint == AodTint.cover
                      ? Icon(Icons.album_rounded, size: 16, color: onCol.withValues(alpha: 0.85))
                      : (tint == AodTint.theme
                          ? Icon(
                              Icons.auto_awesome_rounded,
                              size: 15,
                              color: onCol.withValues(alpha: 0.85),
                            )
                          : null)),
            ),
          ),
        ),
      ),
    );
  }
}
