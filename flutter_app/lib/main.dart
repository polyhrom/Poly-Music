import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui show Gradient;
import 'dart:ui' show BlurStyle, ImageFilter, MaskFilter, lerpDouble;

import 'package:app_links/app_links.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture, TargetPlatform, ValueListenable, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:path_provider/path_provider.dart';

import 'album_page.dart';
import 'ambient_pulse.dart';
import 'anim_settings.dart';
import 'api.dart';
import 'aod_studio.dart';
import 'app_gradient.dart';
import 'art.dart';
import 'artist_avatars.dart';
import 'artist_page.dart';
import 'audio.dart';
import 'avatar.dart' show PolyStarburstMark;
import 'auth_page.dart';
import 'blend.dart';
import 'color_pipette.dart' show appScreenBoundaryKey, screenPipetteArmed;
import 'confirm_dialog.dart';
import 'dont_recommend_sheet.dart' show showDontRecommendSheet;
import 'desktop/desktop_history_view.dart' show resetDesktopHistoryMemoryCache;
import 'desktop/desktop_home_view.dart' show resetDesktopHomeMemoryCache;
import 'desktop/desktop_library_view.dart' show resetDesktopLibraryMemoryCache;
import 'desktop/desktop_profile_view.dart' show resetDesktopProfileMemoryCache;
import 'desktop/desktop_progress_bar.dart'
    show DesktopProgressFrame, DesktopTopProgressPainter, sampleProgressAudioEnergy;
import 'desktop/desktop_shell.dart';
import 'desktop/desktop_week_view.dart' show resetDesktopWeekMemoryCache;
import 'desktop/poly_connect.dart';
import 'desktop/win_just_audio.dart';
import 'desktop/win_platform_service.dart';
import 'history.dart' show historyVersion, listenHistory;
import 'http_proxy.dart';
import 'i18n.dart';
import 'import_page.dart';
import 'lava_glass.dart';
import 'library_page.dart';
import 'lyric_hit.dart';
import 'maintenance.dart';
import 'marquee.dart';
import 'notifications.dart';
import 'offline_manager.dart';
import 'platform_power_net.dart';
import 'player_extras.dart';
import 'profile_page.dart';
import 'push.dart';
import 'responsive.dart';
import 'search_extras.dart' show FriendsNowRow, LyricHitCard;
import 'selection.dart';
import 'flow_surface.dart'
    show
        FlowPlasmaTarget,
        FlowSurfaceCanvas,
        FlowSurfaceMode,
        FlowTextVeil,
        FlowTrackRowHighlight,
        kFlowSpectralColors;
import 'poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import 'search_source_preset.dart'
    show
        activeSearchSource,
        customSearchPreset,
        ensureSearchSourcePrefsLoaded,
        fetchArtistServerFallback,
        kCustomSearchSourceId,
        normalizeArtistSource,
        normalizeSearchSourceId,
        resolveQuickSearchSources,
        searchWithSelectedSource,
        setActiveSearchSource,
        showCustomSearchPresetSheet;
import 'search_source_wheel.dart' show SearchSourceWheelPicker;
import 'settings_page.dart';
import 'shared_playlist_page.dart';
import 'smart_wave.dart';
import 'track_radio.dart' show initTrackRadioSettings;
import 'snow_overlay.dart';
import 'social.dart';
import 'updater.dart' show AppUpdater, FloatingUpdateBar;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'src/rust/frb_generated.dart';
import 'stats_tiles.dart' show artistAvatarLookup;
import 'sync.dart';
import 'theme.dart';
import 'together.dart';
import 'wave_collection_page.dart' show WaveCollectionArtwork;
import 'wave_collections.dart'
    show
        WaveArtistPick,
        WaveCollection,
        buildPersonalMixes,
        buildRecommendedArtists,
        fetchWaveHub,
        openWaveCollection,
        playArtistWave,
        safeLookupArtistAvatar,
        schedulePrewarmPersonalMixes,
        waveMixesCacheVersion;
import 'wave_sheet.dart';
import 'web_core.dart';
import 'ws_client.dart';

late PolyAudioHandler audio;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final sw = startupClock..start();
  final marks = <String>[];
  Future<T> timed<T>(String name, Future<T> f) => f.then((v) {
        marks.add('$name ${sw.elapsedMilliseconds}');
        return v;
      });
  if (kIsWeb) {
    await timed('proxy_cfg', initSystemHttpProxy());
    RustLib.initMock(api: WebRustCore());
  } else {
    // Overlap OS proxy lookup (direct Win32 registry FFI on Windows) with Rust FFI load.
    await Future.wait<void>([
      timed('proxy_cfg', initSystemHttpProxy()),
      timed('rust', RustLib.init()),
    ]);
  }
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux)) {
    registerWindowsJustAudio();
  }
  // Wire session hooks before restoring session so early 401/account switches are safe.
  onResetUiMemoryCaches = _resetAllUiMemoryCaches;
  wireAccountSyncHooks();
  // Independent steps run side by side; only the library waits for its folder.
  await Future.wait([
    if (!kIsWeb) timed('proxy', start()),
    timed('account', Api.instance.restore()),
    timed('library', () async {
      if (!kIsWeb) {
        final support = (await getApplicationSupportDirectory()).path;
        await initLibrary(dataDir: support);
        await setOfflineDir(dir: '$support/offline');
      }
      await loadSettings();
    }()),
    timed(
      'audio',
      AudioService.init(
        builder: PolyAudioHandler.new,
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'com.polyhrom.poly_music.audio',
          androidNotificationChannelName: 'Poly Music',
          androidNotificationOngoing: true,
          // The star (kept by res/raw/keep.xml): looked up by name, so a shrunk-away icon crashes playback.
          androidNotificationIcon: 'drawable/ic_star_mono',
        ),
      ).then((h) => audio = h),
    ),
  ]);
  artistAvatarLookup = lookupArtistAvatar;
  final restoredId = Api.instance.signedIn ? (Api.instance.account.value?.id ?? 0) : 0;
  await Future.wait<void>([
    getSetting(key: 'audio_fade').then((v) {
      audio.fadeSec = int.tryParse(v ?? '') ?? 0;
    }).catchError((_) {}),
    audio.loadAudioSettings(),
    initWaveSettings(),
    initTrackRadioSettings(),
    if (restoredId > 0) ensureLocalAccountOwnership(restoredId),
  ]);
  if (Api.instance.signedIn) {
    // Hydrate saved playback asynchronously so up to 51 FFI track reconstructions don't block first frame.
    unawaited(timed('restore_playback', audio.restoreLastPlayback()).catchError((_) {}));
  }
  if (!kIsWeb) {
    if (!_isDesktopNative) {
      unawaited(AodService.instance.init());
    }
    unawaited(OfflineManager.instance.init());
  }
  startupReport = marks.join(' · ');
  WidgetsBinding.instance.addPostFrameCallback((_) => startupReport = '$startupReport · кадр ${sw.elapsedMilliseconds}');
  _startSync();
  _startPresence();
  if (!kIsWeb) {
    unawaited(
      PlatformPowerNet.init(
        playbackStateStream: audio.playbackState,
        initialPlaybackState: audio.playbackState.valueOrNull,
        proxyUrlProvider: () => audio.current?.url,
      ),
    );
  }
  WidgetsBinding.instance.addObserver(_playbackLifecycleObserver);
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux)) {
    unawaited(WinPlatformService.instance.init());
  }
  unawaited(PolyConnectService.instance.init());
  // The profile tab is built lazily on mobile: assemble it in the background so it opens at once.
  if (!_isDesktopNative) {
    Future.delayed(const Duration(seconds: 3), prewarmProfile);
  }
  configureArtCache();
  runApp(const PolyApp());
  // The audio handler lives outside the widget tree; give it a messenger so it
  // can show snackbars (e.g. «Трек недоступен — пропускаю») on playback errors.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final ctx = rootContext;
    if (ctx != null) audio.messenger = ScaffoldMessenger.of(ctx);
  });
}

class _PlaybackLifecycleObserver with WidgetsBindingObserver {
  AppLifecycleState _state = AppLifecycleState.resumed;

  _PlaybackLifecycleObserver() {
    animPausePolicy.addListener(_syncAmbientPause);
  }

  void _syncAmbientPause() {
    if (_isDesktopNative) return;
    final paused = switch (animPausePolicy.value) {
      AnimPausePolicy.never => false,
      AnimPausePolicy.minimized => _state == AppLifecycleState.paused ||
          _state == AppLifecycleState.hidden ||
          _state == AppLifecycleState.detached,
      AnimPausePolicy.unfocused => _state != AppLifecycleState.resumed,
    };
    AmbientPulse.instance.setPaused(paused);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _state = state;
    _syncAmbientPause();
    if (state == AppLifecycleState.resumed && !_isDesktopNative) {
      unawaited(AppUpdater.instance.syncAndroidBackgroundDownload());
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      try {
        unawaited(audio.flushPlaybackState().catchError((_) {}));
      } catch (_) {}
    }
  }
}

final _playbackLifecycleObserver = _PlaybackLifecycleObserver();

/// How long the last start took, step by step (ms since main), shown in Settings.
String startupReport = '';
final startupClock = Stopwatch();

/// A context that survives the whole app lifetime, for services that need to
/// reach the root ScaffoldMessenger (the audio handler is not a widget).
BuildContext? rootContext;

/// «В сети» / «Слушает …» for friends: a ping every 90 s while the app is open or
/// playing, and on every track change. Incognito sends no track.
void _startPresence() {
  Map<String, dynamic>? playing() {
    final t = audio.current;
    if (t == null || !audio.player.playing || incognitoOn.value) return null;
    final art = t.artwork;
    final safeId = t.source == 'local' ? 'local' : t.id;
    return {'source': t.source, 'id': safeId, 'title': t.title, 'artist': t.artist, 'artwork': art != null && art.startsWith('https://') ? art : null};
  }

  Future<void> ping() async {
    if (!Api.instance.signedIn) return;
    final lc = WidgetsBinding.instance.lifecycleState;
    final open = _isDesktopNative
        ? WinPlatformService.instance.isWindowVisible &&
            (lc == null ||
                lc == AppLifecycleState.resumed ||
                lc == AppLifecycleState.inactive)
        : lc == AppLifecycleState.resumed;
    if (!open && !audio.player.playing) return;
    try {
      await Api.instance.presence(playing());
    } catch (_) {}
  }

  String? last;
  audio.mediaItem.listen((m) {
    if (m?.id == last) return;
    last = m?.id;
    ping();
  });
  audio.player.playingStream.distinct().listen((_) => ping());
  if (_isDesktopNative) {
    WinPlatformService.instance.hiddenToTray.addListener(() {
      if (!WinPlatformService.instance.hiddenToTray.value) {
        ping();
      }
    });
  }
  Timer.periodic(const Duration(seconds: 90), (_) => ping());
  ping();
}

void _resetAllUiMemoryCaches() {
  unreadNotifications.value = 0;
  clearArtistAvatarsCache();
  resetPushRegistrationState();
  invalidateProfileCache();
  resetOwnProfileMemoryCache();
  resetDesktopProfileMemoryCache();
  resetLibraryMemoryCaches();
  resetDesktopHomeMemoryCache();
  resetDesktopLibraryMemoryCache();
  resetDesktopHistoryMemoryCache();
  resetDesktopWeekMemoryCache();
  OfflineManager.instance.resetForAccountSwitch();
}

/// Account sync: instant push/pull via WebSocket + reactive local hooks, plus a
/// 10-minute fallback poll; screens reload when a sync changed something.
void _startSync() {
  onResetUiMemoryCaches = _resetAllUiMemoryCaches;
  ensureSyncHooks();
  WsClient.instance.isAudioPlaying = () => audio.player.playing;
  WsClient.instance.start();
  var wasIn = Api.instance.signedIn;
  var prevAccountId = Api.instance.account.value?.id ?? 0;
  void run() => syncNow().catchError((_) {});
  void onLocalMutation() {
    if (!isApplyingRemote) scheduleSync();
  }

  void teardownSession({required bool reconnectWs}) {
    cancelScheduledSync();
    WsClient.instance.disconnect();
    if (Together.instance.active) {
      unawaited(Together.instance.leave());
    }
    _resetAllUiMemoryCaches();
    unawaited(audio.stop().catchError((_) {}));
    unawaited(audio.clearLastPlayback().catchError((_) {}));
    waveBans.value = const [];
    waveTrackBans.value = const [];
    waveStreak.value = const WaveStreakState();
    if (reconnectWs) {
      unawaited(WsClient.instance.connect());
    }
  }

  Api.instance.account.addListener(() {
    final nowIn = Api.instance.signedIn;
    final curId = Api.instance.account.value?.id ?? 0;
    final switchedAccount =
        nowIn && wasIn && curId > 0 && prevAccountId > 0 && curId != prevAccountId;
    if (switchedAccount) {
      teardownSession(reconnectWs: true);
    }
    if ((nowIn && !wasIn) || switchedAccount) {
      run();
      refreshWaveState();
    }
    if (!nowIn && wasIn) {
      teardownSession(reconnectWs: false);
    }
    wasIn = nowIn;
    prevAccountId = nowIn ? curId : 0;
  });
  favoritesVersion.addListener(onLocalMutation);
  playlistsVersion.addListener(onLocalMutation);
  profileVersion.addListener(onLocalMutation);
  syncVersion.addListener(() {
    runApplyingRemoteSync(() {
      favoritesVersion.value++;
      playlistsVersion.value++;
      profileVersion.value++;
    });
  });
  if (wasIn) {
    run();
  }
  Timer.periodic(const Duration(minutes: 10), (_) => run());
}

bool get _isDesktopNative =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.macOS);

class _InstantPageTransitionsBuilder extends PageTransitionsBuilder {
  const _InstantPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) =>
      child;
}

const PageTransitionsTheme _instantPageTransitionsTheme = PageTransitionsTheme(
  builders: {
    TargetPlatform.android: _InstantPageTransitionsBuilder(),
    TargetPlatform.iOS: _InstantPageTransitionsBuilder(),
    TargetPlatform.linux: _InstantPageTransitionsBuilder(),
    TargetPlatform.macOS: _InstantPageTransitionsBuilder(),
    TargetPlatform.windows: _InstantPageTransitionsBuilder(),
    TargetPlatform.fuchsia: _InstantPageTransitionsBuilder(),
  },
);

class PolyApp extends StatelessWidget {
  const PolyApp({super.key});
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: Listenable.merge([
          appLang,
          themePreset,
          themeAccent,
          appGradient,
          animQuality,
        ]),
        builder: (context, _) {
          final lang = appLang.value;
          final preset = themePreset.value;
          final accent = themeAccent.value;
          final grad = appGradient.value;
          final quality = animQuality.value;
          final base = resolveAppTheme(
            presetId: preset,
            accentId: accent,
            wallpaperSeedColor: wallpaperSeed,
          );
          final useGlass = grad.on || (_isDesktopNative && grad.mode == 'track');
          var theme = useGlass ? glassTheme(base, vivid: grad.vivid) : base;
          if (quality == AnimationQuality.off) {
            theme = theme.copyWith(
              pageTransitionsTheme: _instantPageTransitionsTheme,
            );
          }
          return MaterialApp(
            key: ValueKey(lang),
            navigatorKey: appNavigatorKey,
            title: 'Poly Music',
            debugShowCheckedModeBanner: false,
            // With the gradient on, the pages are see-through and it shows behind them all.
            theme: theme,
            // Signing in is required: no session → the sign-in screen instead of the app.
            home: ValueListenableBuilder<Account?>(
              valueListenable: Api.instance.account,
              builder: (context, acc, _) {
                if (acc == null) return const AuthPage();
                final shellKey = ValueKey('shell_gen_${Api.instance.sessionGeneration}');
                return _isDesktopNative
                    ? DesktopShell(key: shellKey)
                    : Shell(key: shellKey);
              },
            ),
            builder: (context, child) {
              rootContext = context;
              try {
                final m = ScaffoldMessenger.maybeOf(context);
                if (m != null) audio.messenger = m;
              } catch (_) {}
              Widget body = ClampedTextScale.app(
                child: _Fit(
                  child: _PipetteBoundaryHost(
                    child: GradientBackdrop(child: child!),
                  ),
                ),
              );
              if (!_isDesktopNative) {
                body = Stack(
                  fit: StackFit.expand,
                  alignment: Alignment.topLeft,
                  children: [
                    body,
                    const Positioned.fill(child: SnowOverlay()),
                  ],
                );
              }
              if (quality == AnimationQuality.off) {
                final mq = MediaQuery.of(context);
                if (!mq.disableAnimations) {
                  body = MediaQuery(
                    data: mq.copyWith(disableAnimations: true),
                    child: body,
                  );
                }
              }
              return body;
            },
          );
        },
      );
}

class _PipetteBoundaryHost extends StatefulWidget {
  const _PipetteBoundaryHost({required this.child});
  final Widget child;

  @override
  State<_PipetteBoundaryHost> createState() => _PipetteBoundaryHostState();
}

class _PipetteBoundaryHostState extends State<_PipetteBoundaryHost> {
  final GlobalKey _childKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: screenPipetteArmed,
      builder: (context, armed, c) => armed
          ? RepaintBoundary(key: appScreenBoundaryKey, child: c!)
          : c!,
      child: KeyedSubtree(key: _childKey, child: widget.child),
    );
  }
}

/// Wide screens (an unfolded foldable, a tablet, landscape): the app stays a
/// phone-like column in the middle instead of stretching lists and covers edge to edge.
class _Fit extends StatelessWidget {
  const _Fit({required this.child});
  final Widget child;
  static const maxWidth = 720.0;

  @override
  Widget build(BuildContext context) {
    if (_isDesktopNative) return child;
    final mq = MediaQuery.of(context);
    if (ScreenLayout.isCockpitSize(mq.size)) return child;
    if (mq.size.width <= maxWidth + 40) return child;
    return ColoredBox(
      color: Theme.of(context).colorScheme.surface,
      child: Center(
        child: SizedBox(
          width: maxWidth,
          child: MediaQuery(
            data: mq.copyWith(
              size: Size(maxWidth, mq.size.height),
              padding: mq.padding.copyWith(left: 0, right: 0),
              viewPadding: mq.viewPadding.copyWith(left: 0, right: 0),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Live 0..1 progress of the full-screen mobile player curtain so the underlying
/// [Shell] curved-bottom card smoothly glides upward into the frosted top curtain
/// (Image 1) and slides right back down into the MiniPlayer cradle (Image 2).
final ValueNotifier<double> playerSheetOpenProgress = ValueNotifier<double>(0.0);
int _activePlayerSheetToken = 0;

const double _kCurtainBottomRadius = 34.0;
const double _kCurtainExtraHeight = 56.0;
const Color _kPlayerDockBg = Color(0xFF08090C);

class _PlayerSheetTransitionHost extends StatefulWidget {
  const _PlayerSheetTransitionHost({
    required this.animation,
    required this.dragOffset,
    required this.travelDistance,
    required this.child,
  });

  final Animation<double> animation;
  final ValueListenable<double> dragOffset;
  final double travelDistance;
  final Widget child;

  @override
  State<_PlayerSheetTransitionHost> createState() =>
      _PlayerSheetTransitionHostState();
}

class _PlayerSheetTransitionHostState extends State<_PlayerSheetTransitionHost> {
  late final int _token;

  @override
  void initState() {
    super.initState();
    _token = ++_activePlayerSheetToken;
    widget.animation.addListener(_sync);
    widget.dragOffset.addListener(_sync);
    _sync();
  }

  @override
  void didUpdateWidget(covariant _PlayerSheetTransitionHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      oldWidget.animation.removeListener(_sync);
      widget.animation.addListener(_sync);
    }
    if (oldWidget.dragOffset != widget.dragOffset) {
      oldWidget.dragOffset.removeListener(_sync);
      widget.dragOffset.addListener(_sync);
    }
    _sync();
  }

  void _sync() {
    if (_activePlayerSheetToken != _token) return;
    final open = widget.animation.value.clamp(0.0, 1.0);
    final travel = math.max(1.0, widget.travelDistance);
    final dragFrac = (widget.dragOffset.value / travel).clamp(0.0, 1.0);
    final next = (open * (1.0 - dragFrac)).clamp(0.0, 1.0);
    if ((playerSheetOpenProgress.value - next).abs() > 0.0005) {
      playerSheetOpenProgress.value = next;
    }
  }

  @override
  void dispose() {
    widget.animation.removeListener(_sync);
    widget.dragOffset.removeListener(_sync);
    final tok = _token;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_activePlayerSheetToken == tok) {
        playerSheetOpenProgress.value = 0.0;
      }
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _PlayerSheetRoute extends PageRouteBuilder<void> {
  _PlayerSheetRoute({
    required this.dragProgress,
    required this.dragOffset,
    required super.pageBuilder,
    required super.transitionsBuilder,
  }) : super(
          opaque: false,
          barrierDismissible: false,
          transitionDuration: const Duration(milliseconds: 420),
          reverseTransitionDuration: const Duration(milliseconds: 320),
        );

  final ValueNotifier<double> dragProgress;
  final ValueNotifier<double> dragOffset;

  @override
  void dispose() {
    dragProgress.dispose();
    dragOffset.dispose();
    super.dispose();
  }
}

void _dismissKeyboardAndFocus() {
  final primary = FocusManager.instance.primaryFocus;
  if (primary == null || primary is FocusScopeNode) return;
  primary.unfocus();
  unawaited(
    SystemChannels.textInput
        .invokeMethod<void>('TextInput.hide')
        .catchError((_) {}),
  );
}

/// Full-screen mobile player route: the curved-bottom app card glides upward
/// into a refined top swipe-down pill while the pitch-black player rises
/// seamlessly underneath it and the cover art morphs via Hero.
Future<void> openPlayer(BuildContext context, {int initialTab = 0}) {
  _dismissKeyboardAndFocus();
  final dragProgress = ValueNotifier<double>(0.0);
  final dragOffset = ValueNotifier<double>(0.0);
  return Navigator.of(context)
      .push<void>(
        _PlayerSheetRoute(
          dragProgress: dragProgress,
          dragOffset: dragOffset,
          pageBuilder: (ctx, anim, secAnim) => PopScope(
            onPopInvokedWithResult: (didPop, _) {
              if (didPop) {
                _dismissKeyboardAndFocus();
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  _dismissKeyboardAndFocus();
                });
              }
            },
            child: PlayerPage(
              dragProgress: dragProgress,
              dragOffset: dragOffset,
              initialTab: initialTab,
            ),
          ),
          transitionsBuilder: (ctx, anim, secAnim, child) {
            final mq = MediaQuery.of(ctx);
            final size = mq.size;
            final isTallPortrait = size.width <= size.height && size.height >= 640;
            final curved = CurvedAnimation(
              parent: anim,
              curve: const Cubic(0.18, 1.0, 0.28, 1.0),
              reverseCurve: const Cubic(0.22, 1.0, 0.36, 1.0),
            );

            if (!isTallPortrait) {
              final fade = CurvedAnimation(
                parent: anim,
                curve: const Interval(0.0, 0.6, curve: Curves.easeOutCubic),
                reverseCurve: Curves.easeInCubic,
              );
              return FadeTransition(
                opacity: fade,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 0.12),
                    end: Offset.zero,
                  ).animate(curved),
                  child: child,
                ),
              );
            }

            final curtainH = mq.padding.top + _kCurtainExtraHeight;
            final miniH = 90.0 + 66.0 + mq.padding.bottom;
            final collapsedBottomY =
                math.max(curtainH + 120.0, size.height - miniH);
            final travel = math.max(1.0, collapsedBottomY - curtainH);

            return _PlayerSheetTransitionHost(
              animation: curved,
              dragOffset: dragOffset,
              travelDistance: travel,
              child: AnimatedBuilder(
                animation: Listenable.merge([curved, dragOffset]),
                builder: (context, _) {
                  final open = curved.value.clamp(0.0, 1.0);
                  final dragFrac = (dragOffset.value / travel).clamp(0.0, 1.0);
                  final p = (open * (1.0 - dragFrac)).clamp(0.0, 1.0);
                  final curtainY = lerpDouble(collapsedBottomY, curtainH, p)!;
                  final playerOffsetY = curtainY - curtainH;
                  // Top pill & subtle top scrim ramp in smoothly only near
                  // full expansion (p: 0.72..1.0).
                  final frost = ((p - 0.72) / 0.28).clamp(0.0, 1.0);
                  final sheetOpacity = (p / 0.12).clamp(0.0, 1.0);
                  // Smoothly release top clip to 0 as player reaches full height
                  // so the dark player backdrop extends seamlessly behind the
                  // status bar with no bright grey slab.
                  final rawClipTop = (curtainY - _kCurtainBottomRadius - 2.0)
                      .clamp(0.0, size.height);
                  final clipTop = lerpDouble(rawClipTop, 0.0, frost)!;

                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      // Layer 0: Pitch-black full player gliding smoothly
                      // underneath the receding app screen.
                      ClipRect(
                        clipper: _TopClipper(clipTop),
                        child: Opacity(
                          opacity: sheetOpacity,
                          child: Transform.translate(
                            offset: Offset(0, playerOffsetY),
                            child: child,
                          ),
                        ),
                      ),
                      // Layer 1: Subtle top gradient scrim + centered compact
                      // smoked frosted pill ("Swipe down to hide").
                      _PlayerTopPeekCard(
                        curtainHeight: curtainY,
                        frostAmount: frost,
                        openAmount: open,
                        dragAmount: dragFrac,
                        onTapDismiss: () {
                          _dismissKeyboardAndFocus();
                          Navigator.of(ctx).maybePop();
                        },
                      ),
                    ],
                  );
                },
              ),
            );
          },
        ),
      )
      .whenComplete(() {
        _dismissKeyboardAndFocus();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _dismissKeyboardAndFocus();
        });
      });
}

class _TopClipper extends CustomClipper<Rect> {
  const _TopClipper(this.top);
  final double top;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTRB(0, top, size.width, size.height + 1200);

  @override
  bool shouldReclip(covariant _TopClipper oldClipper) =>
      (oldClipper.top - top).abs() > 0.25;
}

// ───────────────────────────────────────── shell: tabs + mini player + nav bar
class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => _ShellState();
}

bool _initialAppLinkConsumed = false;

class _ShellState extends State<Shell> with SingleTickerProviderStateMixin {
  int tab = 0;
  late PageController pages = PageController();
  bool _wasCockpit = false;
  final List<GlobalKey> _tabKeys = List.generate(4, (_) => GlobalKey());
  static const _tabPages = <Widget>[
    HomePage(),
    SearchPage(),
    LibraryPage(),
    SafeArea(top: true, bottom: false, child: ProfilePage()),
  ];
  // A tap on the nav bar fades to the tab instead of scrolling through the ones between.
  late final _fade = AnimationController(vsync: this, duration: const Duration(milliseconds: 110), value: 1);

  // While the nav bar jumps the PageView, its own page reports (it can pass through
  // or settle on a neighbour while the pages lay out) must not override the tap.
  bool _jumping = false;
  int _goSeq = 0;

  Future<void> _go(int i) async {
    if (i == tab && !_jumping) return;
    final seq = ++_goSeq;
    _dismissKeyboardAndFocus();
    tick();
    if (!pages.hasClients) {
      setState(() => tab = i);
      return;
    }
    setState(() => tab = i);
    _jumping = true;
    await _fade.reverse();
    if (!mounted || seq != _goSeq) return;
    if (pages.hasClients) {
      pages.jumpToPage(i);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || seq != _goSeq) return;
      if (pages.hasClients && (pages.page ?? i).round() != i) {
        pages.jumpToPage(i);
      }
    }
    _jumping = false;
    if (tab != i) setState(() => tab = i);
    await _fade.forward();
  }

  StreamSubscription<Uri>? _links;
  late final VoidCallback _onRoomClosed;

  @override
  void initState() {
    super.initState();
    // Shared track links (https://music.polyhrome.online/t/<source>/<id>): at start
    // (consumed once per process so Shell rebuilds don't replay it) and while running.
    final links = AppLinks();
    if (!_initialAppLinkConsumed) {
      _initialAppLinkConsumed = true;
      links.getInitialLink().then((u) => u == null ? null : _openLink(u)).catchError((_) => null);
    }
    _links = links.uriLinkStream.listen(_openLink, onError: (_) {});
    // Friends, comments, likes, new versions: a tap opens what it is about.
    _onRoomClosed = () {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Комната закрыта'))));
    };
    Together.instance.onClosed = _onRoomClosed;
    initPush();
    MaintenanceController.instance.startMonitoring();
    initNotifications(onOpen: (payload) {
      if (!mounted) return;
      if (payload == 'update') {
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const SettingsPage(focusUpdates: true)),
        );
      } else if (payload.startsWith('u:')) {
        _openLink(Uri.https('music.polyhrome.online', '/u/${payload.substring(2)}'));
      } else if (payload.startsWith('r:')) {
        joinRoom(context, payload.substring(2)).then((_) {
          if (mounted && Together.instance.room.value != null) {
            openPlayer(context);
          }
        });
      } else if (payload.startsWith('p:')) {
        _openLink(Uri.https('music.polyhrome.online', '/p/${payload.substring(2)}'));
      }
    }).catchError((_) {});
    // Offer moving music in once, right after the first sign-in on this phone.
    getSetting(key: 'import_offered').then((v) {
      if (v != '1' && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) openImport(context, onboarding: true);
        });
      }
    });
  }

  @override
  void dispose() {
    if (Together.instance.onClosed == _onRoomClosed) {
      Together.instance.onClosed = null;
    }
    _links?.cancel();
    pages.dispose();
    _fade.dispose();
    super.dispose();
  }

  Future<void> _openLink(Uri u) async {
    final seg = u.pathSegments;
    if (u.scheme != 'https' || u.host.toLowerCase() != 'music.polyhrome.online') return;
    // Short link /s/<code>: ask the server which track it is, then open it like /t/.
    if (seg.length == 2 && seg[0] == 's') {
      try {
        final r = await Api.instance.resolveShort(seg[1]);
        final id = base64Url.encode(utf8.encode(r['id'] as String)).replaceAll('=', '');
        final safeArt = sanitizeRemoteArtUrl(r['artwork'] as String?);
        return await _openLink(Uri.https('music.polyhrome.online', '/t/${r['source']}/$id', {
          't': r['title'] as String? ?? '',
          'a': r['artist'] as String? ?? '',
          'i': ?safeArt,
        }));
      } catch (_) {
        return;
      }
    }
    // Someone's profile /u/<username>.
    if (seg.length == 2 && seg[0] == 'u') {
      if (mounted) openUserProfile(context, seg[1]);
      return;
    }
    // Shared playlist /p/<code>.
    if (seg.length == 2 && seg[0] == 'p') {
      if (mounted) Navigator.of(context).push(MaterialPageRoute(builder: (_) => SharedPlaylistPage(code: seg[1])));
      return;
    }
    if (seg.length != 3 || seg[0] != 't') return;
    final source = seg[1];
    if (!const {'youtube', 'soundcloud', 'bandcamp', 'spotify'}.contains(source)) return;
    String id;
    try {
      id = utf8.decode(base64Url.decode(base64Url.normalize(seg[2])));
    } catch (_) {
      return;
    }
    final q = u.queryParameters;
    Track t;
    try {
      // The core rejects anything that isn't a real id of the supported services.
      t = await trackFromLink(
        source: source,
        id: id,
        title: q['t'] ?? '',
        artist: q['a'] ?? '',
        artwork: sanitizeRemoteArtUrl(q['i']),
      );
    } catch (_) {
      return;
    }
    audio.playList([t], 0);
    if (mounted) openPlayer(context);
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final size = mq.size;
    final isCockpit = ScreenLayout.isCockpitSize(size);
    if (_wasCockpit && !isCockpit) {
      pages.dispose();
      pages = PageController(initialPage: tab);
      _fade.value = 1.0;
    }
    _wasCockpit = isCockpit;

    if (isCockpit) {
      final dockWidth = (size.width * 0.31).clamp(200.0, 236.0);
      final lava = isLavaGlassPreset();
      final flow = isFlowSurfacePreset();
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
      final flowHairline = (isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012))
          .withValues(alpha: isDark ? 0.13 : 0.11);
      return _CockpitScope(
        child: Scaffold(
          backgroundColor: flow
              ? flowBg
              : (lava ? LavaGlassPalette.obsidianVoid : null),
          body: Stack(
            fit: StackFit.expand,
            children: [
              if (flow)
                const SizedBox.shrink()
              else if (lava)
                const Positioned.fill(
                  child: IgnorePointer(
                    child: LavaWaveShaderView(
                      mode: LavaWaveMode.mobileHero,
                      grain: 0.048,
                    ),
                  ),
                )
              else
                const IgnorePointer(child: _CockpitAmbientBackdrop()),
              if (lava && !flow)
                const Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: [0.0, 0.44, 0.78, 1.0],
                          colors: [
                            Color(0x40020304),
                            Colors.transparent,
                            Color(0xC8020304),
                            Color(0xF5020304),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DecoratedBox(
                    decoration: flow
                        ? BoxDecoration(
                            color: flowBg,
                            border: Border(
                              right: BorderSide(color: flowHairline, width: 1),
                            ),
                          )
                        : const BoxDecoration(),
                    child: SafeArea(
                      right: false,
                      child: SizedBox(
                        width: dockWidth,
                        child: const _CockpitPlayerDock(),
                      ),
                    ),
                  ),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, centerConstraints) {
                        final centerMq = mq.copyWith(
                          size: Size(centerConstraints.maxWidth, centerConstraints.maxHeight),
                          padding: mq.padding.copyWith(left: 0, right: 0),
                          viewPadding: mq.viewPadding.copyWith(left: 0, right: 0),
                          viewInsets: mq.viewInsets.copyWith(left: 0, right: 0),
                        );
                        return MediaQuery(
                          data: centerMq,
                          child: ListenableBuilder(
                            listenable: MaintenanceController.instance,
                            child: Column(
                              children: [
                                const MaintenanceBanner(desktop: false),
                                Expanded(
                                  child: IndexedStack(
                                    index: tab,
                                    children: [
                                      for (var i = 0; i < _tabPages.length; i++)
                                        ExcludeFocus(
                                          excluding: tab != i,
                                          child: TickerMode(
                                            enabled: tab == i,
                                            child: KeyedSubtree(
                                              key: _tabKeys[i],
                                              child: _KeepAlive(_tabPages[i]),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            builder: (context, child) => SafeArea(
                              top: MaintenanceController.instance.state.shouldShowBanner,
                              left: false,
                              right: false,
                              bottom: false,
                              child: child!,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  SafeArea(
                    left: false,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 4, right: 8),
                      child: Center(
                        child: _CockpitRightRail(
                          selectedIndex: tab,
                          onDestinationSelected: _go,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final layout = ScreenLayout.of(context);
    final navFontSize = layout.isFoldCover ? 10.0 : (layout.width < 360 ? 11.0 : 12.0);
    final navHeight = layout.isSplitOrShort ? 56.0 : (layout.isShort ? 62.0 : 66.0);
    final lava = isLavaGlassPreset();
    final flow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final navTheme = Theme.of(context).navigationBarTheme.copyWith(
          height: navHeight,
          backgroundColor: lava ? _kPlayerDockBg : null,
          surfaceTintColor: lava ? Colors.transparent : null,
          indicatorColor: lava ? Colors.white.withValues(alpha: 0.11) : null,
          iconTheme: lava
              ? WidgetStateProperty.resolveWith((states) {
                  final sel = states.contains(WidgetState.selected);
                  return IconThemeData(
                    color: sel
                        ? LavaGlassPalette.satinWhite
                        : Colors.white.withValues(alpha: 0.56),
                    size: 22,
                  );
                })
              : null,
          labelBehavior: layout.height < 380
              ? NavigationDestinationLabelBehavior.onlyShowSelected
              : NavigationDestinationLabelBehavior.alwaysShow,
          labelTextStyle: WidgetStateProperty.resolveWith(
            (states) {
              final sel = states.contains(WidgetState.selected);
              return TextStyle(
                fontFamily: 'Onest',
                fontWeight: FontWeight.w700,
                fontSize: navFontSize,
                color: lava
                    ? (sel
                        ? LavaGlassPalette.satinWhite
                        : Colors.white.withValues(alpha: 0.54))
                    : null,
                overflow: TextOverflow.ellipsis,
              );
            },
          ),
        );
    final navBarWidget = NavigationBarTheme(
      data: navTheme,
      child: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: _go,
        destinations: [
          NavigationDestination(icon: const Icon(Icons.home_outlined), selectedIcon: const Icon(Icons.home_rounded), label: tr('Главная')),
          NavigationDestination(icon: const Icon(Icons.search_rounded), label: tr('Поиск')),
          NavigationDestination(icon: const Icon(Icons.library_music_outlined), selectedIcon: const Icon(Icons.library_music_rounded), label: tr('Медиатека')),
          NavigationDestination(icon: const Icon(Icons.person_outline_rounded), selectedIcon: const Icon(Icons.person_rounded), label: tr('Профиль')),
        ],
      ),
    );
    final chromeNav = ClampedTextScale.chrome(
      maxScale: layout.isFoldCover ? 0.96 : (layout.isUltraCompact ? 1.02 : 1.08),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FloatingUpdateBar(
            onOpenSettings: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => const SettingsPage(focusUpdates: true),
              ),
            ),
          ),
          if (flow)
            _FlowMobileBottomNav(
              selectedIndex: tab,
              onSelect: _go,
              compact: layout.isSplitOrShort || layout.isFoldCover,
            )
          else if (lava)
            DecoratedBox(
              decoration: BoxDecoration(
                color: _kPlayerDockBg,
                border: Border(
                  top: BorderSide(
                    color: Colors.white.withValues(alpha: 0.065),
                    width: 0.75,
                  ),
                ),
              ),
              child: navBarWidget,
            )
          else
            navBarWidget,
        ],
      ),
    );
    final appCardBody = ColoredBox(
      color: flow
          ? flowBg
          : (lava ? LavaGlassPalette.obsidianVoid : Theme.of(context).colorScheme.surface),
      child: ListenableBuilder(
        listenable: MaintenanceController.instance,
        // Swipe left/right between the tabs; inner horizontal lists keep their own scroll.
        child: Column(
          children: [
            const MaintenanceBanner(desktop: false),
            Expanded(
              child: FadeTransition(
                opacity: _fade,
                child: PageView(
                  controller: pages,
                  allowImplicitScrolling: true,
                  onPageChanged: (i) {
                    if (_jumping || i == tab) return;
                    _dismissKeyboardAndFocus();
                    tick();
                    setState(() => tab = i);
                  },
                  // Pages off screen stay alive but their animations stop ticking
                  // and they are excluded from focus restoration.
                  children: [
                    for (var i = 0; i < _tabPages.length; i++)
                      ExcludeFocus(
                        excluding: tab != i,
                        child: TickerMode(
                          enabled: tab == i,
                          child: KeyedSubtree(
                            key: _tabKeys[i],
                            child: _KeepAlive(_tabPages[i]),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
        builder: (context, child) => SafeArea(
          top: MaintenanceController.instance.state.shouldShowBanner,
          bottom: false,
          child: child!,
        ),
      ),
    );

    return StreamBuilder<MediaItem?>(
      stream: audio.mediaItem,
      initialData: audio.mediaItem.valueOrNull,
      builder: (context, snap) {
        final hasTrack = snap.data != null;
        final isTallPortrait = !layout.isLandscape && layout.height >= 640;
        final useCurvedCurtain = hasTrack && isTallPortrait;
        if (!hasTrack) {
          return Scaffold(
            backgroundColor: flow ? flowBg : (lava ? LavaGlassPalette.obsidianVoid : null),
            body: appCardBody,
            bottomNavigationBar: chromeNav,
          );
        }

        return Scaffold(
          backgroundColor: flow ? flowBg : _kPlayerDockBg,
          body: Column(
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: useCurvedCurtain
                      ? const BorderRadius.vertical(
                          bottom: Radius.circular(_kCurtainBottomRadius),
                        )
                      : BorderRadius.zero,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      appCardBody,
                      if (useCurvedCurtain)
                        IgnorePointer(
                          child: CustomPaint(
                            painter: _BottomCurveRimPainter(
                              radius: _kCurtainBottomRadius,
                              color: flow
                                  ? flowInk.withValues(alpha: isDark ? 0.12 : 0.10)
                                  : const Color(0x1EFFFFFF),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const MiniPlayer(docked: false),
            ],
          ),
          bottomNavigationBar: chromeNav,
        );
      },
    );
  }
}

/// Pure Flow Surface floating capsule bottom navigation bar (`#000000` / `#F4F3EE`,
/// 1px hairline border, 1.5px stroke [PolyMinimalIcon]s, crisp active indicator dot).
class _FlowMobileBottomNav extends StatelessWidget {
  const _FlowMobileBottomNav({
    required this.selectedIndex,
    required this.onSelect,
    this.compact = false,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final inkMuted = ink.withValues(alpha: isDark ? 0.52 : 0.54);
    final hairline = ink.withValues(alpha: isDark ? 0.13 : 0.11);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final items = <(PolyIconKind, String)>[
      (PolyIconKind.home, tr('Главная')),
      (PolyIconKind.search, tr('Поиск')),
      (PolyIconKind.library, tr('Медиатека')),
      (PolyIconKind.profile, tr('Профиль')),
    ];

    return Container(
      color: bg,
      padding: EdgeInsets.fromLTRB(14, 6, 14, math.max(8.0, bottomInset + 4.0)),
      child: Container(
        height: compact ? 52 : 58,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: hairline, width: 1),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.55 : 0.06),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Row(
          children: [
            for (var i = 0; i < items.length; i++)
              Expanded(
                child: Semantics(
                  button: true,
                  selected: selectedIndex == i,
                  label: items[i].$2,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelect(i),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        PolyMinimalIcon(
                          items[i].$1,
                          size: compact ? 18 : 19,
                          color: selectedIndex == i ? ink : inkMuted,
                          active: selectedIndex == i,
                        ),
                        const SizedBox(height: 3),
                        Text(
                          items[i].$2,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'Onest',
                            fontSize: compact ? 9.5 : 10.2,
                            fontWeight: selectedIndex == i
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: selectedIndex == i ? ink : inkMuted,
                          ),
                        ),
                        const SizedBox(height: 2),
                        AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          width: selectedIndex == i ? 4 : 0,
                          height: 3,
                          decoration: BoxDecoration(
                            color: ink,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Floating Stadium Capsule Dock for Landscape Split-Cockpit:
/// 4 icon-only destinations tightly wrapped in a frosted rounded pill,
/// strictly vertically centered on the right edge with zero full-height bar.
class _CockpitRightRail extends StatelessWidget {
  const _CockpitRightRail({
    required this.selectedIndex,
    required this.onDestinationSelected,
  });

  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final flow = isFlowSurfacePreset();
    if (flow) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
      final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
      final inkMuted = ink.withValues(alpha: isDark ? 0.48 : 0.46);
      final hairline = ink.withValues(alpha: isDark ? 0.13 : 0.11);
      final flowItems = <(PolyIconKind, String)>[
        (PolyIconKind.home, tr('Главная')),
        (PolyIconKind.search, tr('Поиск')),
        (PolyIconKind.library, tr('Медиатека')),
        (PolyIconKind.profile, tr('Профиль')),
      ];
      return LayoutBuilder(
        builder: (context, c) {
          final availH = c.maxHeight;
          final vPad = availH < 192 ? 6.0 : 8.0;
          final gap = availH < 210 ? 5.0 : 7.0;
          final btnH = availH < 196
              ? ((availH - vPad * 2 - gap * 3) / 4.0).clamp(26.0, 36.0)
              : 36.0;
          return Container(
            width: 46,
            padding: EdgeInsets.symmetric(vertical: vPad),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: hairline, width: 1),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.55 : 0.07),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                for (var i = 0; i < flowItems.length; i++) ...[
                  if (i > 0) SizedBox(height: gap),
                  Tooltip(
                    message: flowItems[i].$2,
                    child: Semantics(
                      button: true,
                      selected: selectedIndex == i,
                      label: flowItems[i].$2,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onDestinationSelected(i),
                        child: SizedBox(
                          width: 44,
                          height: btnH,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              PolyMinimalIcon(
                                flowItems[i].$1,
                                size: 19,
                                color: selectedIndex == i ? ink : inkMuted,
                                active: selectedIndex == i,
                              ),
                              Positioned(
                                right: 5,
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 180),
                                  width: 3,
                                  height: selectedIndex == i ? 7 : 0,
                                  decoration: BoxDecoration(
                                    color: ink,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      );
    }
    final items = <(IconData, IconData, String)>[
      (Icons.home_outlined, Icons.home_rounded, tr('Главная')),
      (Icons.search_rounded, Icons.search_rounded, tr('Поиск')),
      (Icons.library_music_outlined, Icons.library_music_rounded, tr('Медиатека')),
      (Icons.person_outline_rounded, Icons.person_rounded, tr('Профиль')),
    ];
    return LayoutBuilder(
      builder: (context, c) {
        final availH = c.maxHeight;
        final vPad = availH < 192 ? 4.0 : 5.0;
        final gap = availH < 210 ? 4.0 : 6.0;
        final btnH = availH < 196
            ? ((availH - vPad * 2 - gap * 3) / 4.0).clamp(26.0, 38.0)
            : 38.0;
        return DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.24),
                blurRadius: 16,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHigh.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.30),
                    width: 1,
                  ),
                ),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4, vertical: vPad),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      for (var i = 0; i < items.length; i++) ...[
                        if (i > 0) SizedBox(height: gap),
                        Tooltip(
                          message: items[i].$3,
                          child: Semantics(
                            button: true,
                            selected: selectedIndex == i,
                            label: items[i].$3,
                            child: Material(
                              color: selectedIndex == i
                                  ? cs.secondaryContainer
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(999),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(999),
                                onTap: () => onDestinationSelected(i),
                                child: SizedBox(
                                  width: 38,
                                  height: btnH,
                                  child: Center(
                                    child: Icon(
                                      selectedIndex == i ? items[i].$2 : items[i].$1,
                                      size: 21,
                                      color: selectedIndex == i
                                          ? cs.onSecondaryContainer
                                          : cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

final Map<String, Color> _ambientGlowCache = <String, Color>{};
final Map<String, Future<Color?>> _ambientGlowInFlight = <String, Future<Color?>>{};

Color? peekAmbientCoverGlow(String? url) => url == null ? null : _ambientGlowCache[url];

bool _canLoadBackdropArtUrl(String? url) {
  if (url == null || url.isEmpty) return false;
  return url.startsWith('https://') ||
      url.startsWith('http://') ||
      url.startsWith('file://') ||
      url.startsWith('/avatars/');
}

/// Extracts and caches a vivid dark ambient glow color from [url] (no-op in headless widget tests).
Future<Color?> resolveAmbientCoverGlow(String url) {
  final cached = _ambientGlowCache[url];
  if (cached != null) return SynchronousFuture<Color?>(cached);
  if (!_canLoadBackdropArtUrl(url) || WidgetsBinding.instance.runtimeType.toString().contains('Test')) {
    return SynchronousFuture<Color?>(null);
  }
  return _ambientGlowInFlight.putIfAbsent(url, () async {
    try {
      final scheme = await ColorScheme.fromImageProvider(
        provider: artProvider(url, size: 48),
        brightness: Brightness.dark,
        dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
      );
      final vivid = Color.lerp(scheme.primaryContainer, scheme.primary, 0.34)!;
      if (_ambientGlowCache.length >= 64) {
        _ambientGlowCache.remove(_ambientGlowCache.keys.first);
      }
      _ambientGlowCache[url] = vivid;
      return vivid;
    } catch (_) {
      return null;
    } finally {
      _ambientGlowInFlight.remove(url);
    }
  });
}

/// Seamless dynamic cover-derived ambient glow behind the left Cockpit player pane.
class _CockpitScope extends InheritedWidget {
  const _CockpitScope({required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_CockpitScope>() != null;

  @override
  bool updateShouldNotify(covariant _CockpitScope oldWidget) => false;
}

class _CockpitAmbientBackdrop extends StatefulWidget {
  const _CockpitAmbientBackdrop();

  @override
  State<_CockpitAmbientBackdrop> createState() => _CockpitAmbientBackdropState();
}

class _CockpitAmbientBackdropState extends State<_CockpitAmbientBackdrop> {
  StreamSubscription<MediaItem?>? _sub;
  String? _artKey;
  Color? _coverGlow;

  @override
  void initState() {
    super.initState();
    _resolveForCurrent();
    _sub = audio.mediaItem.listen((_) {
      if (mounted) _resolveForCurrent();
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _resolveForCurrent() {
    final url = audio.mediaItem.valueOrNull?.artUri?.toString() ?? audio.current?.artwork;
    if (url == _artKey) return;
    _artKey = url;
    if (url == null || url.isEmpty) {
      if (_coverGlow != null) setState(() => _coverGlow = null);
      return;
    }
    final cached = peekAmbientCoverGlow(url);
    if (cached != null) {
      if (_coverGlow != cached) setState(() => _coverGlow = cached);
      return;
    }
    if (_coverGlow != null) setState(() => _coverGlow = null);
    resolveAmbientCoverGlow(url).then((vivid) {
      if (vivid != null && mounted && _artKey == url) {
        setState(() => _coverGlow = vivid);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ValueListenableBuilder<AppGradient>(
      valueListenable: appGradient,
      builder: (context, grad, _) {
        final fallback = grad.color ?? Color.lerp(cs.primaryContainer, cs.primary, 0.28)!;
        final target = _coverGlow ?? fallback;
        return TweenAnimationBuilder<Color?>(
          tween: ColorTween(begin: target, end: target),
          duration: const Duration(milliseconds: 520),
          curve: Curves.easeOutCubic,
          builder: (context, color, _) {
            final glow = color ?? target;
            final centerAlpha = grad.on ? 0.36 : 0.48;
            final midAlpha = grad.on ? 0.15 : 0.21;
            final lowAlpha = grad.on ? 0.10 : 0.15;
            return Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(-0.72, -0.18),
                      radius: 1.28,
                      colors: [
                        glow.withValues(alpha: centerAlpha),
                        glow.withValues(alpha: midAlpha),
                        glow.withValues(alpha: 0.0),
                      ],
                      stops: const [0.0, 0.46, 1.0],
                    ),
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(-0.86, 0.78),
                      radius: 0.92,
                      colors: [
                        glow.withValues(alpha: lowAlpha),
                        glow.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

/// Laconic Cover-First Left Player Dock (`200..236dp`) for Landscape Split-Cockpit.
class _CockpitPlayerDock extends StatefulWidget {
  const _CockpitPlayerDock();

  @override
  State<_CockpitPlayerDock> createState() => _CockpitPlayerDockState();
}

class _CockpitPlayerDockState extends State<_CockpitPlayerDock> {
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<Duration>? _posSub;
  String? _lyricsTrackKey;
  SongLyrics? _lyrics;
  double _lyricsOffsetSec = 0.0;
  double _lyricsTempo = 1.0;
  int _activeCueIdx = -1;
  bool _showLyrics = false;
  bool _startingWave = false;
  double? _drag;

  void _syncActiveCue({Duration? pos, bool triggerSetState = true}) {
    final l = _lyrics;
    if (l == null || l.synced.isEmpty) {
      if (_activeCueIdx != -1) {
        _activeCueIdx = -1;
        if (triggerSetState && mounted) setState(() {});
      }
      return;
    }
    final p = pos ?? audio.player.position;
    final cur = findActiveLyricIndex(
      l.synced,
      p.inMilliseconds / 1000.0,
      offsetSec: _lyricsOffsetSec,
      tempo: _lyricsTempo,
      leadSec: 0.20,
    );
    if (cur != _activeCueIdx) {
      _activeCueIdx = cur;
      if (triggerSetState && mounted) setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    lyricsRevision.addListener(_onLyricsRevision);
    _syncTrackLyrics(audio.current);
    _mediaSub = audio.mediaItem.listen((_) {
      if (mounted) _syncTrackLyrics(audio.current);
    });
    _posSub = audio.player.positionStream.listen((pos) {
      if (!_showLyrics || _lyrics == null || _lyrics!.synced.isEmpty) return;
      _syncActiveCue(pos: pos);
    });
  }

  @override
  void dispose() {
    lyricsRevision.removeListener(_onLyricsRevision);
    _mediaSub?.cancel();
    _posSub?.cancel();
    super.dispose();
  }

  static bool _hasNonEmptyLyrics(SongLyrics? l) {
    if (l == null || l.instrumental) return false;
    if (l.synced.any((s) => s.text.trim().isNotEmpty)) return true;
    return l.plain.trim().isNotEmpty;
  }

  void _onLyricsRevision() {
    if (!mounted) return;
    final cur = audio.current;
    if (cur == null) return;
    final key = lyricsTrackKey(cur);
    if (key != _lyricsTrackKey) return;
    final nextOff = peekLyricsOffset(key);
    final nextTempo = peekLyricsTempo(key);
    final cachedEntry = peekCachedLyrics(cur);
    final nextLyrics = cachedEntry != null
        ? (_hasNonEmptyLyrics(cachedEntry.$1) ? cachedEntry.$1 : null)
        : _lyrics;
    if ((nextOff - _lyricsOffsetSec).abs() > 1e-6 ||
        (nextTempo - _lyricsTempo).abs() > 1e-6 ||
        nextLyrics != _lyrics) {
      setState(() {
        _lyricsOffsetSec = nextOff;
        _lyricsTempo = nextTempo;
        _lyrics = nextLyrics;
        if (_lyrics == null) _showLyrics = false;
        _syncActiveCue(triggerSetState: false);
      });
    }
  }

  void _syncTrackLyrics(Track? t) {
    final key = t == null ? null : lyricsTrackKey(t);
    if (key == _lyricsTrackKey) return;
    _lyricsTrackKey = key;
    final cached = t == null ? null : peekCachedLyrics(t)?.$1;
    final initialLyrics = _hasNonEmptyLyrics(cached) ? cached : null;
    final initialOff = key == null ? 0.0 : peekLyricsOffset(key);
    final initialTempo = key == null ? 1.0 : peekLyricsTempo(key);
    if (_lyrics != initialLyrics ||
        _showLyrics ||
        (_lyricsOffsetSec - initialOff).abs() > 1e-6 ||
        (_lyricsTempo - initialTempo).abs() > 1e-6) {
      setState(() {
        _lyrics = initialLyrics;
        _lyricsOffsetSec = initialOff;
        _lyricsTempo = initialTempo;
        if (initialLyrics == null) _showLyrics = false;
        _activeCueIdx = -1;
        _syncActiveCue(triggerSetState: false);
      });
    }
    if (t == null || key == null) return;
    () async {
      final savedOff = await getLyricsOffset(key);
      final savedTempo = await getLyricsTempo(key);
      if (mounted &&
          _lyricsTrackKey == key &&
          ((savedOff - _lyricsOffsetSec).abs() > 1e-6 ||
              (savedTempo - _lyricsTempo).abs() > 1e-6)) {
        setState(() {
          _lyricsOffsetSec = savedOff;
          _lyricsTempo = savedTempo;
          _syncActiveCue(triggerSetState: false);
        });
      }
    }();
    if (initialLyrics != null) return;
    () async {
      try {
        final res = await fetchLyricsWithFallback(t);
        if (!mounted || _lyricsTrackKey != key) return;
        final l = res?.$1;
        if (_hasNonEmptyLyrics(l)) {
          setState(() {
            _lyrics = l;
            _syncActiveCue(triggerSetState: false);
          });
        }
      } catch (_) {}
    }();
  }

  Future<void> _startIdleWave() async {
    if (_startingWave) return;
    tick();
    setState(() => _startingWave = true);
    try {
      final list = await smartWave();
      if (list.isNotEmpty) {
        audio.playList(list, 0, more: smartWave, wave: true);
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _startingWave = false);
    }
  }

  void _openFullPlayer({int initialTab = 0}) {
    if (audio.current == null && audio.mediaItem.valueOrNull == null) return;
    openPlayer(context, initialTab: initialTab);
  }

  static String _fmt(Duration d) {
    final totalSec = math.max(0, d.inSeconds);
    return '${totalSec ~/ 60}:${(totalSec % 60).toString().padLeft(2, '0')}';
  }

  static String _flattenNeighborCue(String raw) => raw
      .split('\n')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .join(' · ');

  Widget _buildLyricsSurface(ColorScheme cs, SongLyrics l, bool shortDock) {
    if (l.synced.isNotEmpty) {
      final cur = _activeCueIdx;
      final activeIdx = cur < 0 ? 0 : cur.clamp(0, l.synced.length - 1);
      final activeTime = l.synced[activeIdx].timeSec;
      // Group any unmerged identical-timestamp lines (`<= 40ms`) as well as `\n`-merged lines.
      var groupStart = activeIdx;
      while (groupStart > 0 && (activeTime - l.synced[groupStart - 1].timeSec).abs() <= 0.04) {
        groupStart--;
      }
      var groupEnd = activeIdx;
      while (groupEnd + 1 < l.synced.length &&
          (l.synced[groupEnd + 1].timeSec - activeTime).abs() <= 0.04) {
        groupEnd++;
      }
      final activeSubLines = <String>[
        for (var k = groupStart; k <= groupEnd; k++)
          for (final part in l.synced[k].text.split('\n'))
            if (part.trim().isNotEmpty) part.trim(),
      ];
      final prevText = groupStart > 0 ? _flattenNeighborCue(l.synced[groupStart - 1].text) : '';
      final primaryActive = activeSubLines.isEmpty ? '♪' : activeSubLines.first;
      final secondaryActive =
          activeSubLines.length > 1 ? activeSubLines.skip(1).join(' · ') : '';
      final nextText = (groupEnd + 1 < l.synced.length)
          ? _flattenNeighborCue(l.synced[groupEnd + 1].text)
          : '';

      return Container(
        color: cs.surfaceContainerHigh.withValues(alpha: 0.84),
        padding: EdgeInsets.fromLTRB(11, shortDock ? 24 : 28, 11, shortDock ? 8 : 10),
        alignment: Alignment.centerLeft,
        child: LayoutBuilder(
          builder: (context, bc) {
            final availH = bc.maxHeight;
            final showNeighbors = availH >= 96;
            final showBothNeighbors = availH >= 118 || secondaryActive.isEmpty;
            return ClipRect(
              child: SingleChildScrollView(
                physics: const NeverScrollableScrollPhysics(),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: math.max(0.0, availH)),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (showNeighbors && showBothNeighbors && prevText.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3, right: 20),
                          child: Text(
                            prevText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: shortDock ? 10.5 : 11.0,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurfaceVariant.withValues(alpha: 0.48),
                            ),
                          ),
                        ),
                      Text(
                        primaryActive,
                        maxLines: secondaryActive.isNotEmpty ? 2 : 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: shortDock ? 12.0 : 13.0,
                          fontWeight: FontWeight.w800,
                          height: 1.22,
                          color: cs.onSurface,
                        ),
                      ),
                      if (secondaryActive.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            secondaryActive,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: shortDock ? 10.5 : 11.5,
                              fontWeight: FontWeight.w700,
                              height: 1.20,
                              color: cs.onSurfaceVariant.withValues(alpha: 0.88),
                            ),
                          ),
                        ),
                      if (showNeighbors && nextText.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Text(
                            nextText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: shortDock ? 10.5 : 11.0,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurfaceVariant.withValues(alpha: 0.65),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    }

    final allPlainLines = l.plain
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final plainLines = allPlainLines.take(5).toList();
    final hasMorePlain = allPlainLines.length > 3;

    return Container(
      color: cs.surfaceContainerHigh.withValues(alpha: 0.84),
      padding: EdgeInsets.fromLTRB(11, shortDock ? 24 : 28, 11, shortDock ? 8 : 10),
      alignment: Alignment.centerLeft,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (rect) => LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: hasMorePlain
                    ? [
                        Colors.white,
                        Colors.white,
                        Colors.white.withValues(alpha: 0.12),
                      ]
                    : const [Colors.white, Colors.white],
                stops: hasMorePlain ? const [0.0, 0.72, 1.0] : const [0.0, 1.0],
              ).createShader(rect),
              child: ClipRect(
                child: SingleChildScrollView(
                  physics: const NeverScrollableScrollPhysics(),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < plainLines.length; i++)
                        Padding(
                          padding: EdgeInsets.only(
                            bottom: i < plainLines.length - 1 ? 3 : 0,
                            right: i == 0 ? 20 : 0,
                          ),
                          child: Text(
                            plainLines[i],
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: i == 0
                                  ? (shortDock ? 11.8 : 12.8)
                                  : (shortDock ? 10.8 : 11.3),
                              fontWeight: i == 0 ? FontWeight.w800 : FontWeight.w600,
                              height: 1.24,
                              color: i == 0 ? cs.onSurface : cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          ClampedTextScale.chrome(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _openFullPlayer(initialTab: 1),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      tr('Открыть весь текст'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: cs.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(
                    Icons.open_in_full_rounded,
                    size: 11,
                    color: cs.primary,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final flow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final flowMuted = flowInk.withValues(alpha: isDark ? 0.58 : 0.56);
    final flowHairline = flowInk.withValues(alpha: isDark ? 0.13 : 0.11);
    return StreamBuilder<MediaItem?>(
      stream: audio.mediaItem,
      initialData: audio.mediaItem.valueOrNull,
      builder: (context, snap) {
        final m = snap.data;
        final cur = audio.current;
        final hasTrack = m != null || cur != null;
        final artUrl = m?.artUri?.toString() ?? cur?.artwork;
        final title = m?.title ?? cur?.title ?? tr('Моя волна');
        final artist = m?.artist ?? cur?.artist ?? tr('Нажми, чтобы запустить');
        final hasLyrics = _hasNonEmptyLyrics(_lyrics);

        return LayoutBuilder(
          builder: (context, c) {
            final shortDock = c.maxHeight < 330;
            final narrowDock = c.maxWidth < 214;
            final hPad = narrowDock ? 12.0 : 16.0;
            final vPad = shortDock ? 8.0 : 12.0;
            final btnDim = narrowDock ? 32.0 : 34.0;
            final playDim = shortDock || narrowDock ? 36.0 : 38.0;
            final coverRadius = flow ? 14.0 : 20.0;
            final iconStyle = IconButton.styleFrom(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              minimumSize: Size.square(btnDim),
              fixedSize: Size.square(btnDim),
              padding: EdgeInsets.zero,
            );

            return Padding(
              padding: EdgeInsets.fromLTRB(hPad, vPad, hPad - 2, vPad),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Flexible(
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: 1.0,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(coverRadius),
                            border: flow
                                ? Border.all(color: flowHairline, width: 1)
                                : null,
                            boxShadow: hasTrack
                                ? [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: flow ? (isDark ? 0.50 : 0.10) : 0.28,
                                      ),
                                      blurRadius: flow ? 18 : 20,
                                      offset: const Offset(0, 8),
                                    ),
                                  ]
                                : null,
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(coverRadius),
                            child: !hasTrack
                                ? Material(
                                    color: flow
                                        ? flowBg
                                        : cs.surfaceContainerHigh.withValues(alpha: 0.52),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(coverRadius),
                                      side: BorderSide(
                                        color: flow
                                            ? flowHairline
                                            : cs.outlineVariant.withValues(alpha: 0.22),
                                      ),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(coverRadius),
                                      onTap: _startIdleWave,
                                      child: Center(
                                        child: Padding(
                                          padding: const EdgeInsets.all(12),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Container(
                                                width: shortDock ? 40 : 46,
                                                height: shortDock ? 40 : 46,
                                                decoration: BoxDecoration(
                                                  color: (flow ? flowInk : cs.onSurface)
                                                      .withValues(alpha: 0.12),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: Center(
                                                  child: _startingWave
                                                      ? SizedBox.square(
                                                          dimension: 18,
                                                          child: PolyLiquidLoader(
                                                            strokeWidth: 2.0,
                                                            color: flow ? flowInk : cs.onSurface,
                                                          ),
                                                        )
                                                      : Icon(
                                                          Icons.graphic_eq_rounded,
                                                          color: flow ? flowInk : cs.onSurface,
                                                          size: shortDock ? 20 : 24,
                                                        ),
                                                ),
                                              ),
                                              const SizedBox(height: 8),
                                              Text(
                                                tr('Моя волна'),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontWeight: FontWeight.w700,
                                                  fontSize: 13.0,
                                                  color: flow ? flowInk : cs.onSurface,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  )
                                : Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      GestureDetector(
                                        onTap: () => _openFullPlayer(
                                          initialTab: (_showLyrics && hasLyrics) ? 1 : 0,
                                        ),
                                        child: AnimatedSwitcher(
                                          duration: const Duration(milliseconds: 220),
                                          switchInCurve: Curves.easeOutCubic,
                                          switchOutCurve: Curves.easeInCubic,
                                          child: (_showLyrics && hasLyrics)
                                              ? KeyedSubtree(
                                                  key: const ValueKey('dock_lyrics'),
                                                  child: _buildLyricsSurface(cs, _lyrics!, shortDock),
                                                )
                                              : KeyedSubtree(
                                                  key: ValueKey('dock_art_${m?.id ?? cur?.id ?? ''}'),
                                                  child: artUrl != null && artUrl.isNotEmpty
                                                      ? SizedBox.expand(
                                                          child: artImage(artUrl, size: 240),
                                                        )
                                                      : ColoredBox(
                                                          color: cs.surfaceContainerHigh,
                                                          child: Center(
                                                            child: Icon(
                                                              Icons.music_note_rounded,
                                                              size: 40,
                                                              color: cs.onSurfaceVariant,
                                                            ),
                                                          ),
                                                        ),
                                                ),
                                        ),
                                      ),
                                      if (hasLyrics)
                                        Positioned(
                                          top: 8,
                                          right: 8,
                                          child: Tooltip(
                                            message: tr('Текст'),
                                            child: Material(
                                              color: _showLyrics
                                                  ? cs.secondaryContainer
                                                  : Colors.black.withValues(alpha: 0.45),
                                              shape: const CircleBorder(),
                                              clipBehavior: Clip.antiAlias,
                                              child: InkWell(
                                                customBorder: const CircleBorder(),
                                                onTap: () {
                                                  tick();
                                                  setState(() {
                                                    _showLyrics = !_showLyrics;
                                                    if (_showLyrics) {
                                                      _syncActiveCue(triggerSetState: false);
                                                    }
                                                  });
                                                },
                                                child: SizedBox.square(
                                                  dimension: 28,
                                                  child: Center(
                                                    child: Icon(
                                                      Icons.notes_rounded,
                                                      size: 15,
                                                      color: _showLyrics
                                                          ? cs.onSecondaryContainer
                                                          : Colors.white,
                                                    ),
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
                    ),
                  ),
                  SizedBox(height: shortDock ? 7 : 11),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: cur != null
                              ? () => openAlbum(context, cur)
                              : (hasTrack ? _openFullPlayer : _startIdleWave),
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: shortDock ? 13.0 : 14.0,
                              letterSpacing: -0.15,
                              color: flow ? flowInk : cs.onSurface,
                            ),
                          ),
                        ),
                        if (artist.isNotEmpty)
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: cur != null
                                ? () => openArtist(context, cur)
                                : (hasTrack ? _openFullPlayer : _startIdleWave),
                            child: Text(
                              artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: shortDock ? 11.5 : 12.0,
                                fontWeight: FontWeight.w500,
                                color: flow
                                    ? flowMuted
                                    : cs.onSurfaceVariant.withValues(alpha: 0.80),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  SizedBox(height: shortDock ? 5 : 8),
                  ClampedTextScale.chrome(
                    child: StreamBuilder<Duration>(
                      stream: audio.player.positionStream,
                      initialData: audio.player.position,
                      builder: (context, posSnap) {
                        final pDur = audio.player.duration;
                        final mDur = m?.duration;
                        final rawDur = (pDur != null && pDur > Duration.zero)
                            ? pDur
                            : ((mDur != null && mDur > Duration.zero)
                                ? mDur
                                : (cur != null && cur.durationSec > 0
                                    ? Duration(milliseconds: (cur.durationSec * 1000).round())
                                    : Duration.zero));
                        final canSeek = rawDur.inMilliseconds > 0;
                        final pos = posSnap.data ?? Duration.zero;
                        final frac = _drag ??
                            (canSeek
                                ? (pos.inMilliseconds / rawDur.inMilliseconds).clamp(0.0, 1.0)
                                : 0.0);
                        return LayoutBuilder(
                          builder: (context, barBox) {
                            final w = math.max(1.0, barBox.maxWidth);
                            void seekAt(Offset local) {
                              if (!canSeek) return;
                              setState(() => _drag = (local.dx / w).clamp(0.0, 1.0));
                            }

                            void finishSeek() {
                              final d = _drag;
                              if (d == null) return;
                              tick();
                              audio.seek(rawDur * d);
                              setState(() => _drag = null);
                            }

                            return GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTapDown: canSeek ? (d) => seekAt(d.localPosition) : null,
                              onTapUp: canSeek ? (_) => finishSeek() : null,
                              onTapCancel: canSeek ? () => setState(() => _drag = null) : null,
                              onHorizontalDragStart: canSeek ? (d) => seekAt(d.localPosition) : null,
                              onHorizontalDragUpdate: canSeek ? (d) => seekAt(d.localPosition) : null,
                              onHorizontalDragEnd: canSeek ? (_) => finishSeek() : null,
                              onHorizontalDragCancel: canSeek ? () => setState(() => _drag = null) : null,
                              child: SizedBox(
                                height: 14,
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  alignment: Alignment.centerLeft,
                                  children: [
                                    if (flow)
                                      SizedBox(
                                        width: w,
                                        height: 14,
                                        child: CustomPaint(
                                          painter: _FlowGlowingStripPainter(
                                            frac: frac,
                                            isLight: !isDark,
                                            scrubbing: _drag != null,
                                          ),
                                        ),
                                      )
                                    else
                                      AnimatedContainer(
                                        duration: const Duration(milliseconds: 120),
                                        height: _drag == null ? 3.0 : 5.0,
                                        width: w,
                                        decoration: BoxDecoration(
                                          color: cs.onSurface.withValues(alpha: 0.15),
                                          borderRadius: BorderRadius.circular(999),
                                        ),
                                        alignment: Alignment.centerLeft,
                                        child: FractionallySizedBox(
                                          widthFactor: frac,
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: cs.onSurface.withValues(alpha: 0.84),
                                              borderRadius: BorderRadius.circular(999),
                                            ),
                                            child: const SizedBox.expand(),
                                          ),
                                        ),
                                      ),
                                    if (_drag != null)
                                      Positioned(
                                        bottom: 13,
                                        left: (w * frac - 42).clamp(0.0, math.max(0.0, w - 84)),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: flow
                                                ? flowInk
                                                : cs.surfaceContainerHighest.withValues(alpha: 0.94),
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: Text(
                                            '${_fmt(rawDur * frac)} / ${_fmt(rawDur)}',
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w700,
                                              color: flow ? flowBg : cs.onSurface,
                                              fontFeatures: const [FontFeature.tabularFigures()],
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
                  SizedBox(height: shortDock ? 4 : 8),
                  ClampedTextScale.chrome(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        LikeButton(
                          track: cur,
                          buttonSize: btnDim,
                          iconSize: 18,
                        ),
                        IconButton(
                          style: iconStyle,
                          iconSize: 21,
                          tooltip: tr('Предыдущий'),
                          onPressed: hasTrack ? audio.skipToPrevious : null,
                          icon: flow
                              ? PolyMinimalIcon(
                                  PolyIconKind.prev,
                                  size: 17,
                                  color: hasTrack
                                      ? flowInk
                                      : flowMuted.withValues(alpha: 0.45),
                                )
                              : Icon(
                                  Icons.skip_previous_rounded,
                                  color: hasTrack
                                      ? cs.onSurface
                                      : cs.onSurfaceVariant.withValues(alpha: 0.5),
                                ),
                        ),
                        StreamBuilder<PlaybackState>(
                          stream: audio.playbackState,
                          initialData: audio.playbackState.valueOrNull,
                          builder: (context, pbSnap) {
                            final st = pbSnap.data;
                            final playing = st?.playing ?? false;
                            final loading = st?.processingState == AudioProcessingState.loading ||
                                st?.processingState == AudioProcessingState.buffering;
                            return Material(
                              color: flow ? flowInk : cs.onSurface,
                              shape: const CircleBorder(),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: () {
                                  if (!hasTrack) {
                                    _startIdleWave();
                                    return;
                                  }
                                  tick();
                                  playing ? audio.pause() : audio.play();
                                },
                                child: SizedBox.square(
                                  dimension: playDim,
                                  child: Center(
                                    child: loading && !playing
                                        ? SizedBox.square(
                                            dimension: 17,
                                            child: PolyLiquidLoader(
                                              strokeWidth: 2.0,
                                              color: flow ? flowBg : cs.surface,
                                            ),
                                          )
                                        : Icon(
                                            playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                            size: 21,
                                            color: flow ? flowBg : cs.surface,
                                          ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                        IconButton(
                          style: iconStyle,
                          iconSize: 21,
                          tooltip: tr('Следующий'),
                          onPressed: hasTrack ? audio.skipToNext : null,
                          icon: flow
                              ? PolyMinimalIcon(
                                  PolyIconKind.next,
                                  size: 17,
                                  color: hasTrack
                                      ? flowInk
                                      : flowMuted.withValues(alpha: 0.45),
                                )
                              : Icon(
                                  Icons.skip_next_rounded,
                                  color: hasTrack
                                      ? cs.onSurface
                                      : cs.onSurfaceVariant.withValues(alpha: 0.5),
                                ),
                        ),
                        IconButton(
                          style: iconStyle,
                          iconSize: 19,
                          tooltip: tr('Ещё'),
                          onPressed: cur == null
                              ? null
                              : () => showTrackMenu(
                                    context,
                                    cur,
                                    extra: [
                                      (
                                        Icons.timer_outlined,
                                        _sleepTimerMenuLabel(),
                                        () async {
                                          await sleepTimerSheet(context);
                                          if (mounted) setState(() {});
                                        },
                                      ),
                                      (
                                        Icons.equalizer_rounded,
                                        tr('Эквалайзер'),
                                        () => equalizerSheet(context),
                                      ),
                                    ],
                                  ),
                          icon: Icon(
                            Icons.more_horiz_rounded,
                            color: flow
                                ? (cur != null
                                    ? flowInk.withValues(alpha: 0.80)
                                    : flowMuted.withValues(alpha: 0.45))
                                : (cur != null
                                    ? cs.onSurfaceVariant.withValues(alpha: 0.80)
                                    : cs.outlineVariant.withValues(alpha: 0.5)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

String greeting() {
  final h = DateTime.now().hour;
  return h < 5 ? tr('Доброй ночи') : h < 12 ? tr('Доброе утро') : h < 18 ? tr('Добрый день') : tr('Добрый вечер');
}

// ───────────────────────────────────────── home: «Моя волна» as an M3 hero carousel
class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late Future<List<Track>> wave = _firstWave();

  /// On start the last wave shows at once; the fresh one, slow on a bad network,
  /// lands in «Для тебя» below when it arrives.
  Future<List<Track>> _firstWave() async {
    final cached = await cachedWave().catchError((_) => <Track>[]);
    if (cached.length < 12) return _noteWave(smartWave());
    smartWave().then((fresh) {
      if (!mounted) return;
      final have = {for (final t in [...cached, ..._more]) '${t.source}:${t.id}'};
      setState(() => _more.addAll(fresh.where((t) => have.add('${t.source}:${t.id}'))));
    }).catchError((_) {});
    return _noteWave(Future.value(cached));
  }

  Future<List<Track>> _noteWave(Future<List<Track>> f) => f.then((v) {
        if (startupClock.isRunning) {
          startupReport = '$startupReport · волна ${startupClock.elapsedMilliseconds}';
          startupClock.stop();
        }
        return v;
      });

  /// Player queue refill callback: shows a one-time SnackBar only when active
  /// playback actually shifted wave direction.
  Future<List<Track>> _waveRefill() async {
    final list = await smartWave();
    if (waveDirectionChanged.value) {
      waveDirectionChanged.value = false;
      if (mounted && audio.isWave) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Меняю направление волны'))));
      }
    }
    return list;
  }

  /// «Для тебя» below the first batch: more wave as you scroll, endlessly.
  final List<Track> _more = [];
  List<Track> _base = const [];
  bool _loadingMore = false;
  DateTime? _lastMoreErrAt;

  void _refresh() => setState(() {
        wave = smartWave();
        _more.clear();
        _lastMoreErrAt = null;
      });

  Future<void> _loadMore() async {
    if (_loadingMore || _base.isEmpty) return;
    if (_lastMoreErrAt != null && DateTime.now().difference(_lastMoreErrAt!).inSeconds < 5) return;
    setState(() => _loadingMore = true);
    try {
      final all = [..._base, ..._more];
      final recentWindow = all.length > 120 ? all.sublist(all.length - 120) : all;
      final have = {for (final t in recentWindow) '${t.source}:${t.id}'};
      final raw = await smartWave();
      final fresh = raw.where((t) => have.add('${t.source}:${t.id}')).toList();
      if (!mounted) return;
      setState(() {
        _more.addAll(fresh);
        _lastMoreErrAt = fresh.isEmpty ? DateTime.now() : null;
      });
    } catch (_) {
      _lastMoreErrAt = DateTime.now();
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final layout = ScreenLayout.of(context);
    final hPad = layout.horizontalPadding;
    final isLand = layout.isLandscape;
    final heroHeight = isLand
        ? 128.0
        : (layout.isSplitOrShort ? 148.0 : (layout.isUltraCompact ? 172.0 : 200.0));
    final bellDim = isLand ? 34.0 : (layout.isFoldCover ? 34.0 : 38.0);
    final flowHome = isFlowSurfacePreset() || isLavaGlassPreset();
    if (flowHome) {
      return _buildLavaMobileHome(context, layout: layout, hPad: hPad, isLand: isLand, bellDim: bellDim);
    }
    return SafeArea(
      top: true,
      bottom: false,
      child: WithSelection(
        allTracks: () => [..._base.skip(12), ..._more],
      builder: (context, sel) => RefreshIndicator(
        onRefresh: () async => _refresh(),
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.depth == 0 && n.metrics.axis == Axis.vertical && n.metrics.extentAfter < 600) {
              _loadMore();
            }
            return false;
          },
          child: CustomScrollView(slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(hPad, isLand ? 6 : (layout.isSplitOrShort ? 8 : 12), hPad, 0),
              sliver: SliverList.list(children: [
                Text('Poly Music', style: t.textTheme.labelLarge?.copyWith(color: t.colorScheme.primary, fontWeight: FontWeight.w700)),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            greeting(),
                            maxLines: 1,
                            style: isLand
                                ? t.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)
                                : t.textTheme.headlineLarge,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ClampedTextScale.chrome(
                      child: IconButton.filledTonal(
                        key: const ValueKey('home_wave_settings_btn'),
                        style: layout.compactIconButtonStyle(size: bellDim),
                        tooltip: tr('Настройка волны'),
                        onPressed: () {
                          tick();
                          showWaveSheet(context, onChanged: _refresh);
                        },
                        icon: Icon(
                          Icons.more_horiz_rounded,
                          size: isLand ? 19 : 21,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ClampedTextScale.chrome(
                      child: IconButton.filledTonal(
                        style: layout.compactIconButtonStyle(size: bellDim),
                        tooltip: tr('Уведомления'),
                        onPressed: () {
                          tick();
                          showNotificationsSheet(context);
                        },
                        icon: ValueListenableBuilder<int>(
                          valueListenable: unreadNotifications,
                          builder: (_, n, _) => Badge(
                            isLabelVisible: n > 0,
                            label: Text(n > 99 ? '99+' : '$n'),
                            child: Icon(
                              n > 0 ? Icons.notifications_rounded : Icons.notifications_none_rounded,
                              size: isLand ? 19 : 21,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                SizedBox(height: isLand ? 6 : (layout.isSplitOrShort ? 10 : 16)),
              ]),
            ),
            FutureBuilder<List<Track>>(
              future: wave,
              builder: (context, snap) {
                final list = snap.data ?? const <Track>[];
                // An empty answer is a failure too — not a spinner forever (new users with
                // no likes got that when SoundCloud's chart came back empty).
                if (snap.hasError || (snap.connectionState == ConnectionState.done && list.isEmpty)) {
                  return SliverPadding(
                    padding: EdgeInsets.symmetric(horizontal: hPad),
                    sliver: SliverToBoxAdapter(
                      child: Column(children: [
                        _Hint(snap.hasError ? friendlyError(snap.error!) : tr('Не удалось собрать волну — проверь интернет')),
                        FilledButton.tonalIcon(onPressed: _refresh, icon: const Icon(Icons.refresh_rounded), label: Text(tr('Повторить'))),
                      ]),
                    ),
                  );
                }
                if (list.isEmpty) return const SliverToBoxAdapter(child: SizedBox(height: 200, child: Center(child: PolyLiquidLoader())));
                _base = list;
                final feed = [...list.skip(12), ..._more];
                return SliverMainAxisGroup(slivers: [
                  SliverPadding(
                    padding: EdgeInsets.symmetric(horizontal: hPad),
                    sliver: SliverList.list(children: [
                      Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                        Expanded(
                          child: Text(
                            tr('Моя волна'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                          ),
                        ),
                        const SizedBox(width: 8),
                        const WaveStreakBadge(compact: true),
                      ]),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: heroHeight,
                        child: CarouselView.weighted(
                          flexWeights: const [7, 2, 1],
                          itemSnapping: true,
                          onTap: (i) => audio.playList(list, i, more: _waveRefill, wave: true),
                          children: [for (final trk in list.take(12)) _WaveCard(trk)],
                        ),
                      ),
                      const FavoritesShelf(),
                      const BlendShelf(),
                      _MobileWaveDiscoveryHub(
                        fallbackTracks: list,
                        isLand: isLand,
                      ),
                      SizedBox(height: isLand ? 14 : 24),
                      Text(tr('Для тебя'), style: t.textTheme.headlineSmall),
                      const SizedBox(height: 10),
                    ]),
                  ),
                  SliverPadding(
                    padding: EdgeInsets.symmetric(horizontal: hPad),
                    sliver: TrackGroup(
                      tracks: feed,
                      selection: sel,
                      sliver: true,
                      onPlay: (i) => audio.playList(feed, i, more: _waveRefill, wave: true),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: sel.active ? 96 : 72,
                      child: Center(child: _loadingMore ? const PolyLiquidLoader() : null),
                    ),
                  ),
                ]);
              },
            ),
          ]),
        ),
      ),
    ),
    );
  }
  Widget _buildLavaMobileHome(
    BuildContext context, {
    required ScreenLayout layout,
    required double hPad,
    required bool isLand,
    required double bellDim,
  }) {
    final t = Theme.of(context);
    final isDark = t.brightness == Brightness.dark;
    final inCockpit = _CockpitScope.of(context);
    final topPad = MediaQuery.paddingOf(context).top;
    final bgColor = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.60 : 0.58);
    final showFlowPlasma = !inCockpit || isFlowSurfacePreset();

    return WithSelection(
      allTracks: () => [..._base.skip(12), ..._more],
      builder: (context, sel) => ColoredBox(
        color: inCockpit && !isFlowSurfacePreset() ? Colors.transparent : bgColor,
        child: Stack(
          fit: StackFit.expand,
          children: [
            RefreshIndicator(
          onRefresh: () async => _refresh(),
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.depth == 0 && n.metrics.axis == Axis.vertical && n.metrics.extentAfter < 600) {
                _loadMore();
              }
              return false;
            },
            child: CustomScrollView(
              slivers: [
                // 1. Full-bleed borderless live Flow Surface halftone plasma + tight editorial «Моя волна»
                SliverToBoxAdapter(
                  child: Stack(
                    children: [
                      if (showFlowPlasma)
                        Positioned.fill(
                          child: FlowSurfaceCanvas(
                            mode: FlowSurfaceMode.halftoneWave,
                            isLight: !isDark,
                            plasmaTarget: const FlowPlasmaTarget(
                              centerX: 0.84,
                              centerY: 0.44,
                              spread: 0.78,
                              intensity: 0.94,
                              paletteMix: 0.0,
                              safeLeftPx: 196.0,
                              minSafeLeft: 0.48,
                              maxSafeLeft: 0.62,
                            ),
                          ),
                        ),
                      // Silky multi-stop dissolve into exact #000000 / #F4F3EE canvas (zero seam)
                      if (showFlowPlasma)
                        Positioned.fill(
                          child: IgnorePointer(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  stops: const [0.0, 0.38, 0.58, 0.76, 0.90, 1.0],
                                  colors: [
                                    bgColor.withValues(alpha: isDark ? 0.22 : 0.18),
                                    Colors.transparent,
                                    bgColor.withValues(alpha: 0.18),
                                    bgColor.withValues(alpha: 0.62),
                                    bgColor.withValues(alpha: 0.92),
                                    bgColor,
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          hPad,
                          topPad + (isLand ? 8 : 10),
                          hPad,
                          isLand ? 8 : 12,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Top bar: exact PolyStarburstMark + Poly Music on left + minimal notification bell on right
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                FlowTextVeil(
                                  padX: 22,
                                  padY: 10,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      PolyStarburstMark(
                                        size: isLand ? 19 : 21,
                                        color: ink,
                                      ),
                                      const SizedBox(width: 7),
                                      Text(
                                        'Poly Music',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: isLand ? 14.0 : 14.8,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: -0.2,
                                          color: ink,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const Spacer(),
                                const SizedBox(width: 8),
                                ClampedTextScale.chrome(
                                  child: Tooltip(
                                    message: tr('Настройка волны'),
                                    child: Material(
                                      color: isDark
                                          ? const Color(0xFF08080A).withValues(alpha: 0.72)
                                          : const Color(0xFFFFFFFF).withValues(alpha: 0.78),
                                      shape: CircleBorder(
                                        side: BorderSide(
                                          color: ink.withValues(alpha: isDark ? 0.14 : 0.10),
                                          width: 1,
                                        ),
                                      ),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        key: const ValueKey('home_wave_settings_btn'),
                                        customBorder: const CircleBorder(),
                                        onTap: () {
                                          tick();
                                          showWaveSheet(context, onChanged: _refresh);
                                        },
                                        child: SizedBox.square(
                                          dimension: isLand ? math.min(bellDim, 34.0) : bellDim,
                                          child: Center(
                                            child: Icon(
                                              Icons.more_horiz_rounded,
                                              size: isLand ? 17 : 19,
                                              color: ink,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                ClampedTextScale.chrome(
                                  child: Material(
                                    color: isDark
                                        ? const Color(0xFF08080A).withValues(alpha: 0.72)
                                        : const Color(0xFFFFFFFF).withValues(alpha: 0.78),
                                    shape: CircleBorder(
                                      side: BorderSide(
                                        color: ink.withValues(alpha: isDark ? 0.14 : 0.10),
                                        width: 1,
                                      ),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      customBorder: const CircleBorder(),
                                      onTap: () {
                                        tick();
                                        showNotificationsSheet(context);
                                      },
                                      child: SizedBox.square(
                                        dimension: isLand ? math.min(bellDim, 34.0) : bellDim,
                                        child: Center(
                                          child: ValueListenableBuilder<int>(
                                            valueListenable: unreadNotifications,
                                            builder: (_, n, _) => Badge(
                                              isLabelVisible: n > 0,
                                              label: Text(n > 99 ? '99+' : '$n'),
                                              child: PolyMinimalIcon(
                                                PolyIconKind.bell,
                                                size: isLand ? 16 : 18,
                                                color: ink,
                                                active: n > 0,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            SizedBox(height: isLand ? 10 : 18),
                            // Left-aligned editorial «Моя волна» + single «Слушать / Пауза» pill (no overline, no tune button)
                            StreamBuilder<PlaybackState>(
                              stream: audio.playbackState,
                              initialData: audio.playbackState.valueOrNull,
                              builder: (context, pbSnap) {
                                final isWavePlaying = (pbSnap.data?.playing ?? false) && audio.isWave;
                                final ctaBg = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
                                final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
                                return GestureDetector(
                                  behavior: HitTestBehavior.translucent,
                                  onLongPress: () {
                                    tick();
                                    showWaveSheet(context, onChanged: _refresh);
                                  },
                                  child: FlowTextVeil(
                                    padX: 32,
                                    padY: 20,
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        ValueListenableBuilder<Account?>(
                                          valueListenable: Api.instance.account,
                                          builder: (context, acc, _) {
                                            final name = acc?.displayName?.trim().isNotEmpty == true
                                                ? acc!.displayName!.trim()
                                                : (acc?.username?.trim().isNotEmpty == true
                                                    ? acc!.username!.trim()
                                                    : null);
                                            final hello = name != null ? '${greeting()}, $name' : greeting();
                                            return Text(
                                              hello,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: isLand ? 11.4 : 12.2,
                                                fontWeight: FontWeight.w500,
                                                color: ink2,
                                              ),
                                            );
                                          },
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          tr('Моя волна'),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: isLand ? 24 : 33,
                                            height: 1.04,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: -0.9,
                                            color: ink,
                                          ),
                                        ),
                                        SizedBox(height: isLand ? 4 : 6),
                                        ConstrainedBox(
                                          constraints: BoxConstraints(maxWidth: isLand ? 248 : 238),
                                          child: Text(
                                            isWavePlaying && audio.current != null
                                                ? '${audio.current!.artist} — ${audio.current!.title}'
                                                : tr('Бесконечный поток, который подстраивается под твой ритм и вкус'),
                                            maxLines: isLand ? 1 : 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: isLand ? 11.6 : 12.5,
                                              height: 1.36,
                                              fontWeight: FontWeight.w400,
                                              color: ink.withValues(alpha: 0.74),
                                            ),
                                          ),
                                        ),
                                        SizedBox(height: isLand ? 9 : 14),
                                        Material(
                                          color: ctaBg,
                                          borderRadius: BorderRadius.circular(999),
                                          elevation: 0,
                                          child: InkWell(
                                            borderRadius: BorderRadius.circular(999),
                                            onTap: () {
                                              tick();
                                              if (audio.isWave && audio.current != null) {
                                                isWavePlaying ? audio.pause() : audio.play();
                                              } else if (_base.isNotEmpty) {
                                                audio.playList(_base, 0, more: _waveRefill, wave: true);
                                              } else {
                                                _refresh();
                                              }
                                            },
                                            child: AnimatedContainer(
                                              duration: const Duration(milliseconds: 220),
                                              curve: Curves.easeOutCubic,
                                              height: isLand ? 34 : 42,
                                              padding: EdgeInsets.symmetric(horizontal: isLand ? 18 : 22),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  AnimatedSwitcher(
                                                    duration: const Duration(milliseconds: 180),
                                                    transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
                                                    child: Icon(
                                                      isWavePlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                                      key: ValueKey<bool>(isWavePlaying),
                                                      size: isLand ? 18 : 21,
                                                      color: ctaFg,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    isWavePlaying ? tr('Пауза') : tr('Слушать'),
                                                    style: TextStyle(
                                                      fontSize: isLand ? 12.6 : 13.6,
                                                      fontWeight: FontWeight.w700,
                                                      letterSpacing: -0.1,
                                                      color: ctaFg,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                // 2. Content shelves: «Собрано для тебя» lifted right below the plasma!
                FutureBuilder<List<Track>>(
                  future: wave,
                  builder: (context, snap) {
                    final list = snap.data ?? const <Track>[];
                    if (snap.hasError || (snap.connectionState == ConnectionState.done && list.isEmpty)) {
                      return SliverPadding(
                        padding: EdgeInsets.symmetric(horizontal: hPad),
                        sliver: SliverToBoxAdapter(
                          child: Column(children: [
                            _Hint(snap.hasError ? friendlyError(snap.error!) : tr('Не удалось собрать волну — проверь интернет')),
                            FilledButton.tonalIcon(onPressed: _refresh, icon: const Icon(Icons.refresh_rounded), label: Text(tr('Повторить'))),
                          ]),
                        ),
                      );
                    }
                    if (list.isEmpty) {
                      return const SliverToBoxAdapter(
                        child: SizedBox(height: 180, child: Center(child: PolyLiquidLoader())),
                      );
                    }
                    _base = list;
                    final feed = [...list.skip(12), ..._more];
                    return SliverMainAxisGroup(slivers: [
                      SliverPadding(
                        padding: EdgeInsets.symmetric(horizontal: hPad),
                        sliver: SliverList.list(children: [
                          _MobileWaveDiscoveryHub(
                            fallbackTracks: list,
                            isLand: isLand,
                          ),
                          const FavoritesShelf(),
                          const BlendShelf(),
                          if (!isLand) ...[
                            const SizedBox(height: 20),
                            const FriendsNowRow(),
                          ],
                          SizedBox(height: isLand ? 12 : 20),
                          Text(
                            tr('Для тебя'),
                            style: t.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w800,
                              color: isFlowSurfacePreset()
                                  ? ink
                                  : LavaGlassPalette.satinWhite,
                            ),
                          ),
                          const SizedBox(height: 10),
                        ]),
                      ),
                      SliverPadding(
                        padding: EdgeInsets.symmetric(horizontal: hPad),
                        sliver: TrackGroup(
                          tracks: feed,
                          selection: sel,
                          sliver: true,
                          onPlay: (i) => audio.playList(feed, i, more: _waveRefill, wave: true),
                        ),
                      ),
                      SliverToBoxAdapter(
                        child: SizedBox(
                          height: sel.active ? 112 : 88,
                          child: Center(child: _loadingMore ? const PolyLiquidLoader() : null),
                        ),
                      ),
                    ]);
                  },
                ),
              ],
            ),
          ),
        ),
            if (!inCockpit && topPad > 0)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: topPad + 36,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const [0.0, 0.28, 0.56, 0.82, 1.0],
                        colors: [
                          bgColor.withValues(alpha: 0.76),
                          bgColor.withValues(alpha: 0.46),
                          bgColor.withValues(alpha: 0.18),
                          bgColor.withValues(alpha: 0.04),
                          bgColor.withValues(alpha: 0.0),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _WaveCard extends StatelessWidget {
  const _WaveCard(this.t);
  final Track t;
  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, c) {
        final cs = Theme.of(context).colorScheme;
        final dual = isDualAccentPreset();
        final pad = c.maxWidth < 180 ? 12.0 : 16.0;
        final titleSize = (c.maxWidth < 180 || c.maxHeight < 145) ? 17.0 : 22.0;
        return Stack(fit: StackFit.expand, children: [
          if (t.artwork != null)
            artImage(t.artwork!, size: double.infinity)
          else
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: dual
                      ? [cs.primaryContainer, cs.tertiaryContainer, cs.surfaceContainer]
                      : [cs.primaryContainer, cs.surfaceContainerHigh],
                ),
              ),
            ),
          // ↑ full size: carousel items grow and shrink while swiped.
          // The peeking (narrow) items of the carousel show just the cover.
          if (c.maxWidth >= 128) ...[
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Colors.black87], stops: [.35, 1]),
              ),
            ),
            Positioned(
              left: pad,
              right: pad,
              bottom: c.maxHeight < 160 ? 10 : 14,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(
                  tr('МОЯ ВОЛНА'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: .8,
                    color: dual ? cs.tertiary : Colors.white.withValues(alpha: .8),
                  ),
                ),
                Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: titleSize, fontWeight: FontWeight.w800, color: Colors.white)),
              ]),
            ),
          ],
        ]);
      });
}

class _MobileWaveDiscoveryHub extends StatefulWidget {
  const _MobileWaveDiscoveryHub({
    required this.fallbackTracks,
    required this.isLand,
  });

  final List<Track> fallbackTracks;
  final bool isLand;

  @override
  State<_MobileWaveDiscoveryHub> createState() => _MobileWaveDiscoveryHubState();
}

class _MobileWaveDiscoveryHubState extends State<_MobileWaveDiscoveryHub> {
  List<WaveCollection> _personal = const [];
  List<WaveArtistPick> _artists = const [];
  final Map<String, String?> _artistAvatars = <String, String?>{};
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    waveMixesCacheVersion.addListener(_onMixCacheUpdated);
    unawaited(_load());
  }

  @override
  void dispose() {
    waveMixesCacheVersion.removeListener(_onMixCacheUpdated);
    super.dispose();
  }

  void _onMixCacheUpdated() {
    if (!mounted) return;
    unawaited(() async {
      final refreshed = await buildPersonalMixes();
      if (mounted) setState(() => _personal = refreshed);
    }());
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    try {
      final personal = await buildPersonalMixes();
      final baseArtists = await buildRecommendedArtists(
        fallbackTracks: widget.fallbackTracks,
      );
      if (!mounted) return;
      setState(() {
        _personal = personal;
        _artists = baseArtists;
      });
      schedulePrewarmPersonalMixes(personal);
      final hub = await fetchWaveHub();
      if (!mounted) return;
      if (hub != null) {
        final enrichedPersonal = await buildPersonalMixes(hub: hub);
        final enrichedArtists = await buildRecommendedArtists(
          hub: hub,
          fallbackTracks: widget.fallbackTracks,
        );
        if (!mounted) return;
        setState(() {
          _personal = enrichedPersonal;
          _artists = enrichedArtists;
        });
      }
      for (final a in _artists.take(8)) {
        if (a.avatarUrl != null && a.avatarUrl!.isNotEmpty) {
          _artistAvatars[a.name] = a.avatarUrl;
          continue;
        }
        if (_artistAvatars.containsKey(a.name)) continue;
        final url = await safeLookupArtistAvatar(a.name);
        if (!mounted) return;
        if (url != null && url.isNotEmpty) {
          setState(() => _artistAvatars[a.name] = url);
        }
      }
    } catch (_) {
    } finally {
      _loading = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final flow = isFlowSurfacePreset();
    final isDark = t.brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final ink3 = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final ctaBg = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
    const mixDotSets = <List<Color>>[
      [Color(0xFF00C8FF), Color(0xFFFFD500), Color(0xFFFF3300)],
      [Color(0xFF7B61FF), Color(0xFFFF6FE5), Color(0xFF00C8FF)],
      [Color(0xFFFF7A3D), Color(0xFFF3E75C), Color(0xFF34E29C)],
      [Color(0xFFFFB800), Color(0xFFFF4F8B), Color(0xFF7E46FF)],
    ];
    final gap = widget.isLand ? 8.0 : 12.0;
    final cardDim = widget.isLand ? 96.0 : 122.0;
    final textScale =
        (MediaQuery.textScalerOf(context).scale(14.0) / 14.0).clamp(1.0, 1.5);
    final mixShelfH = cardDim + 48.0 + (textScale - 1.0) * 26.0;
    final artistShelfH = 144.0 + (textScale - 1.0) * 28.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_personal.isNotEmpty) ...[
          SizedBox(height: gap),
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('Собрано для тебя'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.3,
                    color: ink,
                  ),
                ),
              ),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  tick();
                  showModalBottomSheet<void>(
                    context: context,
                    showDragHandle: true,
                    backgroundColor: isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE),
                    shape: RoundedRectangleBorder(
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                      side: BorderSide(
                        color: ink.withValues(alpha: isDark ? 0.14 : 0.12),
                        width: 1,
                      ),
                    ),
                    builder: (sheetCtx) => SafeArea(
                      child: ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                        itemCount: _personal.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          thickness: 1,
                          color: ink.withValues(alpha: isDark ? 0.08 : 0.09),
                        ),
                        itemBuilder: (_, idx) {
                          final col = _personal[idx];
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(vertical: 4),
                            leading: WaveCollectionArtwork(
                              collection: col,
                              size: 44,
                              borderRadius: 6,
                              showCornerEmblem: false,
                            ),
                            title: Text(
                              col.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontWeight: FontWeight.w600, color: ink),
                            ),
                            subtitle: Text(
                              col.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: ink3),
                            ),
                            trailing: Icon(Icons.chevron_right_rounded, color: ink3, size: 18),
                            onTap: () {
                              Navigator.pop(sheetCtx);
                              openWaveCollection(context, col);
                            },
                          );
                        },
                      ),
                    ),
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                  child: Text(
                    '${tr('ВСЕ')} ${_personal.length} ›',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.1,
                      color: ink3,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: mixShelfH,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 1, vertical: 2),
              scrollDirection: Axis.horizontal,
              itemCount: _personal.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) {
                final col = _personal[i];
                final coverRadius = BorderRadius.circular(6);
                String? firstArt;
                for (final trk in col.seedTracks) {
                  final a = trk.artwork?.trim();
                  if (a != null && a.isNotEmpty) {
                    firstArt = a;
                    break;
                  }
                }
                return SizedBox(
                  width: cardDim,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      tick();
                      openWaveCollection(context, col);
                    },
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: cardDim,
                          height: cardDim,
                          decoration: BoxDecoration(
                            borderRadius: coverRadius,
                            border: Border.all(
                              color: ink.withValues(alpha: isDark ? 0.09 : 0.10),
                              width: 1.0,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: firstArt != null
                              ? artImage(firstArt, size: cardDim * 2)
                              : WaveCollectionArtwork(
                                  collection: col,
                                  size: cardDim,
                                  borderRadius: 6,
                                  showCornerEmblem: false,
                                ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    col.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.0,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.15,
                                      color: ink,
                                    ),
                                  ),
                                  Text(
                                    col.subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: t.textTheme.bodySmall?.copyWith(
                                      color: flow
                                          ? ink.withValues(alpha: 0.56)
                                          : cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (flow) ...[
                              const SizedBox(width: 5),
                              Padding(
                                padding: const EdgeInsets.only(top: 5),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    for (var d = 0; d < 3; d++) ...[
                                      if (d > 0) const SizedBox(width: 2.5),
                                      Container(
                                        width: 4,
                                        height: 4,
                                        decoration: BoxDecoration(
                                          color: mixDotSets[i % mixDotSets.length][d],
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
        if (_artists.isNotEmpty) ...[
          SizedBox(height: gap),
          Text(
            tr('Артисты для тебя'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: artistShelfH,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
              scrollDirection: Axis.horizontal,
              itemCount: _artists.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) {
                final a = _artists[i];
                final artUrl = _artistAvatars[a.name] ?? a.avatarUrl;
                return SizedBox(
                  width: 98,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () {
                      tick();
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => ArtistPage(
                            source: normalizeArtistSource(a.source),
                            name: a.name,
                          ),
                        ),
                      );
                    },
                    child: Column(
                      children: [
                        Stack(
                          children: [
                            Container(
                              width: 88,
                              height: 88,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: flow
                                    ? (isDark
                                        ? const Color(0xFF121215)
                                        : const Color(0xFFE7E6E0))
                                    : cs.surfaceContainerHighest,
                                border: Border.all(
                                  color: flow
                                      ? ink.withValues(alpha: isDark ? 0.14 : 0.11)
                                      : Colors.white.withValues(alpha: 0.08),
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: artUrl != null && artUrl.isNotEmpty
                                  ? artImage(artUrl, size: 88)
                                  : Icon(
                                      Icons.person_rounded,
                                      size: 36,
                                      color: flow
                                          ? ink.withValues(alpha: 0.62)
                                          : cs.onSurfaceVariant,
                                    ),
                            ),
                            Positioned(
                              right: 0,
                              bottom: 0,
                              child: Material(
                                color: flow ? ctaBg : cs.primary,
                                shape: const CircleBorder(),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () {
                                    tick();
                                    unawaited(
                                      playArtistWave(
                                        context,
                                        a.name,
                                        source: a.source,
                                      ),
                                    );
                                  },
                                  child: SizedBox.square(
                                    dimension: 28,
                                    child: Icon(
                                      Icons.play_arrow_rounded,
                                      size: 17,
                                      color: flow ? ctaFg : cs.onPrimary,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          a.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: t.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          a.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: t.textTheme.bodySmall?.copyWith(
                            fontSize: 11,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ],
    );
  }
}

// ───────────────────────────────────────── search
class SearchPage extends StatefulWidget {
  const SearchPage({super.key});
  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final controller = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  Future<List<Track>>? results;
  Future<(Artist, String)?>? artistHit; // the query is an artist's exact name
  List<String> hints = [];
  String source = activeSearchSource.value;

  static const _sources = [
    ('all', 'Всё', 'Всё'),
    ('soundcloud', 'SC', 'SoundCloud'),
    ('youtube', 'YT', 'YouTube'),
    ('bandcamp', 'BC', 'Bandcamp'),
    ('spotify', 'SP', 'Spotify'),
    ('custom', 'Своё', 'Своё'),
  ];

  void _onSearchPresetChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _onActiveSearchSourceChanged() {
    if (!mounted) return;
    final next = activeSearchSource.value;
    if (next == source) return;
    setState(() => source = next);
  }

  Future<void> _openCustomPresetSheet() async {
    final saved = await showCustomSearchPresetSheet(context);
    if (!mounted || saved == null) return;
    setState(() => source = 'custom');
    if (controller.text.trim().isNotEmpty) {
      run(controller.text);
    }
  }

  void _pickSource(String id, String name) {
    if (id == source) return;
    HapticFeedback.selectionClick();
    setState(() => source = id);
    unawaited(setActiveSearchSource(id));
    if (controller.text.trim().isNotEmpty) run(controller.text);
  }

  Widget _sourceRow(ThemeData t, ScreenLayout layout) {
    final compact = layout.isFoldCover || layout.isUltraCompact;
    final preset = customSearchPreset.value;
    return ClampedTextScale.chrome(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(0, 0, 0, 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: SearchSourceWheelPicker(
            selectedId: source,
            resultCount: results != null ? _searchResultCount : null,
            compact: compact,
            enableCustomPreset: true,
            customLabel: preset.wheelLabel,
            customTooltip: preset.tooltipText,
            onConfigureCustom: () => unawaited(_openCustomPresetSheet()),
            onSelected: (id) {
              final match = _sources.firstWhere(
                (e) => e.$1 == id,
                orElse: () => _sources.first,
              );
              _pickSource(match.$1, match.$3);
            },
          ),
        ),
      ),
    );
  }

  late Future<List<String>> history = searchHistory().catchError((_) => <String>[]);
  late Future<List<(Track, DateTime)>> _recentHistory =
      listenHistory().catchError((_) => <(Track, DateTime)>[]);
  Future<(Track, String)?>? lyricHit;
  Timer? debounce;
  Timer? _quickTimer;
  int hintGen = 0; // bumped on submit: a suggest() already in flight is then dropped
  List<Track> _visibleTracks = const [];
  int? _searchResultCount;
  List<Track> _quickTracks = const [];
  List<Track>? _cachedLocalTracks;
  Set<String> _quickLikedKeys = const {};
  TrackSelection? _sel;

  @override
  void initState() {
    super.initState();
    historyVersion.addListener(_onListenHistoryChanged);
    customSearchPreset.addListener(_onSearchPresetChanged);
    activeSearchSource.addListener(_onActiveSearchSourceChanged);
    unawaited(ensureSearchSourcePrefsLoaded());
  }

  void _onListenHistoryChanged() {
    if (!mounted) return;
    setState(() {
      _recentHistory = listenHistory().catchError((_) => <(Track, DateTime)>[]);
      _cachedLocalTracks = null;
    });
  }

  static final RegExp _quickNormRe = RegExp(r'[^a-zа-я0-9]+', unicode: true);

  static String _normQuick(String s) =>
      s.toLowerCase().replaceAll('ё', 'е').replaceAll(_quickNormRe, ' ').trim();

  static int _scoreMobileQuickTrack(String rawQ, Track t) {
    final nq = _normQuick(rawQ);
    if (nq.isEmpty) return 0;
    final nt = _normQuick(t.title);
    if (nt.isEmpty) return 0;
    final na = _normQuick(t.artist);
    final combined = na.isEmpty ? nt : '$na $nt';
    if (nq.length < 3) {
      if (nt == nq) return 100;
      if (nt.startsWith(nq)) return 90;
      if (nt.split(' ').any((w) => w.startsWith(nq))) return 76;
      if (na.isNotEmpty && na.startsWith(nq)) return 72;
      if (na.isNotEmpty && na.split(' ').any((w) => w.startsWith(nq))) return 64;
      return 0;
    }
    if (nt == nq) return 100;
    if (na.isNotEmpty && (combined == nq || '$nt $na' == nq)) return 95;
    if (nt.startsWith(nq) || (na.isNotEmpty && combined.startsWith(nq))) return 80;
    final qTokens = nq.split(' ').where((w) => w.length >= 2).toList();
    if (qTokens.isNotEmpty) {
      final cTokens = combined.split(' ').where((w) => w.isNotEmpty).toList();
      final tTokens = nt.split(' ').where((w) => w.isNotEmpty).toList();
      if (qTokens.every((qt) => cTokens.any((ct) => ct.startsWith(qt))) &&
          qTokens.any((qt) => tTokens.any((tt) => tt.startsWith(qt)))) {
        return 75;
      }
    }
    if (nq.length >= 4 && nt.contains(nq)) return 65;
    return 0;
  }

  static List<Track> _rankMobileQuickTracks(String q, Iterable<Track> pool, {int limit = 4}) {
    final nq = _normQuick(q);
    if (nq.isEmpty) return const <Track>[];
    final seenIds = <String>{};
    final seenMeta = <String>{};
    final scored = <({Track t, int score, int starts, int art})>[];
    for (final t in pool) {
      if (!seenIds.add('${t.source}:${t.id}')) continue;
      final sc = _scoreMobileQuickTrack(q, t);
      if (sc < 60) continue;
      if (!seenMeta.add('${_normQuick(t.title)}|${_normQuick(t.artist)}')) continue;
      scored.add((
        t: t,
        score: sc,
        starts: _normQuick(t.title).startsWith(nq) ? 1 : 0,
        art: (t.artwork != null && t.artwork!.isNotEmpty) ? 1 : 0,
      ));
    }
    scored.sort((a, b) {
      final s = b.score.compareTo(a.score);
      if (s != 0) return s;
      final st = b.starts.compareTo(a.starts);
      if (st != 0) return st;
      return b.art.compareTo(a.art);
    });
    return [for (final x in scored.take(limit)) x.t];
  }

  Future<void> _ensureMobileLocalPool() async {
    if (_cachedLocalTracks != null) return;
    try {
      final res = await Future.wait<List<Track>>([
        favorites().catchError((_) => <Track>[]),
        listenHistory().then((h) => [for (final (t, _) in h) t]).catchError((_) => <Track>[]),
      ]);
      _quickLikedKeys = {for (final t in res[0]) '${t.source}:${t.id}'};
      _cachedLocalTracks = [...res[0], ...res[1]];
    } catch (_) {
      _cachedLocalTracks = const [];
    }
  }

  Future<void> _toggleQuickLike(Track t) async {
    tick();
    final key = '${t.source}:${t.id}';
    final wasLiked = _quickLikedKeys.contains(key);
    setState(() {
      final next = Set<String>.of(_quickLikedKeys);
      if (wasLiked) {
        next.remove(key);
      } else {
        next.add(key);
      }
      _quickLikedKeys = next;
    });
    try {
      final liked = await toggleTrackFavoriteWithWave(t);
      favoritesVersion.value++;
      scheduleSync();
      if (!mounted) return;
      setState(() {
        final next = Set<String>.of(_quickLikedKeys);
        if (liked) {
          next.add(key);
        } else {
          next.remove(key);
        }
        _quickLikedKeys = next;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        final next = Set<String>.of(_quickLikedKeys);
        if (wasLiked) {
          next.add(key);
        } else {
          next.remove(key);
        }
        _quickLikedKeys = next;
      });
    }
  }

  Future<(Artist, String)?> _findArtistWithFallback(String q, String src) async {
    final local = await findArtist(q, src).catchError((_) => null);
    if (local != null) return local;
    final norm = normalizeSearchSourceId(src);
    final wantsSpotify = norm == 'spotify' ||
        (norm == kCustomSearchSourceId &&
            customSearchPreset.value.sources.contains('spotify'));
    if (wantsSpotify && Api.instance.signedIn) {
      return fetchArtistServerFallback(q, source: 'spotify');
    }
    return null;
  }

  void run(String q) {
    debounce?.cancel(); // a late suggestion must not pop up over the results
    _quickTimer?.cancel();
    hintGen++;
    q = q.trim();
    _dismissKeyboardAndFocus();
    _searchFocus.unfocus();
    controller.text = q;
    _sel?.clear();
    setState(() {
      hints = [];
      _quickTracks = const [];
      _searchResultCount = null;
      final req = q.isEmpty
          ? null
          : searchWithSelectedSource(query: q, source: source);
      results = req;
      if (req != null) {
        req.then((found) {
          if (mounted && identical(results, req)) {
            setState(() => _searchResultCount = found.length);
          }
        }).catchError((_) {});
      }
      artistHit = q.isEmpty ? null : _findArtistWithFallback(q, source);
      lyricHit = q.isEmpty ? null : findLyricHit(q);
      if (q.isNotEmpty && !incognitoOn.value) {
        rememberSearch(query: q)
            .then((_) {
              scheduleSync();
              if (mounted) setState(() => history = searchHistory().catchError((_) => <String>[]));
            })
            .catchError((_) {});
      }
    });
  }

  void typed(String q) {
    setState(() {});
    debounce?.cancel();
    _quickTimer?.cancel();
    final trimmed = q.trim();
    if (trimmed.isEmpty) {
      hintGen++;
      setState(() {
        hints = [];
        _quickTracks = const [];
      });
      return;
    }
    final gen = ++hintGen;
    if (_cachedLocalTracks != null) {
      final instant = _rankMobileQuickTracks(trimmed, _cachedLocalTracks!, limit: 4);
      setState(() => _quickTracks = instant);
    } else {
      unawaited(_ensureMobileLocalPool().then((_) {
        if (!mounted || gen != hintGen || controller.text.trim() != trimmed) return;
        final instant = _rankMobileQuickTracks(trimmed, _cachedLocalTracks ?? const [], limit: 4);
        if (instant.isNotEmpty) setState(() => _quickTracks = instant);
      }));
    }
    debounce = Timer(const Duration(milliseconds: 190), () async {
      List<String> h;
      try {
        h = await suggest(prefix: trimmed);
      } catch (_) {
        h = const [];
      }
      if (mounted && gen == hintGen && controller.text.trim() == trimmed) {
        setState(() => hints = h.take(4).toList());
      }
    });
    _quickTimer = Timer(const Duration(milliseconds: 280), () async {
      await _ensureMobileLocalPool();
      final quickSources =
          resolveQuickSearchSources(source, includeSpotify: false);
      final lists = await Future.wait<List<Track>>([
        for (final s in quickSources)
          searchIn(query: trimmed, source: s).catchError((_) => <Track>[]),
      ]);
      if (!mounted || gen != hintGen || controller.text.trim() != trimmed) return;
      final ranked = _rankMobileQuickTracks(
        trimmed,
        [...(_cachedLocalTracks ?? const []), for (final l in lists) ...l],
        limit: 4,
      );
      setState(() => _quickTracks = ranked);
    });
  }

  @override
  void dispose() {
    historyVersion.removeListener(_onListenHistoryChanged);
    customSearchPreset.removeListener(_onSearchPresetChanged);
    activeSearchSource.removeListener(_onActiveSearchSourceChanged);
    debounce?.cancel();
    _quickTimer?.cancel();
    _searchFocus.dispose();
    controller.dispose();
    super.dispose();
  }

  Widget _buildRecentQueries(ThemeData t, ScreenLayout layout) {
    return FutureBuilder<List<String>>(
      future: history,
      builder: (context, snap) {
        final h = snap.data ?? const <String>[];
        if (h.isEmpty) return const SizedBox.shrink();
        Future<void> forget(Iterable<String> qs) async {
          for (final q in qs.toList()) {
            await forgetSearch(query: q);
          }
          scheduleSync();
          if (mounted) {
            setState(() => history = searchHistory().catchError((_) => <String>[]));
          }
        }

        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
              child: Text(
                tr('Недавние запросы'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
              ),
            ),
            TextButton(
              style: layout.isCompact
                  ? TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    )
                  : null,
              onPressed: () async {
                if (!await showPolyConfirmDialog(
                  context,
                  title: tr('Очистить историю поиска?'),
                  message: tr('Все недавние поисковые запросы будут удалены.'),
                )) {
                  return;
                }
                await forget(h);
              },
              child: Text(tr('Очистить всё')),
            ),
          ]),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 46.0 * 5),
            child: Material(
              type: MaterialType.transparency,
              child: ListView(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                children: [
                  for (final q in h)
                    ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      tileColor: Colors.transparent,
                      minVerticalPadding: 0,
                      contentPadding: const EdgeInsets.only(left: 4),
                      leading: Icon(Icons.history_rounded, size: 20, color: t.colorScheme.onSurfaceVariant),
                      minLeadingWidth: 24,
                      title: Text(q, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14.5)),
                      onTap: () => run(q),
                      trailing: IconButton(
                        style: layout.compactIconButtonStyle(size: 32),
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () => forget([q]),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ]);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final layout = ScreenLayout.of(context);
    final statusTop = MediaQuery.paddingOf(context).top;
    final shortLand = MediaQuery.sizeOf(context).height < 460;
    final hPad = layout.horizontalPadding;
    final flow = isFlowSurfacePreset();
    final barMinH = flow
        ? (shortLand ? 44.0 : 46.0)
        : (shortLand
            ? 44.0
            : (layout.isSplitOrShort ? 48.0 : (layout.isUltraCompact ? 50.0 : 56.0)));
    final isDark = t.brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final flowHairline = flowInk.withValues(alpha: isDark ? 0.14 : 0.12);
    return WithSelection(
      allTracks: () => _visibleTracks,
      builder: (context, sel) {
        _sel = sel;
        final topPad = shortLand ? 6.0 : (layout.isSplitOrShort ? 8.0 : 12.0);
        final bottomPad = sel.active ? 88.0 : 24.0;
        final headerSliver = SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, (flow ? statusTop : 0.0) + topPad, hPad, 0),
          sliver: SliverList.list(children: [
            Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  tr('Поиск'),
                  maxLines: 1,
                  style: shortLand
                      ? t.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)
                      : t.textTheme.headlineLarge?.copyWith(
                          color: flow ? flowInk : null,
                          fontWeight: FontWeight.w800,
                        ),
                ),
              ),
            ),
            SizedBox(height: shortLand ? 8 : 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: SearchBar(
                    controller: controller,
                    focusNode: _searchFocus,
                    constraints: BoxConstraints(minHeight: barMinH),
                    backgroundColor: flow ? WidgetStatePropertyAll(flowBg) : null,
                    elevation: flow ? const WidgetStatePropertyAll(0) : null,
                    surfaceTintColor: flow ? const WidgetStatePropertyAll(Colors.transparent) : null,
                    side: flow ? WidgetStatePropertyAll(BorderSide(color: flowHairline)) : null,
                    shape: flow
                        ? WidgetStatePropertyAll(
                            RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          )
                        : null,
                    hintText: shortLand
                        ? tr('Трек, артист, строчка песни или ссылка')
                        : tr('Трек, артист или ссылка'),
                    leading: Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: flow
                          ? PolyMinimalIcon(
                              PolyIconKind.search,
                              size: 18,
                              color: flowInk.withValues(alpha: 0.72),
                            )
                          : const Icon(Icons.search_rounded),
                    ),
                    trailing: [
                      if (controller.text.isNotEmpty)
                        IconButton(
                          style: layout.compactIconButtonStyle(size: 36),
                          onPressed: () {
                            sel.clear();
                            setState(() {
                              controller.clear();
                              hints = [];
                              _quickTracks = const [];
                              results = null;
                              _searchResultCount = null;
                            });
                          },
                          icon: const Icon(Icons.close_rounded),
                        ),
                    ],
                    textInputAction: TextInputAction.search,
                    onChanged: typed,
                    onSubmitted: run,
                  ),
                ),
                if (flow) ...[
                  const SizedBox(width: 8),
                  ClampedTextScale.chrome(
                    child: SearchSourceWheelPicker(
                      selectedId: source,
                      resultCount: results != null ? _searchResultCount : null,
                      compact: shortLand || layout.isFoldCover || layout.isUltraCompact,
                      inlineIconOnly: true,
                      enableCustomPreset: true,
                      customLabel: customSearchPreset.value.wheelLabel,
                      customTooltip: customSearchPreset.value.tooltipText,
                      onConfigureCustom: () => unawaited(_openCustomPresetSheet()),
                      onSelected: (id) {
                        final match = _sources.firstWhere(
                          (e) => e.$1 == id,
                          orElse: () => _sources.first,
                        );
                        _pickSource(match.$1, match.$3);
                      },
                    ),
                  ),
                ],
              ],
            ),
            if (hints.isNotEmpty || _quickTracks.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Material(
                  color: flow ? flowBg : t.colorScheme.surfaceContainer,
                  shape: flow
                      ? RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                          side: BorderSide(color: flowHairline),
                        )
                      : RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(22),
                        ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final h in hints)
                        InkWell(
                          onTap: () => run(h),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                            child: Row(
                              children: [
                                Container(
                                  width: 34,
                                  height: 34,
                                  decoration: BoxDecoration(
                                    color: t.colorScheme.onSurface.withValues(alpha: 0.08),
                                    shape: BoxShape.circle,
                                  ),
                                  alignment: Alignment.center,
                                  child: Icon(
                                    Icons.search_rounded,
                                    size: 18,
                                    color: t.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: () {
                                    final qTrim = controller.text.trim();
                                    final nH = h.toLowerCase().replaceAll('ё', 'е');
                                    final nQ = qTrim.toLowerCase().replaceAll('ё', 'е');
                                    if (nQ.isNotEmpty && nH.startsWith(nQ) && qTrim.length <= h.length) {
                                      return Text.rich(
                                        TextSpan(
                                          children: [
                                            TextSpan(
                                              text: h.substring(0, qTrim.length),
                                              style: TextStyle(
                                                fontSize: 14.5,
                                                fontWeight: FontWeight.w700,
                                                color: t.colorScheme.onSurface,
                                              ),
                                            ),
                                            TextSpan(
                                              text: h.substring(qTrim.length),
                                              style: TextStyle(
                                                fontSize: 14.5,
                                                fontWeight: FontWeight.w400,
                                                color: t.colorScheme.onSurfaceVariant,
                                              ),
                                            ),
                                          ],
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      );
                                    }
                                    return Text(
                                      h,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 14.5),
                                    );
                                  }(),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (_quickTracks.isNotEmpty) ...[
                        if (hints.isNotEmpty)
                          Divider(
                            height: 1,
                            indent: 14,
                            endIndent: 14,
                            color: t.colorScheme.outlineVariant.withValues(alpha: 0.25),
                          ),
                        for (final qt in _quickTracks)
                          InkWell(
                            onTap: () {
                              tick();
                              _dismissKeyboardAndFocus();
                              _searchFocus.unfocus();
                              setState(() {
                                hints = [];
                                _quickTracks = const [];
                              });
                              audio.playList([qt], 0);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              child: Row(
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: SizedBox.square(
                                      dimension: 44,
                                      child: (qt.artwork != null && qt.artwork!.isNotEmpty)
                                          ? artImage(qt.artwork!, size: 44)
                                          : ColoredBox(
                                              color: t.colorScheme.surfaceContainerHighest,
                                              child: Icon(
                                                Icons.music_note_rounded,
                                                size: 20,
                                                color: t.colorScheme.onSurfaceVariant,
                                              ),
                                            ),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          qt.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 14.5,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 1),
                                        Text(
                                          qt.artist.trim().isNotEmpty
                                              ? '${tr('Трек')} • ${qt.artist}'
                                              : tr('Трек'),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            color: t.colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    onPressed: () => _toggleQuickLike(qt),
                                    icon: Icon(
                                      _quickLikedKeys.contains('${qt.source}:${qt.id}')
                                          ? Icons.check_circle_rounded
                                          : Icons.add_circle_outline_rounded,
                                      size: 22,
                                      color: _quickLikedKeys.contains('${qt.source}:${qt.id}')
                                          ? const Color(0xFF1ED760)
                                          : t.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
            SizedBox(height: shortLand ? 12 : 16),
            if (results != null && !flow) _sourceRow(t, layout),
          ]),
        );

        final scrollView = CustomScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
          slivers: [
            headerSliver,
            if (results == null)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!shortLand) const FriendsNowRow(),
                      FutureBuilder<List<(Track, DateTime)>>(
                        future: _recentHistory,
                        builder: (context, snap) {
                          final recentTracks = [
                            for (final (trk, _) in (snap.data ?? const <(Track, DateTime)>[]).take(8)) trk,
                          ];
                          _visibleTracks = recentTracks;
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tr('Недавние'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                              ),
                              const SizedBox(height: 8),
                              if (recentTracks.isNotEmpty) ...[
                                TrackGroup(tracks: recentTracks, selection: sel),
                                if (!shortLand) ...[
                                  const SizedBox(height: 18),
                                  _buildRecentQueries(t, layout),
                                ],
                              ] else
                                _buildRecentQueries(t, layout),
                            ],
                          );
                        },
                      ),
                    ],
                  ),
                ),
              )
            else
              FutureBuilder<List<Track>>(
                future: results,
                builder: (context, snap) {
                  if (snap.connectionState != ConnectionState.done) {
                    return const SliverToBoxAdapter(
                      child: Padding(padding: EdgeInsets.all(32), child: Center(child: PolyLiquidLoader())),
                    );
                  }
                  if (snap.hasError) {
                    return SliverPadding(
                      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                      sliver: SliverToBoxAdapter(child: _Hint(friendlyError(snap.error!))),
                    );
                  }
                  final found = snap.data ?? const <Track>[];
                  _visibleTracks = found;
                  return SliverMainAxisGroup(
                    slivers: [
                      SliverPadding(
                        padding: EdgeInsets.symmetric(horizontal: hPad),
                        sliver: SliverToBoxAdapter(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              FutureBuilder<(Track, String)?>(
                                future: lyricHit,
                                builder: (context, hit) => AnimatedSize(
                                  duration: const Duration(milliseconds: 220),
                                  child: hit.data == null ? const SizedBox(width: double.infinity) : LyricHitCard(track: hit.data!.$1, line: hit.data!.$2, query: controller.text),
                                ),
                              ),
                              FutureBuilder<(Artist, String)?>(
                                future: artistHit,
                                builder: (context, hit) => AnimatedSize(
                                  duration: const Duration(milliseconds: 250),
                                  child: hit.data == null ? const SizedBox(width: double.infinity) : ArtistHit(artist: hit.data!.$1, source: hit.data!.$2),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                        sliver: TrackGroup(tracks: found, selection: sel, sliver: true),
                      ),
                    ],
                  );
                },
              ),
          ],
        );
        if (!flow) {
          return SafeArea(
            top: true,
            bottom: false,
            child: scrollView,
          );
        }
        return Material(
          color: flowBg,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: 148 + statusTop,
                child: IgnorePointer(
                  child: FlowSurfaceCanvas(
                    mode: FlowSurfaceMode.halftoneWave,
                    isLight: !isDark,
                    plasmaTarget: const FlowPlasmaTarget(
                      centerX: 0.86,
                      centerY: 0.30,
                      spread: 0.68,
                      intensity: 0.62,
                      paletteMix: 0.72,
                      safeLeftPx: 196.0,
                      minSafeLeft: 0.50,
                      maxSafeLeft: 0.68,
                    ),
                  ),
                ),
              ),
              scrollView,
            ],
          ),
        );
      },
    );
  }
}

/// «Любимое» on the home screen: a row of covers.
class FavoritesShelf extends StatefulWidget {
  const FavoritesShelf({super.key});

  @override
  State<FavoritesShelf> createState() => _FavoritesShelfState();
}

class _FavoritesShelfState extends State<FavoritesShelf> {
  late Future<List<Track>> _favsFuture = favorites().catchError((_) => <Track>[]);

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_reload);
  }

  @override
  void dispose() {
    favoritesVersion.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _favsFuture = favorites().catchError((_) => <Track>[]);
    });
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<Track>>(
        future: _favsFuture,
        builder: (context, snap) {
          final list = snap.data ?? const <Track>[];
          if (list.isEmpty) return const SizedBox.shrink();
          if (isFlowSurfacePreset()) {
            final isDark = Theme.of(context).brightness == Brightness.dark;
            final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
            final ink3 = ink.withValues(alpha: isDark ? 0.38 : 0.44);
            final shown = list.take(6).toList();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 22),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('Недавнее и любимое'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3,
                          color: ink,
                        ),
                      ),
                    ),
                    Text(
                      '${list.length} ${tr('ТРЕКОВ')}',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 1.15,
                        color: ink3,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TrackGroup(
                  tracks: shown,
                  onPlay: (i) => audio.playList(list, i),
                ),
              ],
            );
          }
          final layout = ScreenLayout.of(context);
          final artDim = layout.isFoldCover ? 116.0 : (layout.isUltraCompact ? 128.0 : (layout.isCompact ? 138.0 : 150.0));
          final textAllowance = MediaQuery.textScalerOf(context).scale(38.0) + 14.0;
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const SizedBox(height: 24),
            Text(tr('Любимое'), style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 10),
            SizedBox(
              height: artDim + textAllowance,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: list.length,
                separatorBuilder: (_, _) => const SizedBox(width: 12),
                itemBuilder: (context, i) => SizedBox(
                  width: artDim,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(24),
                    onTap: () => audio.playList(list, i),
                    onLongPress: () => showTrackMenu(context, list[i]),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      _Art(list[i].artwork, artDim, i.isOdd ? artDim / 2 : 24),
                      const SizedBox(height: 8),
                      Text(list[i].title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
                      Text(list[i].artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
                    ]),
                  ),
                ),
              ),
            ),
          ]);
        },
      );
}

/// A core error as a short line for people: the raw text carries request URLs
/// (with the SoundCloud client_id) and Rust wrapper names.
String friendlyError(Object e) {
  final m = '$e';
  final lower = m.toLowerCase();
  if (lower.contains('ничего не нашлось')) return tr('Ничего не нашлось');
  if (RegExp(r'\b429\b').hasMatch(lower) ||
      lower.contains('слишком много запросов')) {
    return tr('Spotify временно ограничил запросы — подожди минуту и попробуй снова');
  }
  if (lower.contains('геоблок') ||
      lower.contains('недоступен из вашей сети') ||
      RegExp(r'\b(403|451)\b').hasMatch(lower)) {
    return tr('Spotify недоступен из твоей сети — войди в аккаунт для поиска через сервер или включи VPN');
  }
  if (RegExp(r'error sending request|network|timed out|connect|dns|сеть|таймаут', caseSensitive: false).hasMatch(m)) {
    return tr('Нет связи с сервисом — проверь интернет и попробуй ещё раз');
  }
  return tr('Что-то пошло не так — попробуй ещё раз');
}

class _Hint extends StatelessWidget {
  const _Hint(this.text);
  final String text;
  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.all(24), child: Text(text, textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)));
}

// ───────────────────────────────────────── animated equalizer indicator for active track
class _NowPlayingBars extends StatefulWidget {
  const _NowPlayingBars();
  @override
  State<_NowPlayingBars> createState() => _NowPlayingBarsState();
}

class _NowPlayingBarsState extends State<_NowPlayingBars> {
  final ValueNotifier<double> _phase = ValueNotifier<double>(0.0);
  StreamSubscription<bool>? _sub;
  bool _playing = false;

  @override
  void initState() {
    super.initState();
    _playing = audio.playbackState.valueOrNull?.playing ?? audio.player.playing;
    _sub = audio.playbackState.map((s) => s.playing).distinct().listen((p) {
      if (!mounted) return;
      setState(() => _playing = p);
      _syncPulse();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  void _onPulse() {
    if (!mounted || !_playing) return;
    _phase.value = (_phase.value + AmbientPulse.instance.lastDtSec / 0.85) % 1.0;
  }

  void _syncPulse() {
    if (!mounted) return;
    final animOk = !AmbientPulse.isWidgetTest &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (_playing && animOk) {
      AmbientPulse.instance.subscribe(_onPulse, highRate: true);
    } else {
      AmbientPulse.instance.unsubscribe(_onPulse);
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    AmbientPulse.instance.unsubscribe(_onPulse);
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: CustomPaint(
          size: const Size(14.6, 16),
          painter: _NowPlayingBarsPainter(
            phase: _phase,
            playing: _playing,
          ),
        ),
      );
}

class _NowPlayingBarsPainter extends CustomPainter {
  _NowPlayingBarsPainter({required this.phase, required this.playing})
      : super(repaint: phase);

  final ValueNotifier<double> phase;
  final bool playing;

  static const double _barW = 3.2;
  static const double _gap = 2.5;
  static const _offsets = <double>[0.0, 2.1, 4.2];
  static const _idles = <double>[0.35, 0.65, 0.42];

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.white;
    final t = phase.value * 2 * math.pi;
    for (var i = 0; i < 3; i++) {
      final frac = playing
          ? (0.30 + 0.70 * (0.5 + 0.5 * math.sin(t + _offsets[i])))
          : _idles[i];
      final h = size.height * frac;
      final x = i * (_barW + _gap);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, size.height - h, _barW, h),
          const Radius.circular(2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _NowPlayingBarsPainter oldDelegate) =>
      oldDelegate.playing != playing || oldDelegate.phase != phase;
}

/// Returns a reordered copy of [tracks] moving the element at [from] to [to],
/// or `null` when either index is out of bounds or unchanged.
List<Track>? reorderTrackList(List<Track> tracks, int from, int to) {
  if (from < 0 || from >= tracks.length || to < 0 || to >= tracks.length || from == to) {
    return null;
  }
  final list = List<Track>.of(tracks);
  final moved = list.removeAt(from);
  list.insert(to, moved);
  return list;
}

/// Sliver wrapper around [SliverReorderableList] that cancels any in-flight
/// drag if its subtree's [TickerMode] is disabled (e.g., tab switch), ensuring
/// drag overlay entries can never freeze on screen.
class _SafeSliverReorderableTrackList extends StatefulWidget {
  const _SafeSliverReorderableTrackList({
    required this.itemCount,
    required this.itemExtent,
    required this.itemBuilder,
    required this.onReorderItem,
    required this.proxyDecorator,
    this.onReorderStart,
  });

  final int itemCount;
  final double itemExtent;
  final IndexedWidgetBuilder itemBuilder;
  final ReorderCallback onReorderItem;
  final ReorderItemProxyDecorator proxyDecorator;
  final void Function(int index)? onReorderStart;

  @override
  State<_SafeSliverReorderableTrackList> createState() =>
      _SafeSliverReorderableTrackListState();
}

class _SafeSliverReorderableTrackListState
    extends State<_SafeSliverReorderableTrackList> {
  final GlobalKey<SliverReorderableListState> _listKey =
      GlobalKey<SliverReorderableListState>();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) {
      _listKey.currentState?.cancelReorder();
    }
  }

  @override
  Widget build(BuildContext context) {
    return SliverReorderableList(
      key: _listKey,
      itemCount: widget.itemCount,
      itemExtent: widget.itemExtent,
      onReorderStart: widget.onReorderStart,
      onReorderItem: widget.onReorderItem,
      proxyDecorator: widget.proxyDecorator,
      itemBuilder: widget.itemBuilder,
    );
  }
}

// ───────────────────────────────────────── grouped track list (M3E list group)
class TrackGroup extends StatelessWidget {
  const TrackGroup({
    super.key,
    required this.tracks,
    this.onPlay,
    this.onRemove,
    this.removeLabel,
    this.selection,
    this.onReorder,
    this.sliver = false,
    this.itemWrapper,
    this.showOfflineBadge = false,
  });
  final List<Track> tracks;
  /// Multi-select: hold a track to pick it, then taps pick more.
  final TrackSelection? selection;
  /// Adds «remove» to the ⋮ menu (a playlist, favorites).
  final void Function(int index)? onRemove;
  final String? removeLabel;
  /// Instead of starting a new queue (e.g. jump inside the current one).
  final void Function(int index)? onPlay;
  /// Drag-to-reorder: called with the new list when the user drops a track.
  final void Function(List<Track>)? onReorder;
  /// A lazy SliverList for long lists (a 500-track playlist built every row at once
  /// and rebuilt them all on each track change); put it in a CustomScrollView.
  final bool sliver;
  /// Optional wrapper around each built row (e.g. desktop entrance cascade).
  final Widget Function(int index, Widget child)? itemWrapper;
  /// Shows inline monochrome offline downloaded / downloading indicator before artist.
  final bool showOfflineBadge;
  @override
  Widget build(BuildContext context) {
    final sel = selection;
    if (sel == null) return _build(context);
    return ListenableBuilder(listenable: sel, builder: (context, _) => _build(context));
  }

  Widget _build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    final sel = selection;
    final picking = sel?.active ?? false;
    final reorderable = onReorder != null && !picking;
    final useSliverReorder = sliver && reorderable && tracks.length > 1;
    final dragW = (layout.width - layout.horizontalPadding * 2).clamp(200.0, 680.0);
    Widget row(int i, MediaItem? cur) => Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: reorderable && !useSliverReorder
              ? DragTarget<int>(
                  onWillAcceptWithDetails: (d) =>
                      d.data >= 0 && d.data < tracks.length && d.data != i,
                  onAcceptWithDetails: (d) {
                    final next = reorderTrackList(tracks, d.data, i);
                    if (next == null) return;
                    try {
                      onReorder!(next);
                    } catch (_) {}
                  },
                  builder: (context, candidates, _) => Stack(
                    clipBehavior: Clip.none,
                    children: [
                      _tile(
                        context,
                        i,
                        cur,
                        picking,
                        s,
                        layout,
                        reorderIndex: i,
                        dragFeedbackWidth: dragW,
                        useSliverReorderHandle: false,
                      ),
                      if (candidates.isNotEmpty)
                        Positioned(
                          left: 12,
                          right: 12,
                          top: -2,
                          child: IgnorePointer(
                            child: Container(
                              height: 3,
                              decoration: BoxDecoration(
                                color: s.primary,
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                )
              : _tile(
                  context,
                  i,
                  cur,
                  picking,
                  s,
                  layout,
                  reorderIndex: useSliverReorder ? i : null,
                  useSliverReorderHandle: useSliverReorder,
                ),
        );
    Widget wrappedRow(int i, MediaItem? cur) {
      final built = row(i, cur);
      return itemWrapper != null ? itemWrapper!(i, built) : built;
    }

    PolyAudioHandler? handler;
    try {
      handler = audio;
    } catch (_) {
      handler = null;
    }

    final artDim = layout.isFoldCover ? 44.0 : (layout.isUltraCompact ? 48.0 : 52.0);
    final ts = MediaQuery.textScalerOf(context);
    final textColH = (ts.scale(15.0) + ts.scale(13.0)) * 1.42 + 4.0;
    final rowExtent = (math.max(artDim, textColH) + 19.0).ceilToDouble();
    final flowProxy = isFlowSurfacePreset();

    Widget buildList(MediaItem? cur) => useSliverReorder
        ? _SafeSliverReorderableTrackList(
            itemExtent: rowExtent,
            itemCount: tracks.length,
            onReorderStart: (_) => HapticFeedback.selectionClick(),
            onReorderItem: (oldIndex, newIndex) {
              final next = reorderTrackList(tracks, oldIndex, newIndex);
              if (next == null) return;
              try {
                onReorder!(next);
              } catch (_) {}
            },
            proxyDecorator: (child, _, animation) => AnimatedBuilder(
              animation: animation,
              builder: (context, child) {
                final t = Curves.easeOutCubic.transform(animation.value);
                return Material(
                  color: Colors.transparent,
                  elevation: 8 * t,
                  shadowColor: Colors.black.withValues(alpha: 0.32),
                  borderRadius: BorderRadius.circular(flowProxy ? 6 : 20),
                  clipBehavior: Clip.antiAlias,
                  child: child,
                );
              },
              child: child,
            ),
            itemBuilder: (context, i) => KeyedSubtree(
              key: ValueKey<String>(
                'tg_${tracks[i].source}_${tracks[i].id}_$i',
              ),
              child: wrappedRow(i, cur),
            ),
          )
        : (sliver
            ? SliverFixedExtentList.builder(
                itemExtent: rowExtent,
                itemCount: tracks.length,
                addAutomaticKeepAlives: false,
                addRepaintBoundaries: true,
                itemBuilder: (context, i) => wrappedRow(i, cur),
              )
            : Column(children: [for (var i = 0; i < tracks.length; i++) wrappedRow(i, cur)]));

    if (handler == null) {
      return buildList(null);
    }
    return StreamBuilder<MediaItem?>(
      stream: handler.mediaItem,
      initialData: handler.mediaItem.valueOrNull,
      builder: (context, cur) => buildList(cur.data),
    );
  }

  static String _fmtDur(double sec) {
    final total = sec.round();
    if (total <= 0) return '';
    return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
  }

  Widget _tile(
    BuildContext context,
    int i,
    MediaItem? cur,
    bool picking,
    ColorScheme s,
    ScreenLayout layout, {
    int? reorderIndex,
    double? dragFeedbackWidth,
    bool inDragFeedback = false,
    bool useSliverReorderHandle = false,
  }) {
    final t = tracks[i];
    final isCurrent = cur != null &&
        (cur.id == opaqueTrackMediaId(t) ||
            (t.url.isNotEmpty && cur.id == t.url));
    final isSelected = selection?.has(t) == true;
    final flow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final artDim = layout.isFoldCover ? 44.0 : (layout.isUltraCompact ? 48.0 : 52.0);
    final artRadius = flow ? 7.0 : 14.0;
    final trailingDim = layout.isUltraCompact ? 36.0 : 40.0;
    final showHandle = reorderIndex != null && !picking && !inDragFeedback && tracks.length > 1;
    final showDur = !picking && !showHandle && t.durationSec > 0 && !layout.isFoldCover;
    final radius = flow
        ? BorderRadius.circular(6)
        : (inDragFeedback
            ? BorderRadius.circular(20)
            : BorderRadius.vertical(
                top: Radius.circular(i == 0 ? 24 : 6),
                bottom: Radius.circular(i == tracks.length - 1 ? 24 : 6),
              ));
    final handleWidget = SizedBox(
      width: 32,
      height: 48,
      child: ColoredBox(
        color: Colors.transparent,
        child: Center(
          child: Icon(
            Icons.drag_handle_rounded,
            size: 20,
            color: s.onSurfaceVariant.withValues(alpha: 0.72),
          ),
        ),
      ),
    );
    final leadingArt = isSelected
        ? Stack(children: [
            _Art(t.artwork, artDim, artRadius),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: (flow ? flowInk : s.tertiary).withValues(alpha: .55),
                  borderRadius: BorderRadius.circular(artRadius),
                ),
                child: Icon(
                  Icons.check_rounded,
                  color: flow
                      ? (isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE))
                      : s.onTertiary,
                  size: artDim * 0.56,
                ),
              ),
            ),
          ])
        : isCurrent
            ? Stack(alignment: Alignment.center, children: [
                _Art(t.artwork, artDim, artRadius),
                Positioned.fill(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: .44),
                      borderRadius: BorderRadius.circular(artRadius),
                    ),
                  ),
                ),
                const _NowPlayingBars(),
              ])
            : _Art(t.artwork, artDim, artRadius);

    final innerTile = Material(
      color: flow
          ? (isSelected
              ? flowInk.withValues(alpha: isDark ? 0.10 : 0.08)
              : Colors.transparent)
          : (isSelected
              ? s.tertiaryContainer
              : isCurrent
                  ? s.secondaryContainer
                  : s.surfaceContainer),
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: radius,
        onTap: inDragFeedback
            ? null
            : () => picking
                ? selection!.toggle(t)
                : onPlay != null
                    ? onPlay!(i)
                    : audio.playList(tracks, i),
        onLongPress: (inDragFeedback || selection != null)
            ? null
            : () => _menu(context, i),
        child: Padding(
          padding: EdgeInsets.fromLTRB(layout.isFoldCover ? 8 : 10, 8, layout.isFoldCover ? 4 : 6, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              (picking && selection != null && !inDragFeedback)
                  ? GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onVerticalDragStart: (d) {
                        HapticFeedback.selectionClick();
                        selection!.beginDragSession(context, t, d.globalPosition);
                      },
                      onVerticalDragUpdate: (d) =>
                          selection!.updateDragSession(d.globalPosition),
                      onVerticalDragEnd: (_) => selection!.endDragSession(),
                      onVerticalDragCancel: () => selection!.endDragSession(),
                      child: leadingArt,
                    )
                  : leadingArt,
              SizedBox(width: layout.isUltraCompact ? 10 : 12),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w600,
                        fontSize: 14.8,
                        color: flow
                            ? flowInk
                            : (isCurrent ? s.primary : null),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        if (showOfflineBadge && !kIsWeb)
                          TrackDownloadBadge(
                            track: t,
                            color: flow
                                ? flowInk.withValues(alpha: 0.68)
                                : s.onSurface.withValues(alpha: 0.68),
                            progressColor: flow
                                ? flowInk.withValues(alpha: 0.78)
                                : s.onSurface.withValues(alpha: 0.78),
                            size: 13.5,
                            progressSize: 13.0,
                            rightGap: 5.0,
                          ),
                        Expanded(
                          child: Text(
                            [t.artist, sourceName(t.source)].where((x) => x.isNotEmpty).join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.8,
                              color: flow
                                  ? flowInk.withValues(alpha: isDark ? 0.56 : 0.58)
                                  : s.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (showDur) ...[
                const SizedBox(width: 6),
                ClampedTextScale.chrome(
                  child: Text(
                    _fmtDur(t.durationSec),
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      color: flow
                          ? flowInk.withValues(alpha: isDark ? 0.42 : 0.46)
                          : s.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
              if (showHandle)
                useSliverReorderHandle
                    ? ReorderableDragStartListener(
                        index: reorderIndex,
                        child: handleWidget,
                      )
                    : Draggable<int>(
                        data: reorderIndex,
                        axis: Axis.vertical,
                        affinity: Axis.vertical,
                        maxSimultaneousDrags: 1,
                        dragAnchorStrategy: (draggable, ctx, position) {
                          final box = ctx.findRenderObject() as RenderBox?;
                          final local = box != null
                              ? box.globalToLocal(position)
                              : Offset.zero;
                          final rightPad = layout.isFoldCover ? 4.0 : 6.0;
                          final fbW = dragFeedbackWidth ?? 320.0;
                          final handleLeftInRow =
                              (fbW - rightPad - trailingDim - 2.0 - 32.0)
                                  .clamp(0.0, fbW);
                          return Offset(handleLeftInRow + local.dx, local.dy);
                        },
                        onDragStarted: HapticFeedback.selectionClick,
                        childWhenDragging:
                            Opacity(opacity: 0.35, child: handleWidget),
                        feedback: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(20),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.28),
                                blurRadius: 18,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                          child: SizedBox(
                            width: dragFeedbackWidth ?? 320,
                            child: _tile(
                              context,
                              i,
                              cur,
                              false,
                              s,
                              layout,
                              inDragFeedback: true,
                            ),
                          ),
                        ),
                        child: handleWidget,
                      ),
              const SizedBox(width: 2),
              SizedBox.square(
                dimension: trailingDim,
                child: (picking && selection != null && !inDragFeedback)
                    ? GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onVerticalDragStart: (d) {
                          HapticFeedback.selectionClick();
                          selection!.beginDragSession(context, t, d.globalPosition);
                        },
                        onVerticalDragUpdate: (d) =>
                            selection!.updateDragSession(d.globalPosition),
                        onVerticalDragEnd: (_) => selection!.endDragSession(),
                        onVerticalDragCancel: () => selection!.endDragSession(),
                        child: Center(
                          child: Icon(
                            isSelected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                            color: flow ? flowInk : s.tertiary,
                          ),
                        ),
                      )
                    : Center(
                        child: picking
                            ? Icon(
                                isSelected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                                color: flow ? flowInk : s.tertiary,
                              )
                            : IconButton(
                                style: layout.compactIconButtonStyle(size: trailingDim),
                                icon: Icon(
                                  flow ? Icons.more_horiz_rounded : Icons.more_vert_rounded,
                                  color: flow ? flowInk.withValues(alpha: 0.58) : null,
                                ),
                                onPressed: inDragFeedback ? null : () => _menu(context, i),
                              ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
    final tileBody = flow
        ? FlowTrackRowHighlight(
            active: isCurrent && !isSelected,
            hovered: false,
            showBottomHairline: true,
            child: innerTile,
          )
        : innerTile;
    if (inDragFeedback || selection == null) return tileBody;
    return MetaData(
      metaData: TrackSelectionRowMeta(
        selection: selection!,
        track: t,
        orderedTracks: tracks,
      ),
      behavior: HitTestBehavior.translucent,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPressStart: (d) {
          HapticFeedback.selectionClick();
          selection!.beginDragSession(context, t, d.globalPosition);
        },
        onLongPressMoveUpdate: (d) =>
            selection!.updateDragSession(d.globalPosition),
        onLongPressEnd: (_) => selection!.endDragSession(),
        onLongPressCancel: () => selection!.endDragSession(),
        child: tileBody,
      ),
    );
  }
}

extension on TrackGroup {
  void _menu(BuildContext context, int i) =>
      showTrackMenu(context, tracks[i], onRemove: onRemove == null ? null : () => onRemove!(i), removeLabel: removeLabel);
}

class _Art extends StatelessWidget {
  const _Art(this.url, this.size, this.radius);
  final String? url;
  final double size, radius;
  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: SizedBox.square(
          dimension: size,
          child: url == null
              ? ColoredBox(color: Theme.of(context).colorScheme.primaryContainer, child: const Icon(Icons.music_note_rounded))
              : artImage(url!, size: size),
        ),
      );
}

/// Dual-layer cover art for [PlayerPage]: paints an already-cached thumbnail synchronously
/// on frame 0 (eliminating any blank flash on route open) while the high-resolution cover
/// fades in seamlessly over the top.
class _PlayerCoverArt extends StatelessWidget {
  const _PlayerCoverArt({required this.rawUrl, required this.radius});
  final String? rawUrl;
  final double radius;

  static ImageProvider _warmThumbProvider(String url) {
    final cache = PaintingBinding.instance.imageCache;
    for (final s in const <double>[240, 150, 52, 48, 44, 38]) {
      final p = artProvider(url, size: s);
      if (cache.containsKey(p)) return p;
    }
    return artProvider(url, size: 48);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final url = rawUrl;
    if (url == null || url.isEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: ColoredBox(
          color: cs.primaryContainer,
          child: const Center(child: Icon(Icons.music_note_rounded, size: 42)),
        ),
      );
    }
    final big = _bigCover(url) ?? url;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: ColoredBox(
        color: cs.surfaceContainerHigh,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Image(
              image: _warmThumbProvider(url),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
            artImage(big, size: double.infinity),
          ],
        ),
      ),
    );
  }
}

/// «Выделить все» in the top bar: appears when the user picks a track.
class SelectAllButton extends StatelessWidget {
  const SelectAllButton({super.key, required this.selection});
  final TrackSelection selection;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: selection,
        builder: (context, _) {
          if (!selection.active) return const SizedBox.shrink();
          final allOn = selection.allSelected;
          return IconButton(
            tooltip: allOn ? tr('Снять выделение') : tr('Выделить все'),
            icon: Icon(allOn ? Icons.deselect_rounded : Icons.select_all_rounded),
            onPressed: () {
              HapticFeedback.selectionClick();
              if (allOn) {
                selection.clear();
              } else {
                selection.selectAll();
              }
            },
          );
        },
      );
}

// ───────────────────────────────────────── mini player (pitch-black bottom dock)
class MiniPlayer extends StatefulWidget {
  const MiniPlayer({super.key, this.docked = false});
  final bool docked;
  @override
  State<MiniPlayer> createState() => _MiniPlayerState();
}

class _MiniPlayerState extends State<MiniPlayer> {
  double _dragX = 0.0;
  double _dragUpY = 0.0;

  @override
  Widget build(BuildContext context) {
    final layout = ScreenLayout.of(context);
    final compact = layout.isCompact || layout.isSplitOrShort;
    final ultra = layout.isFoldCover || layout.isSplitOrShort;
    final artDim = ultra ? 40.0 : (compact ? 44.0 : 48.0);
    final playDim = ultra ? 34.0 : (compact ? 36.0 : 38.0);
    final nextDim = ultra ? 32.0 : (compact ? 34.0 : 36.0);
    final hPad = layout.isFoldCover ? 10.0 : (ultra ? 12.0 : 16.0);
    final bottomInset = widget.docked ? MediaQuery.paddingOf(context).bottom : 0.0;
    return StreamBuilder<MediaItem?>(
      stream: audio.mediaItem,
      initialData: audio.mediaItem.valueOrNull,
      builder: (context, snap) {
        final m = snap.data;
        if (m == null) return const SizedBox.shrink();
        final flow = isFlowSurfacePreset();
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final dockBg = flow
            ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
            : _kPlayerDockBg;
        final dockInk = flow
            ? (isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012))
            : Colors.white;
        final dockMuted = dockInk.withValues(alpha: flow ? (isDark ? 0.56 : 0.58) : 0.54);
        final dockHairline = dockInk.withValues(alpha: isDark ? 0.13 : 0.11);
        final innerCard = Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: flow ? BorderRadius.circular(16) : BorderRadius.zero,
            onTap: () => openPlayer(context),
            // Long press: the same actions as ⋮ on a track (download, playlist, delete…).
            onLongPress: audio.current == null ? null : () => showTrackMenu(context, audio.current!),
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                flow ? 12 : hPad,
                flow ? (ultra ? 11 : 13) : (ultra ? 5 : 7),
                flow ? 12 : hPad,
                flow ? (ultra ? 9 : 10) : ((ultra ? 7 : 10) + bottomInset),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!flow)
                    // Signature centered pull-up grabber directly beneath curved app card
                    Container(
                      width: 30,
                      height: 3.5,
                      margin: EdgeInsets.only(bottom: ultra ? 6 : 8),
                      decoration: BoxDecoration(
                        color: dockInk.withValues(alpha: 0.24),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      AnimatedSwitcher(
                        duration: const Duration(milliseconds: 220),
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeInCubic,
                        child: KeyedSubtree(
                          key: ValueKey('a${m.id}'),
                          child: _Art(
                            m.artUri?.toString(),
                            flow ? (ultra ? 38.0 : 40.0) : artDim,
                            flow ? 7 : (ultra ? 9 : 11),
                          ),
                        ),
                      ),
                      SizedBox(width: ultra ? 9 : 12),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: AnimatedSwitcher(
                                    duration: const Duration(milliseconds: 220),
                                    layoutBuilder: (cur, prev) => Stack(
                                      alignment: Alignment.centerLeft,
                                      children: [...prev, ?cur],
                                    ),
                                    child: Column(
                                      key: ValueKey('t${m.id}'),
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Marquee(
                                          m.title,
                                          style: TextStyle(
                                            fontWeight: FontWeight.w700,
                                            fontSize: ultra ? 13.5 : 14.5,
                                            color: dockInk.withValues(alpha: 0.96),
                                          ),
                                        ),
                                        if ((m.artist ?? '').isNotEmpty)
                                          Text(
                                            m.artist ?? '',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: dockMuted,
                                              fontSize: ultra ? 11.5 : 12.2,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                SizedBox(width: ultra ? 6 : 10),
                                IconButton(
                                  style: IconButton.styleFrom(
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                    minimumSize: Size.square(nextDim),
                                    fixedSize: Size.square(nextDim),
                                    padding: EdgeInsets.zero,
                                    backgroundColor: flow
                                        ? Colors.transparent
                                        : Colors.white.withValues(alpha: 0.11),
                                    foregroundColor: dockInk.withValues(alpha: 0.90),
                                    side: flow ? BorderSide(color: dockHairline) : null,
                                    shape: const CircleBorder(),
                                  ),
                                  iconSize: ultra ? 18 : 20,
                                  onPressed: audio.skipToNext,
                                  icon: flow
                                      ? PolyMinimalIcon(
                                          PolyIconKind.next,
                                          size: ultra ? 15 : 16,
                                          color: dockInk,
                                        )
                                      : const Icon(Icons.skip_next_rounded),
                                ),
                                SizedBox(width: ultra ? 6 : 8),
                                _PlayPause(size: playDim, lightCircle: !flow, circleAlways: true),
                              ],
                            ),
                            if (!flow) ...[
                              SizedBox(height: ultra ? 3 : 5),
                              const _MiniProgress(),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );

        return ClampedTextScale.chrome(
          child: ColoredBox(
            color: dockBg,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: (d) {
                setState(() => _dragX = (_dragX + d.delta.dx).clamp(-120.0, 120.0));
              },
              onHorizontalDragCancel: () => setState(() => _dragX = 0),
              onHorizontalDragEnd: (d) {
                final v = d.primaryVelocity ?? 0;
                if (v <= -250 || _dragX <= -56) {
                  HapticFeedback.selectionClick();
                  audio.skipToNext();
                } else if (v >= 250 || _dragX >= 56) {
                  HapticFeedback.selectionClick();
                  audio.skipToPrevious();
                }
                setState(() => _dragX = 0);
              },
              onVerticalDragUpdate: (d) {
                if (d.delta.dy < 0 || _dragUpY < 0) {
                  _dragUpY = (_dragUpY + d.delta.dy).clamp(-90.0, 0.0);
                }
              },
              onVerticalDragCancel: () => _dragUpY = 0,
              onVerticalDragEnd: (d) {
                final v = d.primaryVelocity ?? 0;
                final shouldOpen = v <= -180 || _dragUpY <= -28;
                _dragUpY = 0;
                if (shouldOpen) {
                  HapticFeedback.selectionClick();
                  openPlayer(context);
                }
              },
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0, end: _dragX * 0.25),
                duration: Duration(milliseconds: _dragX == 0 ? 220 : 0),
                curve: Curves.easeOutCubic,
                builder: (context, dx, child) => Transform.translate(
                  offset: Offset(dx, 0),
                  child: child,
                ),
                child: flow
                    ? Padding(
                        padding: EdgeInsets.fromLTRB(14, 10, 14, 2 + bottomInset),
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: dockBg,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: dockHairline, width: 1),
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(15),
                                child: innerCard,
                              ),
                            ),
                            const _FlowMiniTopEdgeProgress(),
                          ],
                        ),
                      )
                    : innerCard,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Interactive progress bar riding along the top rim of the Flow Surface
/// MiniPlayer card. Tap or drag anywhere along the top bar to seek, and
/// automatically adapts to the selected [progressBarCompanion] style
/// (`Полоса`, `Волна`, `Машинка`, `Уточка`, `Nyan`, `Космос`).
class _FlowMiniTopEdgeProgress extends StatefulWidget {
  const _FlowMiniTopEdgeProgress();

  @override
  State<_FlowMiniTopEdgeProgress> createState() => _FlowMiniTopEdgeProgressState();
}

class _FlowMiniTopEdgeProgressState extends State<_FlowMiniTopEdgeProgress>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  final ValueNotifier<DesktopProgressFrame> _frame =
      ValueNotifier<DesktopProgressFrame>(const DesktopProgressFrame());
  final Stopwatch _animClock = Stopwatch();
  double? _drag;
  double? _lastDragFrac;
  double _lastFrac = 0.0;
  bool _reversed = false;
  bool _playing = false;
  StreamSubscription<bool>? _playSub;

  Duration get _total {
    final pDur = audio.player.duration;
    if (pDur != null && pDur > Duration.zero) return pDur;
    final mDur = audio.mediaItem.valueOrNull?.duration;
    if (mDur != null && mDur > Duration.zero) return mDur;
    final cur = audio.current;
    if (cur != null && cur.durationSec > 0) {
      return Duration(milliseconds: (cur.durationSec * 1000).round());
    }
    return Duration.zero;
  }

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..addListener(_onTick);
    _playing = audio.player.playing;
    _playSub = audio.player.playingStream.distinct().listen((p) {
      if (_playing != p) {
        _playing = p;
        _syncTicker();
        if (mounted) setState(() {});
      }
    });
    animQuality.addListener(_onStyleChanged);
    progressBarCompanion.addListener(_onStyleChanged);
    _syncTicker();
  }

  void _onStyleChanged() {
    _syncTicker();
    if (mounted) setState(() {});
  }

  void _pushFrame(double frac) {
    final active = (_playing || _drag != null) && animQuality.value != AnimationQuality.off;
    final tSec = _animClock.elapsedMicroseconds / 1e6;
    final en = sampleProgressAudioEnergy(playing: active, timeSec: tSec);
    _frame.value = DesktopProgressFrame(
      progress: frac,
      bass: en.bass,
      energy: en.energy,
      animTimeSec: tSec,
      reversing: _drag != null && _reversed,
    );
  }

  void _onTick() {
    if (progressBarCompanion.value == ProgressBarCompanion.none) return;
    _pushFrame(_lastFrac);
  }

  void _syncTicker() {
    final companion = progressBarCompanion.value;
    final needsMotion = companion != ProgressBarCompanion.none &&
        (_playing || _drag != null) &&
        animQuality.value != AnimationQuality.off;
    if (needsMotion) {
      if (!_animClock.isRunning) _animClock.start();
      if (!_ctrl.isAnimating) _ctrl.repeat();
    } else {
      if (_animClock.isRunning) _animClock.stop();
      if (_ctrl.isAnimating) _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _playSub?.cancel();
    animQuality.removeListener(_onStyleChanged);
    progressBarCompanion.removeListener(_onStyleChanged);
    _animClock.stop();
    _ctrl.dispose();
    _frame.dispose();
    super.dispose();
  }

  void _at(Offset local, double width) {
    if (_total == Duration.zero || width <= 0) return;
    final next = (local.dx / width).clamp(0.0, 1.0);
    final prev = _lastDragFrac;
    if (prev != null && (next - prev).abs() > 0.002) {
      _reversed = next < prev;
    }
    _lastDragFrac = next;
    setState(() => _drag = next);
    _syncTicker();
  }

  void _release() {
    final d = _drag;
    if (d == null) return;
    HapticFeedback.selectionClick();
    audio.seek(_total * d);
    setState(() {
      _drag = null;
      _lastDragFrac = null;
      _reversed = false;
    });
    _syncTicker();
  }

  void _cancel() {
    if (_drag == null) return;
    setState(() {
      _drag = null;
      _lastDragFrac = null;
      _reversed = false;
    });
    _syncTicker();
  }

  static String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final companion = progressBarCompanion.value;
    final isCustom = companion != ProgressBarCompanion.none;
    final isSprite = isCustom && companion != ProgressBarCompanion.waveform;
    final accentColor = isLight ? const Color(0xFF101012) : Colors.white.withValues(alpha: 0.92);
    final cur = audio.current;
    final trackSeed = cur != null ? Object.hash(cur.source, cur.id, cur.title) : 0;

    // Position the interactive hit strip directly over the top rim of the card;
    // sprite styles sit slightly above the border so car/duck/nyan/rocket ride on top.
    final topOffset = isSprite ? -18.0 : (isCustom ? -7.0 : -6.0);
    final stripHeight = isSprite ? 30.0 : (isCustom ? 22.0 : 20.0);
    final barTop = isSprite ? 19.0 : (isCustom ? 8.0 : 6.0);
    final hInset = isCustom ? 10.0 : 8.0;

    return Positioned(
      top: topOffset,
      left: hInset,
      right: hInset,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          return GestureDetector(
            key: const ValueKey('mini_player_scrubber'),
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _at(d.localPosition, w),
            onTapUp: (_) => _release(),
            onTapCancel: _cancel,
            onHorizontalDragStart: (d) => _at(d.localPosition, w),
            onHorizontalDragUpdate: (d) => _at(d.localPosition, w),
            onHorizontalDragEnd: (_) => _release(),
            onHorizontalDragCancel: _cancel,
            child: StreamBuilder<Duration>(
              stream: audio.player.positionStream,
              initialData: audio.player.position,
              builder: (context, snap) {
                final total = _total;
                final pos = snap.data ?? Duration.zero;
                final frac = _drag ??
                    (total.inMilliseconds > 0
                        ? (pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0)
                        : 0.0);
                _lastFrac = frac;
                final scrubbing = _drag != null;
                final playing = _playing && animQuality.value != AnimationQuality.off;
                if (isCustom) {
                  _pushFrame(frac);
                }
                final paintBar = RepaintBoundary(
                  child: CustomPaint(
                    painter: isCustom
                        ? DesktopTopProgressPainter(
                            barTop: barTop,
                            companion: companion,
                            accentColor: accentColor,
                            playing: playing,
                            frameListenable: _frame,
                            horizontalInset: 0.0,
                            isLight: isLight,
                            trackSeed: trackSeed,
                          )
                        : _FlowTopEdgeProgressPainter(
                            frac: frac,
                            isLight: isLight,
                            scrubbing: scrubbing,
                            barTop: barTop,
                          ),
                  ),
                );
                return SizedBox(
                  height: stripHeight,
                  width: double.infinity,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(child: paintBar),
                      if (scrubbing && total > Duration.zero)
                        Positioned(
                          bottom: stripHeight + 2,
                          left: (w * frac - 24)
                              .clamp(0.0, math.max(0.0, w - 48).toDouble()),
                          width: 48,
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            decoration: BoxDecoration(
                              color: isLight
                                  ? const Color(0xFF101012)
                                  : const Color(0xFFF6F6F8),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              _fmt(total * frac),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: isLight
                                    ? const Color(0xFFF4F3EE)
                                    : const Color(0xFF050506),
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          );
        },
      ),
    );
  }
}

class _FlowTopEdgeProgressPainter extends CustomPainter {
  const _FlowTopEdgeProgressPainter({
    required this.frac,
    required this.isLight,
    this.scrubbing = false,
    this.barTop = 0.0,
  });

  final double frac;
  final bool isLight;
  final bool scrubbing;
  final double barTop;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1) return;
    final p = frac.clamp(0.0, 1.0);
    final barH = scrubbing ? 3.6 : 2.2;
    final top = (barTop - (scrubbing ? 0.7 : 0.0)).clamp(0.0, size.height - barH);
    final railColor = (isLight ? const Color(0xFF101012) : Colors.white)
        .withValues(alpha: scrubbing ? 0.14 : 0.06);

    // 1. Unfilled top rim
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(0, top, size.width, barH),
        const Radius.circular(999),
      ),
      Paint()..color = railColor,
    );

    // 2. Played glowing top hairline
    final fillW = size.width * p;
    if (p <= 0.0008 && !scrubbing) return;
    final safeW = fillW.clamp(0.0, size.width);

    if (safeW >= 0.8) {
      final barRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, top, safeW, barH),
        const Radius.circular(999),
      );
      if (isLight) {
        canvas.drawRRect(barRect, Paint()..color = const Color(0xFF101012));
      } else {
        final shader = ui.Gradient.linear(
          Offset.zero,
          Offset(size.width, 0),
          kFlowSpectralColors,
          const [0.0, 0.22, 0.45, 0.66, 0.84, 1.0],
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(0, top, safeW, barH + 2.4),
            const Radius.circular(999),
          ),
          Paint()
            ..shader = shader
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4.5)
            ..color = Colors.white.withValues(alpha: 0.46),
        );
        canvas.drawRRect(barRect, Paint()..shader = shader);
      }
    }

    // 3. Playhead spark / tactile scrub knob
    final headX = safeW.clamp(3.0, size.width - 3.0);
    final cy = top + barH * 0.5;
    if (scrubbing) {
      final knobColor = isLight ? const Color(0xFF101012) : Colors.white;
      canvas.drawCircle(
        Offset(headX, cy),
        5.0,
        Paint()
          ..color = knobColor.withValues(alpha: 0.28)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.0),
      );
      canvas.drawCircle(Offset(headX, cy), 4.2, Paint()..color = knobColor);
    } else if (safeW >= 0.8) {
      if (isLight) {
        canvas.drawCircle(
          Offset(headX, cy),
          2.0,
          Paint()..color = const Color(0xFF101012),
        );
      } else {
        final headRect = RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(headX, cy), width: 6.0, height: 3.4),
          const Radius.circular(999),
        );
        canvas.drawRRect(
          headRect,
          Paint()
            ..color = Colors.white.withValues(alpha: 0.60)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.2),
        );
        canvas.drawRRect(headRect, Paint()..color = Colors.white);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _FlowTopEdgeProgressPainter oldDelegate) =>
      (oldDelegate.frac - frac).abs() > 0.0004 ||
      oldDelegate.isLight != isLight ||
      oldDelegate.scrubbing != scrubbing ||
      oldDelegate.barTop != barTop;
}

/// Sleek horizontal progress line with a crisp vertical playhead tick inside
/// the MiniPlayer dock (non-Flow themes). Tap or drag anywhere on it to seek,
/// and honors [progressBarCompanion] custom styles live.
class _MiniProgress extends StatefulWidget {
  const _MiniProgress();
  @override
  State<_MiniProgress> createState() => _MiniProgressState();
}

class _MiniProgressState extends State<_MiniProgress>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  final ValueNotifier<DesktopProgressFrame> _frame =
      ValueNotifier<DesktopProgressFrame>(const DesktopProgressFrame());
  final Stopwatch _animClock = Stopwatch();
  double? _drag; // 0..1 while the finger is on the line
  double? _lastDragFrac;
  double _lastFrac = 0.0;
  bool _reversed = false;
  bool _playing = false;
  StreamSubscription<bool>? _playSub;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..addListener(_onTick);
    _playing = audio.player.playing;
    _playSub = audio.player.playingStream.distinct().listen((p) {
      if (_playing != p) {
        _playing = p;
        _syncTicker();
        if (mounted) setState(() {});
      }
    });
    animQuality.addListener(_onStyleChanged);
    progressBarCompanion.addListener(_onStyleChanged);
    _syncTicker();
  }

  void _onStyleChanged() {
    _syncTicker();
    if (mounted) setState(() {});
  }

  void _pushFrame(double frac) {
    final active = (_playing || _drag != null) && animQuality.value != AnimationQuality.off;
    final tSec = _animClock.elapsedMicroseconds / 1e6;
    final en = sampleProgressAudioEnergy(playing: active, timeSec: tSec);
    _frame.value = DesktopProgressFrame(
      progress: frac,
      bass: en.bass,
      energy: en.energy,
      animTimeSec: tSec,
      reversing: _drag != null && _reversed,
    );
  }

  void _onTick() {
    if (progressBarCompanion.value == ProgressBarCompanion.none) return;
    _pushFrame(_lastFrac);
  }

  void _syncTicker() {
    final companion = progressBarCompanion.value;
    final needsMotion = companion != ProgressBarCompanion.none &&
        (_playing || _drag != null) &&
        animQuality.value != AnimationQuality.off;
    if (needsMotion) {
      if (!_animClock.isRunning) _animClock.start();
      if (!_ctrl.isAnimating) _ctrl.repeat();
    } else {
      if (_animClock.isRunning) _animClock.stop();
      if (_ctrl.isAnimating) _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _playSub?.cancel();
    animQuality.removeListener(_onStyleChanged);
    progressBarCompanion.removeListener(_onStyleChanged);
    _animClock.stop();
    _ctrl.dispose();
    _frame.dispose();
    super.dispose();
  }

  Duration get _total {
    final pDur = audio.player.duration;
    if (pDur != null && pDur > Duration.zero) return pDur;
    final mDur = audio.mediaItem.valueOrNull?.duration;
    if (mDur != null && mDur > Duration.zero) return mDur;
    final cur = audio.current;
    if (cur != null && cur.durationSec > 0) {
      return Duration(milliseconds: (cur.durationSec * 1000).round());
    }
    return Duration.zero;
  }

  void _at(Offset local, double width) {
    if (_total == Duration.zero || width <= 0) return;
    final next = (local.dx / width).clamp(0.0, 1.0);
    final prev = _lastDragFrac;
    if (prev != null && (next - prev).abs() > 0.002) {
      _reversed = next < prev;
    }
    _lastDragFrac = next;
    setState(() => _drag = next);
    _syncTicker();
  }

  void _release() {
    final d = _drag;
    if (d == null) return;
    HapticFeedback.selectionClick();
    audio.seek(_total * d);
    setState(() {
      _drag = null;
      _lastDragFrac = null;
      _reversed = false;
    });
    _syncTicker();
  }

  void _cancel() {
    if (_drag == null) return;
    setState(() {
      _drag = null;
      _lastDragFrac = null;
      _reversed = false;
    });
    _syncTicker();
  }

  @override
  Widget build(BuildContext context) {
    final companion = progressBarCompanion.value;
    final isCustom = companion != ProgressBarCompanion.none;
    final isSprite = isCustom && companion != ProgressBarCompanion.waveform;
    final barHeight = isSprite ? 26.0 : (isCustom ? 18.0 : 14.0);
    final barTop = isSprite ? 19.0 : 9.0;
    final cur = audio.current;
    final trackSeed = cur != null ? Object.hash(cur.source, cur.id, cur.title) : 0;

    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      return GestureDetector(
        key: const ValueKey('mini_player_scrubber'),
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => _at(d.localPosition, w),
        onTapUp: (_) => _release(),
        onTapCancel: _cancel,
        onHorizontalDragStart: (d) => _at(d.localPosition, w),
        onHorizontalDragUpdate: (d) => _at(d.localPosition, w),
        onHorizontalDragEnd: (_) => _release(),
        onHorizontalDragCancel: _cancel,
        child: SizedBox(
          height: barHeight,
          child: StreamBuilder<Duration>(
            stream: audio.player.positionStream,
            initialData: audio.player.position,
            builder: (context, snap) {
              final total = _total;
              final pos = snap.data ?? Duration.zero;
              final v = _drag ?? (total.inMilliseconds > 0 ? (pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0) : 0.0);
              _lastFrac = v;
              if (isCustom) {
                final playing = _playing && animQuality.value != AnimationQuality.off;
                _pushFrame(v);
                return Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.centerLeft,
                  children: [
                    SizedBox(
                      width: w,
                      height: barHeight,
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: DesktopTopProgressPainter(
                            barTop: barTop,
                            companion: companion,
                            accentColor: Colors.white.withValues(alpha: 0.92),
                            playing: playing,
                            frameListenable: _frame,
                            horizontalInset: 0.0,
                            isLight: false,
                            trackSeed: trackSeed,
                          ),
                        ),
                      ),
                    ),
                    if (_drag != null && total > Duration.zero)
                      Positioned(
                        bottom: barHeight + 2,
                        left: (w * v - 24).clamp(0.0, math.max(0.0, w - 48).toDouble()),
                        width: 48,
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 1.5),
                          decoration: BoxDecoration(
                            color: const Color(0xFFE8EAEE),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _fmt(total * v),
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Color(0xFF0B0C0F),
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              }
              if (isFlowSurfacePreset()) {
                final isLight = Theme.of(context).brightness == Brightness.light;
                return Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.centerLeft,
                  children: [
                    SizedBox(
                      width: w,
                      height: 14,
                      child: CustomPaint(
                        painter: _FlowGlowingStripPainter(
                          frac: v,
                          isLight: isLight,
                          scrubbing: _drag != null,
                        ),
                      ),
                    ),
                    if (_drag != null)
                      Positioned(
                        bottom: 14,
                        left: (w * v - 24).clamp(0.0, (w - 48).clamp(0.0, double.infinity)),
                        width: 48,
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 1.5),
                          decoration: BoxDecoration(
                            color: isLight ? const Color(0xFF101012) : const Color(0xFFF6F6F8),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _fmt(total * v),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: isLight ? const Color(0xFFF4F3EE) : const Color(0xFF050506),
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              }
              final trackH = _drag == null ? 2.0 : 3.5;
              final tickH = _drag == null ? 9.0 : 12.0;
              final tickW = _drag == null ? 2.2 : 3.0;
              final tickLeft = (w * v - tickW / 2)
                  .clamp(0.0, math.max(0.0, w - tickW))
                  .toDouble();
              return Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.centerLeft,
                children: [
                  // Remaining track
                  Container(
                    height: trackH,
                    width: w,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  // Active elapsed track
                  Container(
                    height: trackH,
                    width: (w * v).clamp(0.0, w),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.90),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  // Crisp vertical playhead tick `|`
                  Positioned(
                    left: tickLeft,
                    child: Container(
                      width: tickW,
                      height: tickH,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.96),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                  if (_drag != null)
                    Positioned(
                      bottom: 14,
                      left: (w * v - 24).clamp(0.0, (w - 48).clamp(0.0, double.infinity)),
                      width: 48,
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 1.5),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE8EAEE),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          _fmt(total * v),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Color(0xFF0B0C0F),
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      );
    });
  }

  static String _fmt(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
}

class _PlayPause extends StatefulWidget {
  const _PlayPause({
    required this.size,
    this.lightCircle = false,
    this.circleAlways = false,
  });
  final double size;
  final bool lightCircle;
  final bool circleAlways;
  @override
  State<_PlayPause> createState() => _PlayPauseState();
}

class _PlayPauseState extends State<_PlayPause> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final lava = isLavaGlassPreset();
    final flow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = flow
        ? (isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012))
        : (widget.lightCircle
            ? const Color(0xFFE6E8ED)
            : (lava ? LavaGlassPalette.satinWhite : s.primary));
    final fgColor = flow
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE))
        : (widget.lightCircle
            ? const Color(0xFF0B0C0F)
            : (lava ? LavaGlassPalette.satinInk : s.onPrimary));
    final sz = widget.size;
    return StreamBuilder<PlaybackState>(
      stream: audio.playbackState,
      initialData: audio.playbackState.valueOrNull,
      builder: (context, snap) {
        final st = snap.data;
        final playing = st?.playing ?? false;
        final loading = st?.processingState == AudioProcessingState.loading || st?.processingState == AudioProcessingState.buffering;
        final radius = (widget.lightCircle || widget.circleAlways)
            ? sz / 2
            : (playing ? sz * 0.30 : sz / 2);
        return GestureDetector(
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          child: AnimatedScale(
            scale: _pressed ? 0.92 : 1.0,
            duration: const Duration(milliseconds: 130),
            curve: Curves.easeOutCubic,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              width: sz,
              height: sz,
              decoration: BoxDecoration(
                color: bgColor,
                borderRadius: BorderRadius.circular(radius),
                boxShadow: sz >= 70 && !flow
                    ? [
                        BoxShadow(
                          color: lava
                              ? Colors.black.withValues(alpha: 0.48)
                              : s.primary.withValues(alpha: playing ? .30 : .14),
                          blurRadius: playing ? 20 : 10,
                          offset: const Offset(0, 6),
                        ),
                      ]
                    : null,
              ),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(radius),
                  onTap: () {
                    tick();
                    playing ? audio.pause() : audio.play();
                  },
                  child: Center(
                    child: loading && !playing
                        ? SizedBox.square(
                            dimension: sz * .4,
                            child: PolyLiquidLoader(strokeWidth: 2.5, color: fgColor),
                          )
                        : AnimatedSwitcher(
                            duration: const Duration(milliseconds: 180),
                            switchInCurve: Curves.easeOutCubic,
                            switchOutCurve: Curves.easeInCubic,
                            transitionBuilder: (c, a) => FadeTransition(
                              opacity: a,
                              child: ScaleTransition(scale: Tween<double>(begin: 0.85, end: 1.0).animate(a), child: c),
                            ),
                            child: Icon(
                              playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              key: ValueKey(playing),
                              color: fgColor,
                              size: sz * .5,
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// ───────────────────────────────────────── full player (frosted top curtain)
class _BottomCurveRimPainter extends CustomPainter {
  const _BottomCurveRimPainter({required this.radius, required this.color});
  final double radius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final r = radius.clamp(0.0, math.min(size.width / 2, size.height)).toDouble();
    final path = Path()
      ..moveTo(0.4, size.height - r)
      ..arcToPoint(
        Offset(r, size.height - 0.4),
        radius: Radius.circular(r),
        clockwise: false,
      )
      ..lineTo(size.width - r, size.height - 0.4)
      ..arcToPoint(
        Offset(size.width - 0.4, size.height - r),
        radius: Radius.circular(r),
        clockwise: false,
      );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _BottomCurveRimPainter oldDelegate) =>
      oldDelegate.radius != radius || oldDelegate.color != color;
}

class _PlayerTopPeekCard extends StatefulWidget {
  const _PlayerTopPeekCard({
    required this.curtainHeight,
    required this.frostAmount,
    required this.openAmount,
    required this.dragAmount,
    required this.onTapDismiss,
  });

  final double curtainHeight;
  final double frostAmount;
  final double openAmount;
  final double dragAmount;
  final VoidCallback onTapDismiss;

  @override
  State<_PlayerTopPeekCard> createState() => _PlayerTopPeekCardState();
}

class _PlayerTopPeekCardState extends State<_PlayerTopPeekCard> {
  double _curtainDragY = 0.0;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final topPad = mq.padding.top;
    final frost = widget.frostAmount.clamp(0.0, 1.0);
    final hintOpacity = ((frost - 0.30) / 0.70).clamp(0.0, 1.0);
    final isLight = Theme.of(context).brightness == Brightness.light;
    final pillBlur = (14.0 * hintOpacity).clamp(0.0, 14.0);

    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      height: widget.curtainHeight,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: widget.onTapDismiss,
        onVerticalDragUpdate: (d) {
          if (d.delta.dy > 0) _curtainDragY += d.delta.dy;
        },
        onVerticalDragCancel: () => _curtainDragY = 0,
        onVerticalDragEnd: (d) {
          final v = d.primaryVelocity ?? 0;
          final dismiss = v > 220 || _curtainDragY > 36;
          _curtainDragY = 0;
          if (dismiss) widget.onTapDismiss();
        },
        child: Material(
          type: MaterialType.transparency,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Ultra-subtle top gradient scrim so the status bar stays crisp
              // while blending seamlessly into the dark/light player backdrop.
              if (frost > 0.005)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: topPad + _kCurtainExtraHeight + 8,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.0, 0.56, 1.0],
                          colors: isLight
                              ? [
                                  const Color(0xFFF2F2F5)
                                      .withValues(alpha: 0.72 * frost),
                                  const Color(0xFFF2F2F5)
                                      .withValues(alpha: 0.24 * frost),
                                  Colors.transparent,
                                ]
                              : [
                                  const Color(0xFF06070A)
                                      .withValues(alpha: 0.62 * frost),
                                  const Color(0xFF06070A)
                                      .withValues(alpha: 0.22 * frost),
                                  Colors.transparent,
                                ],
                        ),
                      ),
                    ),
                  ),
                ),
              // Compact dark smoked frosted pill sitting gracefully below the
              // status bar instead of a full-width opaque grey slab.
              if (hintOpacity > 0.01)
                Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: EdgeInsets.only(top: topPad + 6),
                    child: Opacity(
                      opacity: hintOpacity,
                      child: Transform.translate(
                        offset: Offset(0, -8.0 * (1.0 - hintOpacity)),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(
                                  alpha: isLight ? 0.08 : 0.26,
                                ),
                                blurRadius: 12,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: BackdropFilter(
                              filter: ImageFilter.blur(
                                sigmaX: pillBlur,
                                sigmaY: pillBlur,
                              ),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 13,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: isLight
                                      ? const Color(0xCCF7F7FA)
                                      : const Color(0xB80E1015),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: isLight
                                        ? Colors.black.withValues(alpha: 0.09)
                                        : Colors.white.withValues(alpha: 0.10),
                                    width: 0.85,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      size: 16,
                                      color: isLight
                                          ? Colors.black.withValues(alpha: 0.66)
                                          : Colors.white.withValues(alpha: 0.78),
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      tr('Свайп вниз, чтобы скрыть'),
                                      style: TextStyle(
                                        fontFamily: 'Onest',
                                        fontFamilyFallback: polyFontFallback,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w500,
                                        letterSpacing: 0.1,
                                        height: 1.15,
                                        decoration: TextDecoration.none,
                                        decorationColor: Colors.transparent,
                                        color: isLight
                                            ? Colors.black
                                                .withValues(alpha: 0.68)
                                            : Colors.white
                                                .withValues(alpha: 0.78),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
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
    );
  }
}

class _PlayerAdaptiveBackdrop extends StatelessWidget {
  const _PlayerAdaptiveBackdrop({
    required this.artUrl,
    required this.coverGlow,
    required this.gradient,
    required this.surface,
  });

  final String? artUrl;
  final Color? coverGlow;
  final AppGradient gradient;
  final Color surface;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final hasTrackArt = _canLoadBackdropArtUrl(artUrl);
    final inTest = WidgetsBinding.instance.runtimeType.toString().contains('Test');
    if (!hasTrackArt) {
      return Stack(
        key: const ValueKey('player_adaptive_backdrop_fallback'),
        fit: StackFit.expand,
        children: [
          GradientBackdrop(override: gradient, child: const SizedBox.expand()),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.transparent,
                  surface.withValues(alpha: .36),
                  surface,
                ],
                stops: const [0.0, 0.56, 0.96],
              ),
            ),
          ),
        ],
      );
    }

    final targetGlow = coverGlow ?? gradient.color ?? gradient.accent ?? s.primary;
    return RepaintBoundary(
      child: Stack(
        key: const ValueKey('player_adaptive_backdrop'),
        fit: StackFit.expand,
        children: [
          if (!inTest)
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 300),
              child: SizedBox.expand(
                key: ValueKey('pbg:$artUrl'),
                child: SoftBlurredCover(
                  url: artUrl!,
                  blurSigma: 18,
                  opacity: 0.52,
                ),
              ),
            ),
        TweenAnimationBuilder<Color?>(
          tween: ColorTween(begin: targetGlow, end: targetGlow),
          duration: const Duration(milliseconds: 420),
          curve: Curves.easeOutCubic,
          builder: (context, color, _) {
            final glow = color ?? targetGlow;
            return Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0.0, -0.42),
                      radius: 1.32,
                      colors: [
                        glow.withValues(alpha: .46),
                        glow.withValues(alpha: .16),
                        glow.withValues(alpha: 0.0),
                      ],
                      stops: const [0.0, 0.50, 1.0],
                    ),
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0.76, -0.58),
                      radius: 1.12,
                      colors: [
                        glow.withValues(alpha: .22),
                        glow.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                surface.withValues(alpha: .10),
                surface.withValues(alpha: .46),
                surface,
              ],
              stops: const [0.0, 0.50, 0.94],
            ),
          ),
        ),
      ],
      ),
    );
  }
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    this.dragProgress,
    this.dragOffset,
    this.initialTab = 0,
  });
  final ValueNotifier<double>? dragProgress;
  final ValueNotifier<double>? dragOffset;
  final int initialTab;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with SingleTickerProviderStateMixin {
  final _scrollCtrl = ScrollController();
  final GlobalKey _tabsSectionKey = GlobalKey();
  late final ValueNotifier<int> _tabIndex =
      ValueNotifier<int>(widget.initialTab.clamp(0, 2));
  final ValueNotifier<WidgetBuilder?> _lyricsCornerSlot = ValueNotifier(null);
  late final AnimationController _snapCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
  );

  StreamSubscription<MediaItem?>? _mediaSub;
  String? _artKey;
  Color? _coverGlow;
  String? _artistAvatarKey;
  String? _artistAvatarUrl;

  double _dragY = 0.0;
  double _snapFrom = 0.0;
  double _lastVelocityY = 0.0;
  DateTime? _lastMoveTime;
  bool _dismissing = false;
  double _coverDragX = 0.0;

  @override
  void initState() {
    super.initState();
    _snapCtrl.addListener(() {
      if (!mounted) return;
      final next = _snapFrom * (1.0 - Curves.easeOutCubic.transform(_snapCtrl.value));
      setState(() => _dragY = next);
      widget.dragOffset?.value = next;
      widget.dragProgress?.value = (next / 320.0).clamp(0.0, 1.0);
    });
    appGradient.addListener(_onGradientChanged);
    artistAvatarVersion.addListener(_onArtistAvatarUpdated);
    _syncCoverGlow();
    _syncArtistAvatar();
    _mediaSub = audio.mediaItem.listen((_) {
      if (mounted) {
        _syncCoverGlow();
        _syncArtistAvatar();
      }
    });
  }

  @override
  void dispose() {
    appGradient.removeListener(_onGradientChanged);
    artistAvatarVersion.removeListener(_onArtistAvatarUpdated);
    _mediaSub?.cancel();
    _snapCtrl.dispose();
    _scrollCtrl.dispose();
    _tabIndex.dispose();
    _lyricsCornerSlot.dispose();
    super.dispose();
  }

  void _onArtistAvatarUpdated() {
    if (!mounted) return;
    final name = (audio.mediaItem.valueOrNull?.artist ?? audio.current?.artist ?? '').trim();
    if (name.isEmpty) return;
    final cached = peekCachedArtistAvatar(name);
    if (cached != null && cached != _artistAvatarUrl) {
      setState(() => _artistAvatarUrl = cached);
    }
  }

  void _syncArtistAvatar() {
    final cur = audio.current;
    final name = (audio.mediaItem.valueOrNull?.artist ?? cur?.artist ?? '').trim();
    final src = cur?.source;
    final seedId = cur?.id;
    final lookupKey = '$name|${src ?? ''}|${seedId ?? ''}';
    if (lookupKey == _artistAvatarKey) return;
    _artistAvatarKey = lookupKey;
    if (name.isEmpty) {
      if (_artistAvatarUrl != null && mounted) setState(() => _artistAvatarUrl = null);
      return;
    }
    final cached = peekCachedArtistAvatar(name);
    if (cached != null) {
      if (cached != _artistAvatarUrl && mounted) setState(() => _artistAvatarUrl = cached);
      return;
    }
    if (_artistAvatarUrl != null && mounted) setState(() => _artistAvatarUrl = null);
    final inTest = WidgetsBinding.instance.runtimeType.toString().contains('Test');
    if (inTest) return;
    lookupArtistAvatar(name, source: src, seedId: seedId).then((u) {
      if (!mounted || _artistAvatarKey != lookupKey) return;
      final clean = isPlaceholderArtistAvatarUrl(u) ? null : u;
      if (clean != _artistAvatarUrl) setState(() => _artistAvatarUrl = clean);
    }).catchError((_) {});
  }

  void _scrollToTabs() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _tabsSectionKey.currentContext;
      if (ctx != null && mounted) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.08,
          duration: const Duration(milliseconds: 340),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  void _onGradientChanged() {
    if (!mounted) return;
    if (appGradient.value.on) {
      _syncCoverGlow(force: true);
    }
    setState(() {});
  }

  void _syncCoverGlow({bool force = false}) {
    final url = audio.mediaItem.valueOrNull?.artUri?.toString() ?? audio.current?.artwork;
    if (!force && url == _artKey) return;
    _artKey = url;
    if (!appGradient.value.on || !_canLoadBackdropArtUrl(url)) {
      if (_coverGlow != null) setState(() => _coverGlow = null);
      return;
    }
    final cached = peekAmbientCoverGlow(url);
    if (cached != null) {
      if (_coverGlow != cached) setState(() => _coverGlow = cached);
      return;
    }
    if (_coverGlow != null) setState(() => _coverGlow = null);
    resolveAmbientCoverGlow(url!).then((vivid) {
      if (vivid != null && mounted && _artKey == url) {
        setState(() => _coverGlow = vivid);
      }
    });
  }

  void _updateDragY(double next) {
    final clamped = next.clamp(0.0, 900.0);
    if ((clamped - _dragY).abs() < 0.05) return;
    setState(() => _dragY = clamped);
    widget.dragOffset?.value = clamped;
    widget.dragProgress?.value = (clamped / 320.0).clamp(0.0, 1.0);
  }

  void _recordPointerMove(PointerMoveEvent e) {
    final now = DateTime.now();
    if (_lastMoveTime != null) {
      final dtMs = now.difference(_lastMoveTime!).inMicroseconds / 1000.0;
      if (dtMs > 1.0 && dtMs < 100.0) {
        _lastVelocityY = (e.delta.dy / dtMs) * 1000.0;
      }
    }
    _lastMoveTime = now;
  }

  void _finishSheetDrag(double velocity) {
    if (_dismissing || _dragY <= 0) return;
    if (_dragY > 125 || velocity > 650) {
      _dismissing = true;
      HapticFeedback.lightImpact();
      _dismissKeyboardAndFocus();
      Navigator.of(context).maybePop();
      return;
    }
    _snapFrom = _dragY;
    _snapCtrl.forward(from: 0.0);
  }

  bool _onScrollNotification(ScrollNotification n) {
    if (n.depth != 0 || n.metrics.axis != Axis.vertical || _dismissing) return false;
    if (n is OverscrollNotification && n.overscroll < 0 && n.dragDetails != null) {
      _snapCtrl.stop();
      final damping = 1.0 / (1.0 + _dragY / 520.0);
      _updateDragY(_dragY + (-n.overscroll) * 0.92 * damping);
    } else if (n is ScrollUpdateNotification && _dragY > 0 && n.dragDetails != null) {
      final delta = n.scrollDelta ?? 0.0;
      if (delta > 0) {
        _snapCtrl.stop();
        _updateDragY(_dragY - delta);
        if (_scrollCtrl.hasClients && _scrollCtrl.offset > 0) {
          _scrollCtrl.jumpTo(0);
        }
      }
    } else if (n is ScrollEndNotification && _dragY > 0) {
      final v = n.dragDetails?.primaryVelocity ?? _lastVelocityY;
      _finishSheetDrag(v);
      _lastVelocityY = 0.0;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final s = t.colorScheme;
    final layout = ScreenLayout.of(context);
    final screenH = math.max(1.0, MediaQuery.sizeOf(context).height);
    final solidSurface = s.surface.withValues(alpha: 1.0);
    final pulled = _dragY > 0.5;
    final isRecedingSheet =
        widget.dragOffset != null && !layout.isLandscape && screenH >= 640;
    final sheetScale = (!isRecedingSheet && pulled)
        ? (1.0 - (_dragY / screenH) * 0.12).clamp(0.93, 1.0)
        : 1.0;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Listener(
        onPointerMove: _recordPointerMove,
        onPointerUp: (_) {
          if (_dragY > 0 && !_snapCtrl.isAnimating) {
            _finishSheetDrag(_lastVelocityY);
            _lastVelocityY = 0.0;
          }
        },
        onPointerCancel: (_) {
          if (_dragY > 0 && !_snapCtrl.isAnimating) {
            _finishSheetDrag(0);
            _lastVelocityY = 0.0;
          }
        },
        child: Transform.translate(
          offset: Offset(0, isRecedingSheet ? 0.0 : _dragY),
          child: Transform.scale(
            scale: sheetScale,
            alignment: Alignment.topCenter,
            child: ValueListenableBuilder<AppGradient>(
                valueListenable: appGradient,
                builder: (context, grad, _) => StreamBuilder<MediaItem?>(
                  stream: audio.mediaItem,
                  initialData: audio.mediaItem.valueOrNull,
                  builder: (context, snap) {
                    final m = snap.data;
                    final activeArtUrl = m?.artUri?.toString() ?? audio.current?.artwork;
                    final flow = isFlowSurfacePreset();
                    final isDarkTheme = Theme.of(context).brightness == Brightness.dark;
                    final flowBg = isDarkTheme
                        ? const Color(0xFF000000)
                        : const Color(0xFFF4F3EE);
                    return ColoredBox(
                      key: const ValueKey('player_sheet_bg'),
                      color: flow
                          ? flowBg
                          : (isLavaGlassPreset()
                              ? LavaGlassPalette.obsidianVoid
                              : solidSurface),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (flow && !grad.on)
                            Positioned(
                              top: 0,
                              left: 0,
                              right: 0,
                              height: 240,
                              child: IgnorePointer(
                                child: FlowSurfaceCanvas(
                                  mode: FlowSurfaceMode.halftoneWave,
                                  isLight: !isDarkTheme,
                                  plasmaTarget: const FlowPlasmaTarget(
                                    centerX: 0.86,
                                    centerY: 0.34,
                                    spread: 0.72,
                                    intensity: 0.64,
                                    paletteMix: 0.25,
                                    safeLeftPx: 204.0,
                                    minSafeLeft: 0.50,
                                    maxSafeLeft: 0.68,
                                  ),
                                ),
                              ),
                            )
                          else if (isLavaGlassPreset())
                            const Positioned.fill(
                              child: LavaWaveShaderView(
                                mode: LavaWaveMode.mobilePlayerHalo,
                                grain: 0.048,
                              ),
                            )
                          else if (grad.on)
                            Positioned.fill(
                              child: IgnorePointer(
                                child: _PlayerAdaptiveBackdrop(
                                  artUrl: activeArtUrl,
                                  coverGlow: _coverGlow,
                                  gradient: grad,
                                  surface: flow ? flowBg : solidSurface,
                                ),
                              ),
                            ),
                          Padding(
                            padding: EdgeInsets.only(
                              top: isRecedingSheet
                                  ? (MediaQuery.paddingOf(context).top +
                                      _kCurtainExtraHeight)
                                  : 0.0,
                            ),
                            child: SafeArea(
                              top: !isRecedingSheet,
                              child: LayoutBuilder(
                        builder: (context, box) {
                          final w = box.maxWidth;
                          final h = box.maxHeight;
                          final twoPane = w >= 520 && (w > h * 1.15 || h < 560);
                          final shortH = h < 660;
                          final hPad = layout.playerHorizontalPadding;
                          final topBtnDim = layout.iconTapSize;
                          final topBtnStyle = layout.compactIconButtonStyle(size: topBtnDim);
                          final actionBtnDim = layout.iconTapSize;

                          final topBar = GestureDetector(
                            behavior: HitTestBehavior.translucent,
                            onVerticalDragStart: (_) => _snapCtrl.stop(),
                            onVerticalDragUpdate: (d) {
                              final damping = d.delta.dy > 0 ? 1.0 / (1.0 + _dragY / 520.0) : 1.0;
                              _updateDragY(_dragY + d.delta.dy * damping);
                            },
                            onVerticalDragEnd: (d) => _finishSheetDrag(d.primaryVelocity ?? _lastVelocityY),
                            onVerticalDragCancel: () => _finishSheetDrag(0),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (!twoPane) ...[
                                  const SizedBox(height: 4),
                                  Center(
                                    child: Container(
                                      width: 36,
                                      height: 4,
                                      decoration: BoxDecoration(
                                        color: s.onSurfaceVariant.withValues(alpha: .38),
                                        borderRadius: BorderRadius.circular(999),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                ],
                                ClampedTextScale.chrome(
                                  child: Row(children: [
                                    if (twoPane || !isRecedingSheet) ...[
                                      IconButton(
                                        style: topBtnStyle,
                                        tooltip: tr('Свернуть'),
                                        onPressed: () {
                                          _dismissKeyboardAndFocus();
                                          Navigator.maybePop(context);
                                        },
                                        icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 28),
                                      ),
                                      const SizedBox(width: 6),
                                    ],
                                    Expanded(
                                      child: Align(
                                        alignment: Alignment.centerRight,
                                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                                          ValueListenableBuilder<Map<String, dynamic>?>(
                                            valueListenable: Together.instance.room,
                                            builder: (context, room, _) => room == null
                                                ? IconButton(
                                                    style: topBtnStyle,
                                                    tooltip: tr('Слушать вместе'),
                                                    onPressed: () => showTogetherSheet(context),
                                                    icon: const Icon(Icons.groups_rounded),
                                                  )
                                                : ValueListenableBuilder<int>(
                                                    valueListenable: Together.instance.unreadChat,
                                                    builder: (context, unread, _) {
                                                      final membersCount = (room['members'] as List? ?? const []).length;
                                                      return IconButton.filledTonal(
                                                        style: topBtnStyle,
                                                        tooltip: tr('Слушать вместе'),
                                                        onPressed: () => showTogetherSheet(context),
                                                        icon: Badge(
                                                          backgroundColor: unread > 0 ? s.primary : null,
                                                          textColor: unread > 0 ? s.onPrimary : null,
                                                          label: Text(unread > 0 ? (unread > 99 ? '99+' : '$unread') : '$membersCount'),
                                                          child: const Icon(Icons.groups_rounded),
                                                        ),
                                                      );
                                                    },
                                                  ),
                                          ),
                                          if (audio.isWave)
                                            const Flexible(
                                              child: Padding(
                                                padding: EdgeInsets.symmetric(horizontal: 4),
                                                child: WaveStreakBadge(compact: true),
                                              ),
                                            ),
                                        ]),
                                      ),
                                    ),
                                  ]),
                                ),
                              ],
                            ),
                          );

                          Widget buildCover(double maxSide) {
                            final radius = (maxSide * 0.115).clamp(18.0, 40.0);
                            final artRawUrl = m?.artUri?.toString() ?? audio.current?.artwork;
                            return GestureDetector(
                              // Hold the cover: double speed while the finger stays down.
                              onLongPressStart: (_) {
                                tick();
                                audio.holdFast(true);
                              },
                              onLongPressEnd: (_) => audio.holdFast(false),
                              onLongPressCancel: () => audio.holdFast(false),
                              onVerticalDragStart: (_) => _snapCtrl.stop(),
                              onVerticalDragUpdate: (d) {
                                final damping = d.delta.dy > 0 ? 1.0 / (1.0 + _dragY / 520.0) : 1.0;
                                _updateDragY(_dragY + d.delta.dy * damping);
                              },
                              onVerticalDragEnd: (d) {
                                final v = d.primaryVelocity ?? _lastVelocityY;
                                if (_dragY <= 0 && v > 320) {
                                  Navigator.maybePop(context);
                                  return;
                                }
                                _finishSheetDrag(v);
                              },
                              onVerticalDragCancel: () => _finishSheetDrag(0),
                              onHorizontalDragUpdate: (d) {
                                setState(() => _coverDragX = (_coverDragX + d.delta.dx).clamp(-160.0, 160.0));
                              },
                              onHorizontalDragCancel: () => setState(() => _coverDragX = 0),
                              onHorizontalDragEnd: (d) {
                                final v = d.primaryVelocity ?? 0;
                                if (v < -280 || _coverDragX < -72) {
                                  tick();
                                  audio.skipToNext();
                                } else if (v > 280 || _coverDragX > 72) {
                                  tick();
                                  audio.skipToPrevious();
                                }
                                setState(() => _coverDragX = 0);
                              },
                              child: Center(
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(maxWidth: maxSide, maxHeight: maxSide),
                                  child: AspectRatio(
                                    aspectRatio: 1,
                                    child: StreamBuilder<PlaybackState>(
                                      stream: audio.playbackState,
                                      initialData: audio.playbackState.valueOrNull,
                                      builder: (context, pSnap) {
                                        final playing = pSnap.data?.playing ?? false;
                                        return TweenAnimationBuilder<double>(
                                          tween: Tween<double>(begin: 0, end: _coverDragX),
                                          duration: Duration(milliseconds: _coverDragX == 0 ? 220 : 0),
                                          curve: Curves.easeOutCubic,
                                          builder: (context, dx, child) => Transform.translate(
                                            offset: Offset(dx * 0.30, 0),
                                            child: child,
                                          ),
                                          child: AnimatedScale(
                                            scale: playing ? 1.0 : 0.95,
                                            duration: const Duration(milliseconds: 320),
                                            curve: Curves.easeOutCubic,
                                            child: AnimatedContainer(
                                              duration: const Duration(milliseconds: 320),
                                              curve: Curves.easeOutCubic,
                                              decoration: BoxDecoration(
                                                borderRadius: BorderRadius.circular(radius),
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: (grad.on ? (_coverGlow ?? grad.color ?? grad.accent ?? s.primary) : Colors.black).withValues(
                                                      alpha: playing ? (grad.on ? .30 : .42) : (grad.on ? .12 : .20),
                                                    ),
                                                    blurRadius: playing ? 34 : 14,
                                                    offset: Offset(0, playing ? 16 : 8),
                                                  ),
                                                ],
                                              ),
                                              child: Stack(fit: StackFit.expand, children: [
                                                AnimatedSwitcher(
                                                  duration: const Duration(milliseconds: 280),
                                                  switchInCurve: Curves.easeOutCubic,
                                                  switchOutCurve: Curves.easeInCubic,
                                                  transitionBuilder: (child, anim) => FadeTransition(
                                                    opacity: anim,
                                                    child: ScaleTransition(
                                                      scale: Tween<double>(begin: 0.96, end: 1.0).animate(anim),
                                                      child: child,
                                                    ),
                                                  ),
                                                  child: KeyedSubtree(
                                                    key: ValueKey(m?.id ?? audio.current?.id ?? 'empty'),
                                                    child: _PlayerCoverArt(rawUrl: artRawUrl, radius: radius),
                                                  ),
                                                ),
                                                // «2×» while the cover is held
                                                ValueListenableBuilder<bool>(
                                                  valueListenable: audio.fast,
                                                  builder: (context, on, _) => IgnorePointer(
                                                    child: AnimatedOpacity(
                                                      opacity: on ? 1 : 0,
                                                      duration: const Duration(milliseconds: 150),
                                                      child: Align(
                                                        alignment: Alignment.topCenter,
                                                        child: Container(
                                                          margin: const EdgeInsets.only(top: 12),
                                                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                                          decoration: BoxDecoration(color: Colors.black.withValues(alpha: .55), borderRadius: BorderRadius.circular(999)),
                                                          child: const Row(mainAxisSize: MainAxisSize.min, children: [
                                                            Icon(Icons.fast_forward_rounded, color: Colors.white, size: 18),
                                                            SizedBox(width: 4),
                                                            Text('2×', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
                                                          ]),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ]),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }

                          // Row 1 (Yandex Music style): Circular Artist Avatar + Title/Artist | Share + More
                          final isDark = Theme.of(context).brightness == Brightness.dark;
                          final avatarDim = layout.isUltraCompact ? 34.0 : 38.0;
                          final validArtistAva =
                              isPlaceholderArtistAvatarUrl(_artistAvatarUrl)
                                  ? null
                                  : _artistAvatarUrl;
                          final artistAvaUrl =
                              validArtistAva ?? m?.artUri?.toString() ?? audio.current?.artwork;
                          final titleRow = Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: audio.current == null ? null : () => openArtist(context, audio.current!),
                              child: ClipOval(
                                child: SizedBox.square(
                                  dimension: avatarDim,
                                  child: (artistAvaUrl != null &&
                                          artistAvaUrl.isNotEmpty &&
                                          _canLoadBackdropArtUrl(artistAvaUrl))
                                      ? artImage(artistAvaUrl, size: avatarDim)
                                      : ColoredBox(
                                          color: isDark
                                              ? Colors.white.withValues(alpha: 0.12)
                                              : s.surfaceContainerHighest,
                                          child: Icon(
                                            Icons.person_rounded,
                                            size: avatarDim * 0.54,
                                            color: s.onSurfaceVariant,
                                          ),
                                        ),
                                ),
                              ),
                            ),
                            SizedBox(width: layout.isUltraCompact ? 9 : 11),
                            Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: audio.current == null
                                      ? null
                                      : () => openAlbum(context, audio.current!),
                                  child: Marquee(
                                    m?.title ?? '',
                                    style: t.textTheme.titleLarge?.copyWith(
                                      fontWeight: FontWeight.w800,
                                      fontSize: layout.isUltraCompact ? 17.5 : (shortH ? 18.5 : 20),
                                      letterSpacing: -0.25,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 1),
                                GestureDetector(
                                  onTap: audio.current == null ? null : () => openArtist(context, audio.current!),
                                  child: Text(
                                    m?.artist ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: t.textTheme.bodyLarge?.copyWith(
                                      color: isDark
                                          ? Colors.white.withValues(alpha: 0.62)
                                          : s.onSurfaceVariant,
                                      fontWeight: FontWeight.w500,
                                      fontSize: layout.isUltraCompact ? 13.5 : 14.5,
                                    ),
                                  ),
                                ),
                              ]),
                            ),
                            const SizedBox(width: 4),
                            ClampedTextScale.chrome(
                              child: Row(mainAxisSize: MainAxisSize.min, children: [
                                IconButton(
                                  style: layout.compactIconButtonStyle(size: actionBtnDim - 4),
                                  tooltip: tr('Поделиться'),
                                  iconSize: 21,
                                  onPressed: audio.current == null
                                      ? null
                                      : () {
                                          tick();
                                          unawaited(shareTrack(audio.current!));
                                        },
                                  icon: Icon(
                                    Icons.ios_share_rounded,
                                    color: isDark
                                        ? Colors.white.withValues(alpha: 0.78)
                                        : s.onSurfaceVariant,
                                  ),
                                ),
                                if (audio.current != null)
                                  IconButton(
                                    style: layout.compactIconButtonStyle(size: actionBtnDim - 4),
                                    tooltip: tr('Ещё'),
                                    iconSize: 22,
                                    onPressed: () => showTrackMenu(context, audio.current!, extra: [
                                      (
                                        Icons.timer_outlined,
                                        _sleepTimerMenuLabel(),
                                        () async {
                                          await sleepTimerSheet(context);
                                          if (mounted) setState(() {});
                                        },
                                      ),
                                      (Icons.equalizer_rounded, tr('Эквалайзер'), () => equalizerSheet(context)),
                                    ]),
                                    icon: Icon(
                                      Icons.more_vert_rounded,
                                      color: isDark
                                          ? Colors.white.withValues(alpha: 0.78)
                                          : s.onSurfaceVariant,
                                    ),
                                  ),
                              ]),
                            ),
                          ]);

                          // Row 3 (Yandex Music style): Dislike | borderless Prev | Circle Play | borderless Next | Like
                          final transportRow = ClampedTextScale.chrome(
                            child: LayoutBuilder(
                              builder: (context, tc) {
                                final rowW = tc.maxWidth;
                                final veryShortH = h < 460;
                                final playSize = veryShortH
                                    ? (rowW * 0.16).clamp(44.0, 50.0)
                                    : (rowW * 0.205).clamp(54.0, shortH ? 64.0 : 72.0);
                                final skipDim = (rowW * 0.135).clamp(38.0, 50.0);
                                final skipIco = (skipDim * 0.68).clamp(26.0, 34.0);
                                final sideDim = (rowW * 0.12).clamp(34.0, 44.0);
                                final sideStyle = layout.compactIconButtonStyle(size: sideDim);
                                final skipStyle = IconButton.styleFrom(
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: Size.square(skipDim),
                                  fixedSize: Size.square(skipDim),
                                  padding: EdgeInsets.zero,
                                  foregroundColor: isDark ? Colors.white : s.onSurface,
                                );
                                return Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    IconButton(
                                      style: sideStyle,
                                      tooltip: tr('Не предлагать'),
                                      iconSize: (sideDim * 0.54).clamp(20.0, 24.0),
                                      onPressed: audio.current == null
                                          ? null
                                          : () async {
                                              final cur = audio.current;
                                              if (cur == null) return;
                                              await showDontRecommendSheet(
                                                context,
                                                cur,
                                                desktop: false,
                                              );
                                            },
                                      icon: Icon(
                                        Icons.heart_broken_outlined,
                                        color: isDark
                                            ? Colors.white.withValues(alpha: 0.68)
                                            : s.onSurfaceVariant,
                                      ),
                                    ),
                                    IconButton(
                                      style: skipStyle,
                                      iconSize: skipIco,
                                      onPressed: audio.skipToPrevious,
                                      icon: const Icon(Icons.skip_previous_rounded),
                                    ),
                                    _PlayPause(size: playSize, circleAlways: true),
                                    IconButton(
                                      style: skipStyle,
                                      iconSize: skipIco,
                                      onPressed: audio.skipToNext,
                                      icon: const Icon(Icons.skip_next_rounded),
                                    ),
                                    LikeButton(
                                      track: audio.current,
                                      iconSize: (sideDim * 0.56).clamp(21.0, 25.0),
                                      buttonSize: sideDim,
                                    ),
                                  ],
                                );
                              },
                            ),
                          );

                          // Row 4 (Yandex Music style): 3 signature translucent oval pill buttons
                          // [ Repeat ]   [ Lyrics (T≡) ]   [ Shuffle ]
                          Widget ymOvalPill({
                            required double width,
                            required double height,
                            required bool active,
                            required String tooltip,
                            required IconData icon,
                            required VoidCallback onTap,
                          }) {
                            final flow = isFlowSurfacePreset();
                            final flowInk = isDark
                                ? const Color(0xFFF6F6F8)
                                : const Color(0xFF101012);
                            final flowPaper = isDark
                                ? const Color(0xFF000000)
                                : const Color(0xFFF4F3EE);
                            final bg = flow
                                ? (active ? flowInk : flowPaper)
                                : (active
                                    ? (isDark
                                        ? Colors.white.withValues(alpha: 0.20)
                                        : s.primaryContainer)
                                    : (isDark
                                        ? Colors.white.withValues(alpha: 0.08)
                                        : s.surfaceContainerHighest.withValues(alpha: 0.72)));
                            final fg = flow
                                ? (active ? flowPaper : flowInk.withValues(alpha: 0.78))
                                : (active
                                    ? (isDark ? Colors.white : s.onPrimaryContainer)
                                    : (isDark
                                        ? Colors.white.withValues(alpha: 0.76)
                                        : s.onSurfaceVariant));
                            return Tooltip(
                              message: tooltip,
                              child: Material(
                                color: Colors.transparent,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(999),
                                  onTap: onTap,
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 200),
                                    curve: Curves.easeOutCubic,
                                    width: width,
                                    height: height,
                                    decoration: BoxDecoration(
                                      color: bg,
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: flow
                                            ? (active
                                                ? flowInk
                                                : flowInk.withValues(alpha: isDark ? 0.14 : 0.12))
                                            : (isDark
                                                ? Colors.white.withValues(alpha: active ? 0.16 : 0.06)
                                                : s.outlineVariant.withValues(alpha: 0.25)),
                                        width: flow ? 1.0 : 0.8,
                                      ),
                                    ),
                                    child: Center(
                                      child: Icon(icon, size: 21, color: fg),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }

                          final utilityPillsRow = ClampedTextScale.chrome(
                            child: LayoutBuilder(
                              builder: (context, uc) {
                                final pillW = (uc.maxWidth * 0.225).clamp(58.0, 82.0);
                                final pillH = h < 460 ? 32.0 : (shortH ? 38.0 : 42.0);
                                return Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Builder(
                                      builder: (context) {
                                        Stream<LoopMode>? loopStream;
                                        LoopMode initialLoop = LoopMode.off;
                                        try {
                                          loopStream = audio.player.loopModeStream;
                                          initialLoop = audio.player.loopMode;
                                        } catch (_) {}
                                        return StreamBuilder<LoopMode>(
                                          stream: loopStream,
                                          initialData: initialLoop,
                                          builder: (context, lSnap) {
                                            final mode = lSnap.data ?? LoopMode.off;
                                            final on = mode != LoopMode.off;
                                            return ymOvalPill(
                                              width: pillW,
                                              height: pillH,
                                              active: on,
                                              tooltip: mode == LoopMode.one
                                                  ? tr('Повтор трека')
                                                  : (mode == LoopMode.all
                                                      ? tr('Повтор очереди')
                                                      : tr('Повтор')),
                                              icon: mode == LoopMode.one
                                                  ? Icons.repeat_one_rounded
                                                  : Icons.repeat_rounded,
                                              onTap: () {
                                                tick();
                                                final next = switch (mode) {
                                                  LoopMode.off => LoopMode.all,
                                                  LoopMode.all => LoopMode.one,
                                                  LoopMode.one => LoopMode.off,
                                                };
                                                try {
                                                  unawaited(audio.player.setLoopMode(next));
                                                } catch (_) {}
                                              },
                                            );
                                          },
                                        );
                                      },
                                    ),
                                    ValueListenableBuilder<int>(
                                      valueListenable: _tabIndex,
                                      builder: (context, curTab, _) {
                                        final lyricsOn = curTab == 1;
                                        return ymOvalPill(
                                          width: pillW,
                                          height: pillH,
                                          active: lyricsOn,
                                          tooltip: tr('Текст'),
                                          icon: lyricsOn
                                              ? Icons.lyrics_rounded
                                              : Icons.lyrics_outlined,
                                          onTap: () {
                                            tick();
                                            if (lyricsOn) {
                                              _tabIndex.value = 0;
                                            } else {
                                              _tabIndex.value = 1;
                                              _scrollToTabs();
                                            }
                                          },
                                        );
                                      },
                                    ),
                                    ValueListenableBuilder<bool>(
                                      valueListenable: audio.shuffleOn,
                                      builder: (context, shufOn, _) => ymOvalPill(
                                        width: pillW,
                                        height: pillH,
                                        active: shufOn,
                                        tooltip: tr('Вперемешку'),
                                        icon: Icons.shuffle_rounded,
                                        onTap: () {
                                          tick();
                                          audio.toggleShuffle();
                                        },
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          );

                          final scrubber = SnippetScrubber(key: ValueKey('sn${audio.current?.url}'), track: audio.current);

                          // Side-by-side 2-pane player for landscape phones & wide short viewports.
                          if (twoPane) {
                            final leftPaneSide = math.min((w - hPad * 2) * 0.40, h - 58.0).clamp(112.0, 340.0);
                            return Padding(
                              padding: EdgeInsets.fromLTRB(hPad, 2, hPad, 8),
                              child: Column(
                                children: [
                                  topBar,
                                  const SizedBox(height: 6),
                                  Expanded(
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.center,
                                      children: [
                                        SizedBox(
                                          width: leftPaneSide,
                                          child: Center(child: buildCover(leftPaneSide)),
                                        ),
                                        const SizedBox(width: 20),
                                        Expanded(
                                          child: NotificationListener<ScrollNotification>(
                                            onNotification: _onScrollNotification,
                                            child: ListView(
                                              controller: _scrollCtrl,
                                              physics: const AlwaysScrollableScrollPhysics(parent: ClampingScrollPhysics()),
                                              padding: const EdgeInsets.only(bottom: 16),
                                              children: [
                                                titleRow,
                                                const SizedBox(height: 10),
                                                scrubber,
                                                const SizedBox(height: 10),
                                                transportRow,
                                                const SizedBox(height: 12),
                                                utilityPillsRow,
                                                const SizedBox(height: 16),
                                                KeyedSubtree(
                                                  key: _tabsSectionKey,
                                                  child: PlayerTabs(
                                                    initialTab: widget.initialTab,
                                                    tabController: _tabIndex,
                                                    dockStyle: true,
                                                    lyricsCornerSlot: _lyricsCornerSlot,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            );
                          }

                          // Single-column portrait & narrow split-screen layout.
                          final colMaxW = math.min(w, layout.readableMaxWidth);
                          final innerW = math.max(180.0, colMaxW - hPad * 2);
                          final veryShortH = h < 460;
                          final chromeReserve = veryShortH ? 300.0 : (h < 520 ? 312.0 : (h < 700 ? 356.0 : 384.0));
                          final heightBudget = (h - chromeReserve).clamp(veryShortH ? 64.0 : 116.0, 392.0);
                          final coverSide = math.min(innerW, heightBudget);
                          final vGap = veryShortH ? 4.0 : (h < 560 ? 8.0 : (shortH ? 12.0 : 14.0));

                          return Center(
                            child: ConstrainedBox(
                              constraints: BoxConstraints(maxWidth: layout.readableMaxWidth),
                              child: NotificationListener<ScrollNotification>(
                                onNotification: _onScrollNotification,
                                child: ListView(
                                  controller: _scrollCtrl,
                                  physics: const AlwaysScrollableScrollPhysics(parent: ClampingScrollPhysics()),
                                  padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 28),
                                  children: [
                                    topBar,
                                    SizedBox(height: veryShortH ? 4 : (h < 560 ? 6 : 10)),
                                    buildCover(coverSide),
                                    SizedBox(height: veryShortH ? 6 : (h < 560 ? 12 : (shortH ? 14 : 20))),
                                    titleRow,
                                    SizedBox(height: vGap),
                                    scrubber,
                                    SizedBox(height: vGap),
                                    transportRow,
                                    SizedBox(height: veryShortH ? 6 : (h < 560 ? 12 : 16)),
                                    utilityPillsRow,
                                    SizedBox(height: veryShortH ? 10 : (h < 560 ? 14 : 20)),
                                    KeyedSubtree(
                                      key: _tabsSectionKey,
                                      child: PlayerTabs(
                                        initialTab: widget.initialTab,
                                        tabController: _tabIndex,
                                        dockStyle: true,
                                        lyricsCornerSlot: _lyricsCornerSlot,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    ),
                    ValueListenableBuilder<WidgetBuilder?>(
                      valueListenable: _lyricsCornerSlot,
                      builder: (context, builder, _) {
                        if (builder == null) return const SizedBox.shrink();
                        return Positioned(
                          right: 14,
                          bottom: MediaQuery.paddingOf(context).bottom + 14,
                          child: builder(context),
                        );
                      },
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    ),
    ),
    );
  }
}

String _sleepTimerMenuLabel() {
  final base = tr('Таймер сна');
  final at = audio.sleepAt;
  if (at != null) {
    final h = at.hour.toString().padLeft(2, '0');
    final m = at.minute.toString().padLeft(2, '0');
    return '$base · ${tr('До {t}').replaceAll('{t}', '$h:$m')}';
  }
  final n = audio.sleepAfterTracks;
  if (n != null) return '$base · ${tr('Ещё {n} трек(а/ов)').replaceAll('{n}', '$n')}';
  return base;
}

// ───────────────────────────────────────── M3 Expressive wavy progress (draggable)
class WavyScrubber extends StatefulWidget {
  const WavyScrubber({super.key, this.hot, this.hotLabel, this.onHot});
  /// The hottest stretch (0..1 of the track), drawn flush on the line; tap its pill for [onHot].
  final (double, double)? hot;
  final String? hotLabel;
  final VoidCallback? onHot;
  @override
  State<WavyScrubber> createState() => _WavyScrubberState();
}

class _WavyScrubberState extends State<WavyScrubber> with SingleTickerProviderStateMixin {
  late final AnimationController phase = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));
  final ValueNotifier<DesktopProgressFrame> _companionFrame =
      ValueNotifier<DesktopProgressFrame>(const DesktopProgressFrame());
  final Stopwatch _animClock = Stopwatch();
  StreamSubscription<bool>? _playingSub;
  bool _playing = false;
  double? dragging;
  double? _lastDragX;
  bool _reversing = false;
  double _lastFrac = 0.0;

  @override
  void initState() {
    super.initState();
    _playing = audio.player.playing;
    phase.addListener(_onAnimTick);
    _syncWaveTicker();
    animQuality.addListener(_onAnimQualityChanged);
    progressBarCompanion.addListener(_onAnimQualityChanged);
    _playingSub = audio.player.playingStream.distinct().listen((p) {
      if (p == _playing) return;
      _playing = p;
      _syncWaveTicker();
      if (mounted) setState(() {});
    });
  }

  void _onAnimTick() {
    if (progressBarCompanion.value == ProgressBarCompanion.none) return;
    _pushCompanionFrame(_lastFrac);
  }

  void _pushCompanionFrame(double frac) {
    final active = _playing && animQuality.value != AnimationQuality.off;
    final tSec = _animClock.elapsedMicroseconds / 1e6;
    final en = sampleProgressAudioEnergy(
      playing: active,
      timeSec: tSec,
    );
    _companionFrame.value = DesktopProgressFrame(
      progress: frac,
      bass: en.bass,
      energy: en.energy,
      animTimeSec: tSec,
      reversing: dragging != null && _reversing,
    );
  }

  void _onAnimQualityChanged() {
    _syncWaveTicker();
    if (mounted) setState(() {});
  }

  void _syncWaveTicker() {
    final companion = progressBarCompanion.value;
    final needsCompanionMotion = companion != ProgressBarCompanion.none;
    final shouldAnimate = (_playing || (dragging != null && needsCompanionMotion)) &&
        animQuality.value != AnimationQuality.off;
    if (shouldAnimate) {
      if (!_animClock.isRunning) _animClock.start();
      if (!phase.isAnimating) phase.repeat();
    } else {
      if (_animClock.isRunning) _animClock.stop();
      if (phase.isAnimating) phase.stop();
    }
  }

  @override
  void dispose() {
    _playingSub?.cancel();
    phase.removeListener(_onAnimTick);
    animQuality.removeListener(_onAnimQualityChanged);
    progressBarCompanion.removeListener(_onAnimQualityChanged);
    _animClock.stop();
    _companionFrame.dispose();
    phase.dispose();
    super.dispose();
  }

  String fmt(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    const timeFeatures = [FontFeature.tabularFigures()];
    final activeTrack = isDark ? Colors.white.withValues(alpha: 0.92) : s.onSurface;
    final baseTrack = isDark
        ? Colors.white.withValues(alpha: 0.22)
        : s.onSurface.withValues(alpha: 0.18);
    final hotTrack = Color.lerp(s.primary, Colors.white, 0.22)!.withValues(alpha: 0.85);
    final companion = progressBarCompanion.value;
    final isCustomStyle = companion != ProgressBarCompanion.none;
    final isSpriteStyle =
        isCustomStyle && companion != ProgressBarCompanion.waveform;
    return StreamBuilder<Duration>(
      stream: audio.player.positionStream,
      initialData: audio.player.position,
      builder: (context, snap) {
        final pDur = audio.player.duration;
        final mDur = audio.mediaItem.valueOrNull?.duration;
        final cur = audio.current;
        final tDur = (cur != null && cur.durationSec > 0)
            ? Duration(milliseconds: (cur.durationSec * 1000).round())
            : null;
        final total = (pDur != null && pDur > Duration.zero)
            ? pDur
            : ((mDur != null && mDur > Duration.zero) ? mDur : (tDur ?? Duration.zero));
        final canSeek = total.inMilliseconds > 0;
        final pos = snap.data ?? Duration.zero;
        final frac = dragging ?? (canSeek ? pos.inMilliseconds / total.inMilliseconds : 0.0).clamp(0.0, 1.0);
        _lastFrac = frac;
        final playing = _playing && animQuality.value != AnimationQuality.off;
        final hot = widget.hot;
        if (isCustomStyle) {
          _pushCompanionFrame(frac);
        }
        final trackSeed =
            cur != null ? Object.hash(cur.source, cur.id, cur.title) : 0;
        final double barHeight = isSpriteStyle
            ? 38.0
            : (companion == ProgressBarCompanion.waveform ? 28.0 : 22.0);
        final double barTop = isSpriteStyle
            ? 28.0
            : (companion == ProgressBarCompanion.waveform ? 12.0 : 9.0);
        final double hInset = isSpriteStyle ? 6.0 : 0.0;
        return Column(children: [
          LayoutBuilder(builder: (context, c) {
            final w = math.max(1.0, c.maxWidth);
            final usableW = math.max(1.0, w - hInset * 2.0);
            void at(double x, {bool isStart = false}) {
              if (!canSeek) return;
              final nextFrac = ((x - hInset) / usableW).clamp(0.0, 1.0);
              final prevX = _lastDragX;
              _lastDragX = x;
              if (!isStart && prevX != null && (x - prevX).abs() > 0.5) {
                _reversing = x < prevX;
              } else if (isStart) {
                _reversing = false;
              }
              setState(() => dragging = nextFrac);
              _syncWaveTicker();
            }
            void endDrag({required bool commit}) {
              if (commit && dragging != null) {
                audio.seek(total * dragging!);
              }
              _lastDragX = null;
              _reversing = false;
              setState(() => dragging = null);
              _syncWaveTicker();
            }
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragStart: canSeek ? (d) => at(d.localPosition.dx, isStart: true) : null,
              onHorizontalDragUpdate: canSeek ? (d) => at(d.localPosition.dx) : null,
              onHorizontalDragEnd: canSeek ? (_) => endDrag(commit: true) : null,
              onHorizontalDragCancel: () => endDrag(commit: false),
              onTapUp: canSeek
                  ? (d) => audio.seek(total * ((d.localPosition.dx - hInset) / usableW).clamp(0.0, 1.0))
                  : null,
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: isSpriteStyle ? 4 : 8),
                child: SizedBox(
                  height: barHeight,
                  width: double.infinity,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: isCustomStyle
                          ? DesktopTopProgressPainter(
                              barTop: barTop,
                              companion: companion,
                              accentColor: activeTrack,
                              playing: playing,
                              frameListenable: _companionFrame,
                              horizontalInset: hInset,
                              hasSnippet: hot != null && hot.$2 > hot.$1,
                              snippetStart: hot?.$1 ?? 0.0,
                              snippetEnd: hot?.$2 ?? 0.0,
                              isLight: !isDark,
                              trackSeed: trackSeed,
                            )
                          : (isFlowSurfacePreset()
                              ? _FlowGlowingStripPainter(
                                  frac: frac,
                                  isLight: !isDark,
                                  scrubbing: dragging != null,
                                  hot: hot,
                                )
                              : _WavePainter(
                                  frac: frac,
                                  phaseListenable: phase,
                                  playing: playing,
                                  active: activeTrack,
                                  track: baseTrack,
                                  hotColor: hotTrack,
                                  hot: hot,
                                  scrubbing: dragging != null,
                                )),
                    ),
                  ),
                ),
              ),
            );
          }),
          const SizedBox(height: 1),
          ClampedTextScale.chrome(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 20),
              child: Row(children: [
                Text(
                  fmt(total * frac),
                  style: TextStyle(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.62)
                        : s.onSurfaceVariant.withValues(alpha: 0.78),
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    fontFeatures: timeFeatures,
                  ),
                ),
                const Spacer(),
                Text(
                  fmt(total),
                  style: TextStyle(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.62)
                        : s.onSurfaceVariant.withValues(alpha: 0.78),
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    fontFeatures: timeFeatures,
                  ),
                ),
              ]),
            ),
          ),
        ]);
      },
    );
  }
}

class _WavePainter extends CustomPainter {
  _WavePainter({
    required this.frac,
    required this.phaseListenable,
    required this.playing,
    required this.active,
    required this.track,
    required this.hotColor,
    this.hot,
    this.scrubbing = false,
  }) : super(repaint: phaseListenable);

  final double frac;
  final Animation<double> phaseListenable;
  final bool playing;
  final Color active, track, hotColor;
  final (double, double)? hot;
  final bool scrubbing;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2;
    final x = (size.width * frac).clamp(0.0, size.width).toDouble();
    final strokeW = scrubbing ? 3.4 : 2.5;
    final thumbR = scrubbing ? 6.8 : 5.2;

    // 1. Full background remaining track
    canvas.drawLine(
      Offset(0, cy),
      Offset(size.width, cy),
      Paint()
        ..color = track
        ..strokeWidth = strokeW
        ..strokeCap = StrokeCap.round,
    );

    // 2. Crisp straight elapsed track (Yandex Music style)
    if (x > 1.0) {
      canvas.drawLine(
        Offset(0, cy),
        Offset(x, cy),
        Paint()
          ..color = active
          ..strokeWidth = strokeW
          ..strokeCap = StrokeCap.round,
      );
    }

    // 3. Clean circular thumb dot
    final thumbX = x.clamp(thumbR, math.max(thumbR, size.width - thumbR)).toDouble();
    canvas.drawCircle(
      Offset(thumbX, cy),
      thumbR,
      Paint()..color = active,
    );
  }

  @override
  bool shouldRepaint(_WavePainter o) =>
      o.frac != frac ||
      o.playing != playing ||
      o.phaseListenable != phaseListenable ||
      o.hot != hot ||
      o.scrubbing != scrubbing ||
      o.active != active ||
      o.track != track ||
      o.hotColor != hotColor;
}

/// Flow Surface default glowing-strip progress bar painter matching Desktop:
/// - Dark theme (`#000000`): luminous spectral thermal strip (`kFlowSpectralColors`) +
///   soft glow + white horizontal capsule playhead.
/// - Light theme (`#F4F3EE`): pure matte BLACK (`#101012`) strip + subtle ink shadow +
///   black horizontal capsule playhead.
class _FlowGlowingStripPainter extends CustomPainter {
  const _FlowGlowingStripPainter({
    required this.frac,
    required this.isLight,
    this.scrubbing = false,
    this.hot,
  });

  final double frac;
  final bool isLight;
  final bool scrubbing;
  final (double, double)? hot;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 1) return;
    final p = frac.clamp(0.0, 1.0);
    final cy = size.height * 0.5;
    final trackH = scrubbing ? 4.4 : 3.0;
    final r = Radius.circular(trackH * 0.5);
    final top = cy - trackH * 0.5;
    final railBase = isLight ? const Color(0xFF101012) : Colors.white;
    final fillW = size.width * p;

    // 1. Unplayed rail
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(0, top, size.width, trackH), r),
      Paint()..color = railBase.withValues(alpha: isLight ? 0.14 : 0.13),
    );

    // Optional hot-snippet range highlight
    final h = hot;
    if (h != null && h.$2 > h.$1) {
      final sx = size.width * h.$1.clamp(0.0, 1.0);
      final ex = size.width * h.$2.clamp(0.0, 1.0);
      if (ex > sx + 1.0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(sx, top, ex - sx, trackH), r),
          Paint()..color = railBase.withValues(alpha: 0.24),
        );
      }
    }

    // 2. Played glowing strip
    if (p > 0.0005 && fillW > 0.5) {
      if (isLight) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(0, top + 0.6, fillW, trackH + 1.2),
            r,
          ),
          Paint()
            ..color = const Color(0xFF101012).withValues(alpha: scrubbing ? 0.22 : 0.14)
            ..maskFilter = MaskFilter.blur(BlurStyle.normal, scrubbing ? 4.5 : 3.0),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(0, top, fillW, trackH), r),
          Paint()..color = const Color(0xFF101012),
        );
      } else {
        final shader = ui.Gradient.linear(
          Offset(0, cy),
          Offset(size.width, cy),
          kFlowSpectralColors,
          const [0.0, 0.22, 0.45, 0.66, 0.84, 1.0],
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(0, top + 0.6, fillW, trackH + 1.8),
            r,
          ),
          Paint()
            ..shader = shader
            ..maskFilter = MaskFilter.blur(BlurStyle.normal, scrubbing ? 5.5 : 4.0)
            ..color = Colors.white.withValues(alpha: scrubbing ? 0.48 : 0.34),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(0, top, fillW, trackH), r),
          Paint()..shader = shader,
        );
      }

      // 3. Horizontal capsule playhead dot
      final capW = scrubbing ? 11.5 : 9.0;
      final capH = scrubbing ? 6.4 : 5.0;
      final capLeft = (fillW - capW * 0.5)
          .clamp(0.0, math.max(0.0, size.width - capW))
          .toDouble();
      final capRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(capLeft, cy - capH * 0.5, capW, capH),
        Radius.circular(capH * 0.5),
      );
      final headColor = isLight ? const Color(0xFF101012) : Colors.white;
      canvas.drawRRect(
        capRect,
        Paint()
          ..color = headColor.withValues(alpha: isLight ? 0.24 : 0.44)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, scrubbing ? 4.2 : 3.0),
      );
      canvas.drawRRect(capRect, Paint()..color = headColor);
    }
  }

  @override
  bool shouldRepaint(covariant _FlowGlowingStripPainter oldDelegate) =>
      (oldDelegate.frac - frac).abs() > 0.0004 ||
      oldDelegate.isLight != isLight ||
      oldDelegate.scrubbing != scrubbing ||
      oldDelegate.hot != hot;
}

class _KeepAlive extends StatefulWidget {
  const _KeepAlive(this.child);
  final Widget child;
  @override
  State<_KeepAlive> createState() => _KeepAliveState();
}

class _KeepAliveState extends State<_KeepAlive> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

String sourceName(String s) => switch (s) {
      'youtube' => 'YouTube',
      'bandcamp' => 'Bandcamp',
      'spotify' => 'Spotify',
      'local' => tr('на телефоне'),
      _ => 'SoundCloud',
    };

/// The player's full-width cover: the largest size the CDN offers (lists keep 800 px).
String? _bigCover(String? url) => url?.replaceFirst('=w800-h800-', '=w1200-h1200-');
