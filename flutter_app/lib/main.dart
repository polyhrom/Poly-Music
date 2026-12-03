import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:app_links/app_links.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture, TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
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
import 'auth_page.dart';
import 'blend.dart';
import 'color_pipette.dart' show appScreenBoundaryKey, screenPipetteArmed;
import 'confirm_dialog.dart';
import 'desktop/desktop_history_view.dart' show resetDesktopHistoryMemoryCache;
import 'desktop/desktop_home_view.dart' show resetDesktopHomeMemoryCache;
import 'desktop/desktop_library_view.dart' show resetDesktopLibraryMemoryCache;
import 'desktop/desktop_profile_view.dart' show resetDesktopProfileMemoryCache;
import 'desktop/desktop_shell.dart';
import 'desktop/desktop_week_view.dart' show resetDesktopWeekMemoryCache;
import 'desktop/poly_connect.dart';
import 'desktop/win_just_audio.dart';
import 'desktop/win_platform_service.dart';
import 'history.dart' show historyVersion, listenHistory;
import 'i18n.dart';
import 'import_page.dart';
import 'library_page.dart';
import 'lyric_hit.dart';
import 'maintenance.dart';
import 'marquee.dart';
import 'notifications.dart';
import 'offline_manager.dart';
import 'player_extras.dart';
import 'profile_page.dart';
import 'push.dart';
import 'responsive.dart';
import 'search_extras.dart' show FriendsNowRow, LyricHitCard;
import 'selection.dart';
import 'settings_page.dart';
import 'shared_playlist_page.dart';
import 'smart_wave.dart';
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
        playWaveCollection,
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
    RustLib.initMock(api: WebRustCore());
  } else {
    await timed('rust', RustLib.init());
  }
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux)) {
    registerWindowsJustAudio();
  }
  // Independent steps run side by side; only the library waits for its folder.
  await Future.wait([
    if (!kIsWeb) timed('proxy', start()),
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
  audio.fadeSec = int.tryParse(await getSetting(key: 'audio_fade') ?? '') ?? 0;
  await audio.loadAudioSettings();
  onResetUiMemoryCaches = _resetAllUiMemoryCaches;
  wireAccountSyncHooks();
  await timed('account', Api.instance.restore());
  if (Api.instance.signedIn) {
    final restoredId = Api.instance.account.value?.id ?? 0;
    if (restoredId > 0) {
      await ensureLocalAccountOwnership(restoredId);
    }
    await timed('restore_playback', audio.restoreLastPlayback());
  }
  await initWaveSettings();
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
    return {'source': t.source, 'id': t.id, 'title': t.title, 'artist': t.artist, 'artwork': art != null && art.startsWith('https://') ? art : null};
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
  WsClient.instance.start();
  var wasIn = Api.instance.signedIn;
  var prevAccountId = Api.instance.account.value?.id ?? 0;
  void run() => syncNow().catchError((_) {});
  void onLocalMutation() {
    if (!isApplyingRemote) scheduleSync();
  }

  Api.instance.account.addListener(() {
    final nowIn = Api.instance.signedIn;
    final curId = Api.instance.account.value?.id ?? 0;
    final switchedAccount =
        nowIn && wasIn && curId > 0 && prevAccountId > 0 && curId != prevAccountId;
    if ((nowIn && !wasIn) || switchedAccount) {
      run();
      refreshWaveState();
    }
    if (!nowIn && wasIn) {
      cancelScheduledSync();
      WsClient.instance.disconnect();
      if (Together.instance.active) {
        unawaited(Together.instance.leave());
      }
      _resetAllUiMemoryCaches();
      unawaited(audio.stop().catchError((_) {})); // signed out (or session revoked)
      unawaited(audio.clearLastPlayback().catchError((_) {}));
      waveBans.value = const [];
      waveStreak.value = const WaveStreakState();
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
    refreshWaveState();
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
          themeAccent,
          appGradient,
          animQuality,
        ]),
        builder: (context, _) {
          final lang = appLang.value;
          final accent = themeAccent.value;
          final grad = appGradient.value;
          final quality = animQuality.value;
          final base = accent == 'system' && wallpaperSeed != null
              ? wallpaperTheme(wallpaperSeed!)
              : polyTheme(resolveAccentColor(accent));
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
              Widget body = ClampedTextScale.app(
                child: _Fit(
                  child: _PipetteBoundaryHost(
                    child: GradientBackdrop(child: child!),
                  ),
                ),
              );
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

/// Silky-smooth full-screen player route: zero Hero flight jump, zero overshoot,
/// gentle 6% vertical glide + 3% scale-in + smooth fade with interactive scrim dimming.
Future<void> openPlayer(BuildContext context, {int initialTab = 0}) {
  final dragProgress = ValueNotifier<double>(0.0);
  return Navigator.of(context)
      .push<void>(
        PageRouteBuilder<void>(
          opaque: false,
          barrierDismissible: false,
          transitionDuration: const Duration(milliseconds: 420),
          reverseTransitionDuration: const Duration(milliseconds: 300),
          pageBuilder: (ctx, anim, secAnim) => PlayerPage(
            dragProgress: dragProgress,
            initialTab: initialTab,
          ),
          transitionsBuilder: (ctx, anim, secAnim, child) {
            final curved = CurvedAnimation(
              parent: anim,
              curve: const Cubic(0.16, 1.0, 0.3, 1.0),
              reverseCurve: Curves.easeInCubic,
            );
            final fade = CurvedAnimation(
              parent: anim,
              curve: const Interval(0.0, 0.78, curve: Curves.easeOutCubic),
              reverseCurve: Curves.easeInCubic,
            );
            return Stack(
              fit: StackFit.expand,
              children: [
                ValueListenableBuilder<double>(
                  valueListenable: dragProgress,
                  builder: (context, drag, _) => AnimatedBuilder(
                    animation: curved,
                    builder: (context, _) {
                      final alpha = (0.46 * curved.value * (1.0 - drag * 0.85)).clamp(0.0, 0.46);
                      return IgnorePointer(
                        child: ColoredBox(color: Colors.black.withValues(alpha: alpha)),
                      );
                    },
                  ),
                ),
                FadeTransition(
                  opacity: fade,
                  child: SlideTransition(
                    position: Tween<Offset>(begin: const Offset(0, 0.06), end: Offset.zero).animate(curved),
                    child: ScaleTransition(
                      scale: Tween<double>(begin: 0.97, end: 1.0).animate(curved),
                      child: child,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      )
      .whenComplete(() {
        WidgetsBinding.instance.addPostFrameCallback((_) => dragProgress.dispose());
      });
}

// ───────────────────────────────────────── shell: tabs + mini player + nav bar
class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> with SingleTickerProviderStateMixin {
  int tab = 0;
  late PageController pages = PageController();
  bool _wasCockpit = false;
  final List<GlobalKey> _tabKeys = List.generate(4, (_) => GlobalKey());
  static const _tabPages = <Widget>[
    HomePage(),
    SearchPage(),
    LibraryPage(),
    ProfilePage(),
  ];
  // A tap on the nav bar fades to the tab instead of scrolling through the ones between.
  late final _fade = AnimationController(vsync: this, duration: const Duration(milliseconds: 110), value: 1);

  // While the nav bar jumps the PageView, its own page reports (it can pass through
  // or settle on a neighbour while the pages lay out) must not override the tap.
  bool _jumping = false;

  Future<void> _go(int i) async {
    if (i == tab && !_jumping) return;
    tick();
    if (!pages.hasClients) {
      setState(() => tab = i);
      return;
    }
    setState(() => tab = i);
    _jumping = true;
    await _fade.reverse();
    if (!mounted) return;
    if (pages.hasClients) {
      pages.jumpToPage(i);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      if (pages.hasClients && (pages.page ?? i).round() != i) {
        pages.jumpToPage(i);
      }
    }
    _jumping = false;
    if (tab != i) setState(() => tab = i);
    await _fade.forward();
  }

  StreamSubscription<Uri>? _links;

  @override
  void initState() {
    super.initState();
    // Shared track links (https://music.polyhrome.online/t/<source>/<id>): at start
    // and while the app runs.
    final links = AppLinks();
    links.getInitialLink().then((u) => u == null ? null : _openLink(u)).catchError((_) => null);
    _links = links.uriLinkStream.listen(_openLink, onError: (_) {});
    // Friends, comments, likes, new versions: a tap opens what it is about.
    Together.instance.onClosed = () {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Комната закрыта'))));
    };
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
    _links?.cancel();
    pages.dispose();
    _fade.dispose();
    super.dispose();
  }

  Future<void> _openLink(Uri u) async {
    final seg = u.pathSegments;
    if (u.host != 'music.polyhrome.online') return;
    // Short link /s/<code>: ask the server which track it is, then open it like /t/.
    if (seg.length == 2 && seg[0] == 's') {
      try {
        final r = await Api.instance.resolveShort(seg[1]);
        final id = base64Url.encode(utf8.encode(r['id'] as String)).replaceAll('=', '');
        return await _openLink(Uri.https('music.polyhrome.online', '/t/${r['source']}/$id', {
          't': r['title'] as String? ?? '',
          'a': r['artist'] as String? ?? '',
          if (r['artwork'] != null) 'i': r['artwork'] as String,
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
    if (!const {'youtube', 'soundcloud', 'bandcamp'}.contains(source)) return;
    String id;
    try {
      id = utf8.decode(base64Url.decode(base64Url.normalize(seg[2])));
    } catch (_) {
      return;
    }
    final q = u.queryParameters;
    Track t;
    try {
      // The core rejects anything that isn't a real id of the three services.
      t = await trackFromLink(source: source, id: id, title: q['t'] ?? '', artist: q['a'] ?? '', artwork: q['i']);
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
      return Scaffold(
        body: Stack(
          fit: StackFit.expand,
          children: [
            const IgnorePointer(child: _CockpitAmbientBackdrop()),
            Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SafeArea(
                  right: false,
                  child: SizedBox(
                    width: dockWidth,
                    child: const _CockpitPlayerDock(),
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
                        child: SafeArea(
                          left: false,
                          right: false,
                          bottom: false,
                          child: Column(
                            children: [
                              const MaintenanceBanner(desktop: false),
                              Expanded(
                                child: IndexedStack(
                                  index: tab,
                                  children: [
                                    for (var i = 0; i < _tabPages.length; i++)
                                      TickerMode(
                                        enabled: tab == i,
                                        child: KeyedSubtree(
                                          key: _tabKeys[i],
                                          child: _KeepAlive(_tabPages[i]),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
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
      );
    }

    final layout = ScreenLayout.of(context);
    final navFontSize = layout.isFoldCover ? 10.0 : (layout.width < 360 ? 11.0 : 12.0);
    final navHeight = layout.isSplitOrShort ? 56.0 : (layout.isShort ? 66.0 : null);
    final navTheme = Theme.of(context).navigationBarTheme.copyWith(
          height: navHeight,
          labelBehavior: layout.height < 380
              ? NavigationDestinationLabelBehavior.onlyShowSelected
              : NavigationDestinationLabelBehavior.alwaysShow,
          labelTextStyle: WidgetStateProperty.all(
            TextStyle(
              fontFamily: 'Onest',
              fontWeight: FontWeight.w700,
              fontSize: navFontSize,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
    return Scaffold(
      body: SafeArea(
        bottom: false,
        // Swipe left/right between the tabs; inner horizontal lists keep their own scroll.
        child: Column(
          children: [
            const MaintenanceBanner(desktop: false),
            Expanded(
              child: FadeTransition(
                opacity: _fade,
                child: PageView(
                  controller: pages,
                  onPageChanged: (i) {
                    if (_jumping || i == tab) return;
                    tick();
                    setState(() => tab = i);
                  },
                  // Pages off screen stay alive but their animations stop ticking.
                  children: [
                    for (var i = 0; i < _tabPages.length; i++)
                      TickerMode(
                        enabled: tab == i,
                        child: KeyedSubtree(
                          key: _tabKeys[i],
                          child: _KeepAlive(_tabPages[i]),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: ClampedTextScale.chrome(
        maxScale: layout.isFoldCover ? 0.96 : (layout.isUltraCompact ? 1.02 : 1.08),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          FloatingUpdateBar(
            onOpenSettings: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => const SettingsPage(focusUpdates: true),
              ),
            ),
          ),
          const MiniPlayer(),
          NavigationBarTheme(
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
          ),
        ]),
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
  String? _lyricsTrackKey;
  SongLyrics? _lyrics;
  double _lyricsOffsetSec = 0.0;
  bool _showLyrics = false;
  bool _startingWave = false;
  double? _drag;

  @override
  void initState() {
    super.initState();
    lyricsRevision.addListener(_onLyricsRevision);
    _syncTrackLyrics(audio.current);
    _mediaSub = audio.mediaItem.listen((_) {
      if (mounted) _syncTrackLyrics(audio.current);
    });
  }

  @override
  void dispose() {
    lyricsRevision.removeListener(_onLyricsRevision);
    _mediaSub?.cancel();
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
    final cachedEntry = peekCachedLyrics(cur);
    final nextLyrics = cachedEntry != null
        ? (_hasNonEmptyLyrics(cachedEntry.$1) ? cachedEntry.$1 : null)
        : _lyrics;
    if ((nextOff - _lyricsOffsetSec).abs() > 1e-6 || nextLyrics != _lyrics) {
      setState(() {
        _lyricsOffsetSec = nextOff;
        _lyrics = nextLyrics;
        if (_lyrics == null) _showLyrics = false;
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
    if (_lyrics != initialLyrics || _showLyrics || (_lyricsOffsetSec - initialOff).abs() > 1e-6) {
      setState(() {
        _lyrics = initialLyrics;
        _lyricsOffsetSec = initialOff;
        if (initialLyrics == null) _showLyrics = false;
      });
    }
    if (t == null || key == null) return;
    () async {
      final savedOff = await getLyricsOffset(key);
      if (mounted && _lyricsTrackKey == key && (savedOff - _lyricsOffsetSec).abs() > 1e-6) {
        setState(() => _lyricsOffsetSec = savedOff);
      }
    }();
    if (initialLyrics != null) return;
    () async {
      try {
        final res = await fetchLyricsWithFallback(t);
        if (!mounted || _lyricsTrackKey != key) return;
        final l = res?.$1;
        if (_hasNonEmptyLyrics(l)) {
          setState(() => _lyrics = l);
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
      return StreamBuilder<Duration>(
        stream: audio.player.positionStream,
        builder: (context, snap) {
          final sec = (snap.data ?? audio.player.position).inMilliseconds / 1000.0;
          final effectiveSec = sec + 0.20 - _lyricsOffsetSec;
          var cur = -1;
          for (var i = 0; i < l.synced.length; i++) {
            if (l.synced[i].timeSec <= effectiveSec) cur = i;
          }
          final activeIdx = cur < 0 ? 0 : cur;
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
        },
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
                            borderRadius: BorderRadius.circular(20),
                            boxShadow: hasTrack
                                ? [
                                    BoxShadow(
                                      color: Colors.black.withValues(alpha: 0.28),
                                      blurRadius: 20,
                                      offset: const Offset(0, 8),
                                    ),
                                  ]
                                : null,
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(20),
                            child: !hasTrack
                                ? Material(
                                    color: cs.surfaceContainerHigh.withValues(alpha: 0.52),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(20),
                                      side: BorderSide(
                                        color: cs.outlineVariant.withValues(alpha: 0.22),
                                      ),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(20),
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
                                                  color: cs.onSurface.withValues(alpha: 0.12),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: Center(
                                                  child: _startingWave
                                                      ? SizedBox.square(
                                                          dimension: 18,
                                                          child: CircularProgressIndicator(
                                                            strokeWidth: 2.0,
                                                            color: cs.onSurface,
                                                          ),
                                                        )
                                                      : Icon(
                                                          Icons.graphic_eq_rounded,
                                                          color: cs.onSurface,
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
                                                  color: cs.onSurface,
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
                                                  setState(() => _showLyrics = !_showLyrics);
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
                              color: cs.onSurface,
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
                                color:
                                    cs.onSurfaceVariant.withValues(alpha: 0.80),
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
                        final rawDur = audio.player.duration ??
                            m?.duration ??
                            (cur != null && cur.durationSec > 0
                                ? Duration(milliseconds: (cur.durationSec * 1000).round())
                                : Duration.zero);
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
                                            color: cs.surfaceContainerHighest.withValues(alpha: 0.94),
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: Text(
                                            '${_fmt(rawDur * frac)} / ${_fmt(rawDur)}',
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w700,
                                              color: cs.onSurface,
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
                          icon: Icon(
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
                              color: cs.onSurface,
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
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2.0,
                                              color: cs.surface,
                                            ),
                                          )
                                        : Icon(
                                            playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                            size: 21,
                                            color: cs.surface,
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
                          icon: Icon(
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
                            color: cur != null
                                ? cs.onSurfaceVariant.withValues(alpha: 0.80)
                                : cs.outlineVariant.withValues(alpha: 0.5),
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
    return WithSelection(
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
                if (list.isEmpty) return const SliverToBoxAdapter(child: SizedBox(height: 200, child: Center(child: CircularProgressIndicator())));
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
                      child: Center(child: _loadingMore ? const CircularProgressIndicator() : null),
                    ),
                  ),
                ]);
              },
            ),
          ]),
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
        final pad = c.maxWidth < 180 ? 12.0 : 16.0;
        final titleSize = (c.maxWidth < 180 || c.maxHeight < 145) ? 17.0 : 22.0;
        return Stack(fit: StackFit.expand, children: [
          if (t.artwork != null) artImage(t.artwork!, size: double.infinity),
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
                Text(tr('МОЯ ВОЛНА'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: .8, color: Colors.white.withValues(alpha: .8))),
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
    final gap = widget.isLand ? 14.0 : 20.0;
    final cardDim = widget.isLand ? 124.0 : 144.0;
    final textScale =
        (MediaQuery.textScalerOf(context).scale(14.0) / 14.0).clamp(1.0, 1.5);
    final mixShelfH = cardDim + 56.0 + (textScale - 1.0) * 28.0;
    final artistShelfH = 144.0 + (textScale - 1.0) * 28.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_personal.isNotEmpty) ...[
          SizedBox(height: gap),
          Text(
            tr('Собрано для тебя'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: mixShelfH,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
              scrollDirection: Axis.horizontal,
              itemCount: _personal.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) {
                final col = _personal[i];
                final coverRadius = BorderRadius.circular(20);
                return SizedBox(
                  width: cardDim,
                  child: InkWell(
                    borderRadius: coverRadius,
                    onTap: () {
                      tick();
                      openWaveCollection(context, col);
                    },
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Stack(
                          children: [
                            Container(
                              foregroundDecoration: BoxDecoration(
                                borderRadius: coverRadius,
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.08),
                                  width: 1.0,
                                ),
                              ),
                              child: WaveCollectionArtwork(
                                collection: col,
                                size: cardDim,
                                borderRadius: 20,
                                showCornerEmblem: false,
                              ),
                            ),
                            Positioned(
                              right: 8,
                              bottom: 8,
                              child: Material(
                                color: cs.surface.withValues(alpha: 0.78),
                                shape: CircleBorder(
                                  side: BorderSide(
                                    color: cs.outlineVariant
                                        .withValues(alpha: 0.25),
                                  ),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () {
                                    tick();
                                    unawaited(playWaveCollection(context, col));
                                  },
                                  child: SizedBox.square(
                                    dimension: 32,
                                    child: Icon(
                                      Icons.play_arrow_rounded,
                                      size: 19,
                                      color: cs.onSurface,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          col.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: t.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          col.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: t.textTheme.bodySmall?.copyWith(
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
                            source: a.source ?? 'soundcloud',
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
                                color: cs.surfaceContainerHighest,
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.08),
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: artUrl != null && artUrl.isNotEmpty
                                  ? artImage(artUrl, size: 88)
                                  : Icon(
                                      Icons.person_rounded,
                                      size: 36,
                                      color: cs.onSurfaceVariant,
                                    ),
                            ),
                            Positioned(
                              right: 0,
                              bottom: 0,
                              child: Material(
                                color: cs.primary,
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
                                      color: cs.onPrimary,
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
  Future<List<Track>>? results;
  Future<(Artist, String)?>? artistHit; // the query is an artist's exact name
  List<String> hints = [];
  String source = 'all';
  /// The just-picked source's full name, shown for a moment (null = «Результаты»).
  String? _flash;
  Timer? _flashTimer;

  static const _sources = [('all', 'Всё', 'Всё'), ('soundcloud', 'SC', 'SoundCloud'), ('youtube', 'YT', 'YouTube'), ('bandcamp', 'BC', 'Bandcamp')];

  void _pickSource(String id, String name) {
    if (id == source) return;
    HapticFeedback.selectionClick();
    _flashTimer?.cancel();
    setState(() {
      source = id;
      _flash = id == 'all' ? tr('Все источники') : name;
    });
    _flashTimer = Timer(const Duration(milliseconds: 1300), () {
      if (mounted) setState(() => _flash = null);
    });
    if (controller.text.trim().isNotEmpty) run(controller.text);
  }

  Widget _sourceRow(ThemeData t, ScreenLayout layout) {
    final cs = t.colorScheme;
    final chipHPad = layout.isFoldCover ? 5.0 : (layout.isUltraCompact ? 6.0 : 8.0);
    return ClampedTextScale.chrome(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
        child: Row(children: [
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              transitionBuilder: (c, a) => FadeTransition(opacity: a, child: ScaleTransition(scale: Tween(begin: .92, end: 1.0).animate(a), alignment: Alignment.centerLeft, child: c)),
              layoutBuilder: (cur, prev) => Stack(alignment: Alignment.centerLeft, children: [...prev, ?cur]),
              child: _flash == null
                  ? Text(tr('Результаты'), key: const ValueKey('res'), maxLines: 1, overflow: TextOverflow.ellipsis, style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800))
                  : Container(
                      key: ValueKey('f$_flash'),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(color: cs.primaryContainer, borderRadius: BorderRadius.circular(12)),
                      child: Text(_flash!, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: cs.onPrimaryContainer, fontWeight: FontWeight.w700, fontSize: 13)),
                    ),
            ),
          ),
          const SizedBox(width: 4),
          for (final (id, short, name) in _sources)
            InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => _pickSource(id, name),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: chipHPad, vertical: 6),
                child: AnimatedDefaultTextStyle(
                  duration: const Duration(milliseconds: 180),
                  style: TextStyle(
                    fontFamily: 'Onest',
                    fontSize: layout.isFoldCover ? 12.5 : 13.5,
                    fontWeight: source == id ? FontWeight.w800 : FontWeight.w500,
                    color: source == id ? cs.primary : cs.onSurfaceVariant,
                  ),
                  child: Text(id == 'all' ? tr(short) : short),
                ),
              ),
            ),
        ]),
      ),
    );
  }

  late Future<List<String>> history = searchHistory().catchError((_) => <String>[]);
  Future<(Track, String)?>? lyricHit;
  Timer? debounce;
  Timer? _quickTimer;
  int hintGen = 0; // bumped on submit: a suggest() already in flight is then dropped
  List<Track> _visibleTracks = const [];
  List<Track> _quickTracks = const [];
  List<Track>? _cachedLocalTracks;
  Set<String> _quickLikedKeys = const {};
  TrackSelection? _sel;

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

  void run(String q) {
    debounce?.cancel(); // a late suggestion must not pop up over the results
    _quickTimer?.cancel();
    hintGen++;
    q = q.trim();
    FocusManager.instance.primaryFocus?.unfocus();
    controller.text = q;
    _sel?.clear();
    setState(() {
      hints = [];
      _quickTracks = const [];
      results = q.isEmpty ? null : searchIn(query: q, source: source);
      artistHit = q.isEmpty ? null : findArtist(q, source);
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
      final lists = await Future.wait<List<Track>>([
        searchIn(query: trimmed, source: 'soundcloud').catchError((_) => <Track>[]),
        searchIn(query: trimmed, source: 'youtube').catchError((_) => <Track>[]),
      ]);
      if (!mounted || gen != hintGen || controller.text.trim() != trimmed) return;
      final ranked = _rankMobileQuickTracks(
        trimmed,
        [...(_cachedLocalTracks ?? const []), ...lists[0], ...lists[1]],
        limit: 4,
      );
      setState(() => _quickTracks = ranked);
    });
  }

  @override
  void dispose() {
    debounce?.cancel();
    _quickTimer?.cancel();
    _flashTimer?.cancel();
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
        ]);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final layout = ScreenLayout.of(context);
    final shortLand = MediaQuery.sizeOf(context).height < 460;
    final hPad = layout.horizontalPadding;
    final barMinH = shortLand
        ? 44.0
        : (layout.isSplitOrShort ? 48.0 : (layout.isUltraCompact ? 50.0 : 60.0));
    return WithSelection(
      allTracks: () => _visibleTracks,
      builder: (context, sel) {
        _sel = sel;
        final topPad = shortLand ? 6.0 : (layout.isSplitOrShort ? 8.0 : 12.0);
        final bottomPad = sel.active ? 88.0 : 24.0;
        final headerSliver = SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, 0),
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
                      : t.textTheme.headlineLarge,
                ),
              ),
            ),
            SizedBox(height: shortLand ? 8 : 12),
            SearchBar(
              controller: controller,
              constraints: BoxConstraints(minHeight: barMinH),
              hintText: shortLand
                  ? tr('Трек, артист, строчка песни или ссылка')
                  : tr('Трек, артист или ссылка'),
              leading: const Padding(padding: EdgeInsets.only(left: 8), child: Icon(Icons.search_rounded)),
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
                      });
                    },
                    icon: const Icon(Icons.close_rounded),
                  ),
              ],
              textInputAction: TextInputAction.search,
              onChanged: typed,
              onSubmitted: run,
            ),
            if (hints.isNotEmpty || _quickTracks.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Material(
                  color: t.colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(22),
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
                              FocusManager.instance.primaryFocus?.unfocus();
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
            if (results != null) _sourceRow(t, layout),
          ]),
        );

        return CustomScrollView(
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
                      ValueListenableBuilder<int>(
                        valueListenable: historyVersion,
                        builder: (context, _, _) => FutureBuilder<List<(Track, DateTime)>>(
                          future: listenHistory().catchError((_) => <(Track, DateTime)>[]),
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
                      child: Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator())),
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
      },
    );
  }
}

/// «Любимое» on the home screen: a row of covers.
class FavoritesShelf extends StatelessWidget {
  const FavoritesShelf({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: favoritesVersion,
        builder: (context, _, _) => FutureBuilder<List<Track>>(
          future: favorites(),
          builder: (context, snap) {
            final list = snap.data ?? const <Track>[];
            if (list.isEmpty) return const SizedBox.shrink();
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
        ),
      );
}

/// A core error as a short line for people: the raw text carries request URLs
/// (with the SoundCloud client_id) and Rust wrapper names.
String friendlyError(Object e) {
  final m = '$e';
  if (m.contains('ничего не нашлось')) return tr('Ничего не нашлось');
  if (RegExp(r'error sending request|network|timed out|connect|dns|Сеть', caseSensitive: false).hasMatch(m)) {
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
    final dragW = (layout.width - layout.horizontalPadding * 2).clamp(200.0, 680.0);
    Widget row(int i, MediaItem? cur) => Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: reorderable
              ? DragTarget<int>(
                  onWillAcceptWithDetails: (d) => d.data != i,
                  onAcceptWithDetails: (d) {
                    final from = d.data;
                    if (from < 0 || from >= tracks.length || from == i) return;
                    final list = List<Track>.of(tracks);
                    final t = list.removeAt(from);
                    list.insert(from > i ? i - 1 : i, t);
                    onReorder!(list);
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
              : _tile(context, i, cur, picking, s, layout),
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

    Widget buildList(MediaItem? cur) => sliver
        ? SliverFixedExtentList.builder(
            itemExtent: rowExtent,
            itemCount: tracks.length,
            addAutomaticKeepAlives: false,
            addRepaintBoundaries: true,
            itemBuilder: (context, i) => wrappedRow(i, cur),
          )
        : Column(children: [for (var i = 0; i < tracks.length; i++) wrappedRow(i, cur)]);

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
  }) {
    final t = tracks[i];
    final isCurrent = cur?.id == t.url;
    final isSelected = selection?.has(t) == true;
    final artDim = layout.isFoldCover ? 44.0 : (layout.isUltraCompact ? 48.0 : 52.0);
    final trailingDim = layout.isUltraCompact ? 36.0 : 40.0;
    final showHandle = reorderIndex != null && !picking && !inDragFeedback && tracks.length > 1;
    final showDur = !picking && !showHandle && t.durationSec > 0 && !layout.isFoldCover;
    final radius = inDragFeedback
        ? BorderRadius.circular(20)
        : BorderRadius.vertical(
            top: Radius.circular(i == 0 ? 24 : 6),
            bottom: Radius.circular(i == tracks.length - 1 ? 24 : 6),
          );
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
    return Material(
      color: isSelected
          ? s.tertiaryContainer
          : isCurrent
              ? s.secondaryContainer
              : s.surfaceContainer,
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
        onLongPress: inDragFeedback
            ? null
            : () {
                if (selection == null) return _menu(context, i);
                HapticFeedback.selectionClick();
                selection!.toggle(t);
              },
        child: Padding(
          padding: EdgeInsets.fromLTRB(layout.isFoldCover ? 8 : 10, 8, layout.isFoldCover ? 4 : 6, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              isSelected
                  ? Stack(children: [
                      _Art(t.artwork, artDim, 14),
                      Positioned.fill(
                        child: DecoratedBox(
                          decoration: BoxDecoration(color: s.tertiary.withValues(alpha: .55), borderRadius: BorderRadius.circular(14)),
                          child: Icon(Icons.check_rounded, color: s.onTertiary, size: artDim * 0.56),
                        ),
                      ),
                    ])
                  : isCurrent
                      ? Stack(alignment: Alignment.center, children: [
                          _Art(t.artwork, artDim, 14),
                          Positioned.fill(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: .44),
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                          ),
                          const _NowPlayingBars(),
                        ])
                      : _Art(t.artwork, artDim, 14),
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
                        fontSize: 15,
                        color: isCurrent ? s.primary : null,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [t.artist, sourceName(t.source)].where((x) => x.isNotEmpty).join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: s.onSurfaceVariant),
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
                      color: s.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
              if (showHandle)
                Draggable<int>(
                  data: reorderIndex,
                  affinity: Axis.vertical,
                  maxSimultaneousDrags: 1,
                  onDragStarted: HapticFeedback.selectionClick,
                  childWhenDragging: Opacity(opacity: 0.35, child: handleWidget),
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
                child: Center(
                  child: picking
                      ? Icon(
                          isSelected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                          color: s.tertiary,
                        )
                      : IconButton(
                          style: layout.compactIconButtonStyle(size: trailingDim),
                          icon: const Icon(Icons.more_vert_rounded),
                          onPressed: inDragFeedback ? null : () => _menu(context, i),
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

// ───────────────────────────────────────── mini player (card above the nav bar)
class MiniPlayer extends StatefulWidget {
  const MiniPlayer({super.key});
  @override
  State<MiniPlayer> createState() => _MiniPlayerState();
}

class _MiniPlayerState extends State<MiniPlayer> {
  double _dragX = 0.0;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    final compact = layout.isCompact || layout.isSplitOrShort;
    final ultra = layout.isFoldCover || layout.isSplitOrShort;
    final artDim = ultra ? 38.0 : (compact ? 44.0 : 48.0);
    final playDim = ultra ? 38.0 : (compact ? 42.0 : 46.0);
    final nextDim = ultra ? 34.0 : (compact ? 38.0 : 42.0);
    final outerH = layout.isFoldCover ? 6.0 : (layout.isUltraCompact ? 8.0 : 10.0);
    final outerB = layout.isSplitOrShort ? 4.0 : 8.0;
    return StreamBuilder<MediaItem?>(
      stream: audio.mediaItem,
      initialData: audio.mediaItem.valueOrNull,
      builder: (context, snap) {
        final m = snap.data;
        if (m == null) return const SizedBox.shrink();
        return ClampedTextScale.chrome(
          child: Padding(
            padding: EdgeInsets.fromLTRB(outerH, 0, outerH, outerB),
            child: Stack(children: [
              GestureDetector(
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
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(begin: 0, end: _dragX * 0.25),
                  duration: Duration(milliseconds: _dragX == 0 ? 220 : 0),
                  curve: Curves.easeOutCubic,
                  builder: (context, dx, child) => Transform.translate(
                    offset: Offset(dx, 0),
                    child: child,
                  ),
                  child: Material(
                    color: s.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(ultra ? 20 : 24),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () => openPlayer(context),
                      // Long press: the same actions as ⋮ on a track (download, playlist, delete…).
                      onLongPress: audio.current == null ? null : () => showTrackMenu(context, audio.current!),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(ultra ? 6 : 8, ultra ? 5 : 8, ultra ? 4 : 6, ultra ? 5 : 8),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                          AnimatedSwitcher(
                            duration: const Duration(milliseconds: 220),
                            switchInCurve: Curves.easeOutCubic,
                            switchOutCurve: Curves.easeInCubic,
                            child: KeyedSubtree(key: ValueKey('a${m.id}'), child: _Art(m.artUri?.toString(), artDim, ultra ? 12 : 16)),
                          ),
                          SizedBox(width: ultra ? 8 : 12),
                          Expanded(
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 220),
                              layoutBuilder: (cur, prev) => Stack(alignment: Alignment.centerLeft, children: [...prev, ?cur]),
                              child: Column(
                                key: ValueKey('t${m.id}'),
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Marquee(m.title, style: const TextStyle(fontWeight: FontWeight.w700)),
                                  if ((m.artist ?? '').isNotEmpty)
                                    Text(m.artist ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: s.onSurfaceVariant, fontSize: ultra ? 12 : 13)),
                                ],
                              ),
                            ),
                          ),
                          SizedBox(width: ultra ? 6 : 10),
                          _PlayPause(size: playDim),
                          const SizedBox(width: 2),
                          IconButton(
                            style: layout.compactIconButtonStyle(size: nextDim),
                            onPressed: audio.skipToNext,
                            icon: const Icon(Icons.skip_next_rounded),
                          ),
                        ]),
                      ),
                    ),
                  ),
                ),
              ),
              const Positioned(left: 20, right: 20, top: 0, child: _MiniProgress()),
            ]),
          ),
        );
      },
    );
  }
}

/// Where the track is, as a hairline along the top of the mini player. Tap or drag
/// it to seek: the line thickens and shows the time under the finger, the seek
/// happens on release.
class _MiniProgress extends StatefulWidget {
  const _MiniProgress();
  @override
  State<_MiniProgress> createState() => _MiniProgressState();
}

class _MiniProgressState extends State<_MiniProgress> {
  double? _drag; // 0..1 while the finger is on the line

  Duration get _total => audio.player.duration ?? audio.mediaItem.valueOrNull?.duration ?? Duration.zero;

  void _at(Offset local, double width) {
    if (_total == Duration.zero || width <= 0) return;
    setState(() => _drag = (local.dx / width).clamp(0.0, 1.0));
  }

  void _release() {
    final d = _drag;
    if (d == null) return;
    HapticFeedback.selectionClick();
    audio.seek(_total * d);
    setState(() => _drag = null);
  }

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => _at(d.localPosition, w),
        onTapUp: (_) => _release(),
        onTapCancel: () => setState(() => _drag = null),
        onHorizontalDragStart: (d) => _at(d.localPosition, w),
        onHorizontalDragUpdate: (d) => _at(d.localPosition, w),
        onHorizontalDragEnd: (_) => _release(),
        onHorizontalDragCancel: () => setState(() => _drag = null),
        child: SizedBox(
          height: 16, // a finger-sized strip; the line itself stays thin
          child: StreamBuilder<Duration>(
            stream: audio.player.positionStream,
            initialData: audio.player.position,
            builder: (context, snap) {
              final total = _total;
              final pos = snap.data ?? Duration.zero;
              final v = _drag ?? (total.inMilliseconds > 0 ? (pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0) : 0.0);
              return Stack(clipBehavior: Clip.none, children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    height: _drag == null ? 2.5 : 5,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(3),
                      child: LinearProgressIndicator(value: v, minHeight: 5, backgroundColor: s.onSurface.withValues(alpha: .08), color: s.primary),
                    ),
                  ),
                ),
                if (_drag != null)
                  Positioned(
                    top: 7,
                    left: (w * v - 24).clamp(0.0, (w - 48).clamp(0.0, double.infinity)),
                    width: 48,
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 1),
                      decoration: BoxDecoration(color: s.primary, borderRadius: BorderRadius.circular(6)),
                      child: Text(
                        _fmt(total * v),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: s.onPrimary, fontSize: 11, fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
              ]);
            },
          ),
        ),
      );
    });
  }

  static String _fmt(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
}

class _PlayPause extends StatefulWidget {
  const _PlayPause({required this.size});
  final double size;
  @override
  State<_PlayPause> createState() => _PlayPauseState();
}

class _PlayPauseState extends State<_PlayPause> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final sz = widget.size;
    return StreamBuilder<PlaybackState>(
      stream: audio.playbackState,
      initialData: audio.playbackState.valueOrNull,
      builder: (context, snap) {
        final st = snap.data;
        final playing = st?.playing ?? false;
        final loading = st?.processingState == AudioProcessingState.loading || st?.processingState == AudioProcessingState.buffering;
        final radius = playing ? sz * 0.30 : sz / 2;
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
                color: s.primary,
                borderRadius: BorderRadius.circular(radius),
                boxShadow: sz >= 70
                    ? [
                        BoxShadow(
                          color: s.primary.withValues(alpha: playing ? .30 : .14),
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
                            child: CircularProgressIndicator(strokeWidth: 2.5, color: s.onPrimary),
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
                              color: s.onPrimary,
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

// ───────────────────────────────────────── full player (smooth responsive sheet)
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
    return Stack(
      key: const ValueKey('player_adaptive_backdrop'),
      fit: StackFit.expand,
      children: [
        if (!inTest)
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 300),
            child: Opacity(
              key: ValueKey('pbg:$artUrl'),
              opacity: .52,
              child: ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: 64, sigmaY: 64, tileMode: TileMode.decal),
                child: Image(
                  image: artProvider(artUrl!, size: 256),
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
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
    );
  }
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key, this.dragProgress, this.initialTab = 0});
  final ValueNotifier<double>? dragProgress;
  final int initialTab;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with SingleTickerProviderStateMixin {
  final _scrollCtrl = ScrollController();
  late final AnimationController _snapCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
  );

  StreamSubscription<MediaItem?>? _mediaSub;
  String? _artKey;
  Color? _coverGlow;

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
      widget.dragProgress?.value = (next / 320.0).clamp(0.0, 1.0);
    });
    appGradient.addListener(_onGradientChanged);
    _syncCoverGlow();
    _mediaSub = audio.mediaItem.listen((_) {
      if (mounted) _syncCoverGlow();
    });
  }

  @override
  void dispose() {
    appGradient.removeListener(_onGradientChanged);
    _mediaSub?.cancel();
    _snapCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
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
    final sheetScale = pulled ? (1.0 - (_dragY / screenH) * 0.12).clamp(0.93, 1.0) : 1.0;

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
          offset: Offset(0, _dragY),
          child: Transform.scale(
            scale: sheetScale,
            alignment: Alignment.topCenter,
            child: ClipRRect(
              borderRadius: pulled ? const BorderRadius.vertical(top: Radius.circular(32)) : BorderRadius.zero,
              child: ValueListenableBuilder<AppGradient>(
                valueListenable: appGradient,
                builder: (context, grad, _) => StreamBuilder<MediaItem?>(
                  stream: audio.mediaItem,
                  initialData: audio.mediaItem.valueOrNull,
                  builder: (context, snap) {
                    final m = snap.data;
                    final activeArtUrl = m?.artUri?.toString() ?? audio.current?.artwork;
                    return ColoredBox(
                      key: const ValueKey('player_sheet_bg'),
                      color: solidSurface,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (grad.on)
                            Positioned.fill(
                              child: IgnorePointer(
                                child: _PlayerAdaptiveBackdrop(
                                  artUrl: activeArtUrl,
                                  coverGlow: _coverGlow,
                                  gradient: grad,
                                  surface: solidSurface,
                                ),
                              ),
                            ),
                          SafeArea(
                            child: LayoutBuilder(
                        builder: (context, box) {
                          final w = box.maxWidth;
                          final h = box.maxHeight;
                          final twoPane = w >= 520 && (w > h * 1.15 || h < 560);
                          final shortH = h < 660;
                          final hPad = layout.playerHorizontalPadding;
                          final topBtnDim = layout.iconTapSize;
                          final topBtnStyle = layout.compactIconButtonStyle(size: topBtnDim);
                          final actionIcoSize = layout.isUltraCompact ? 24.0 : (layout.isCompact ? 26.0 : 28.0);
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
                                    IconButton(
                                      style: topBtnStyle,
                                      tooltip: tr('Свернуть'),
                                      onPressed: () => Navigator.maybePop(context),
                                      icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 28),
                                    ),
                                    const SizedBox(width: 6),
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
                                          if (audio.current != null)
                                            IconButton(
                                              style: topBtnStyle,
                                              tooltip: tr('Ещё'),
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
                                              icon: const Icon(Icons.more_vert_rounded),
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

                          final titleRow = Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                            Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: audio.current == null
                                      ? null
                                      : () => openAlbum(context, audio.current!),
                                  child: Marquee(
                                    m?.title ?? '',
                                    style: t.textTheme.headlineSmall?.copyWith(
                                      fontWeight: FontWeight.w800,
                                      fontSize: layout.isUltraCompact ? 20 : (shortH ? 21 : null),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 3),
                                // The artist: plain text, a tap opens their page.
                                GestureDetector(
                                  onTap: audio.current == null ? null : () => openArtist(context, audio.current!),
                                  child: Text(
                                    m?.artist ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: t.textTheme.titleMedium?.copyWith(
                                      color: s.onSurfaceVariant,
                                      fontSize: layout.isUltraCompact ? 14.5 : null,
                                    ),
                                  ),
                                ),
                              ]),
                            ),
                            const SizedBox(width: 6),
                            ClampedTextScale.chrome(
                              child: Row(mainAxisSize: MainAxisSize.min, children: [
                                IconButton(
                                  style: layout.compactIconButtonStyle(size: actionBtnDim),
                                  tooltip: tr('Не интересно'),
                                  iconSize: actionIcoSize,
                                  onPressed: audio.current == null
                                      ? null
                                      : () async {
                                          final trk = audio.current!;
                                          if (!await showPolyConfirmDialog(
                                            context,
                                            title: tr('Скрыть трек из волны?'),
                                            message: tr('Трек «{t}» больше не будет попадаться в «Моей волне».').replaceAll('{t}', trk.title),
                                          )) {
                                            return;
                                          }
                                          markTrackNotInterested(trk);
                                          if (context.mounted) {
                                            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Понял, в волне больше не попадётся'))));
                                          }
                                          audio.skipToNext();
                                        },
                                  icon: Icon(Icons.block_rounded, color: s.onSurfaceVariant),
                                ),
                                LikeButton(
                                  track: audio.current,
                                  iconSize: actionIcoSize,
                                  buttonSize: actionBtnDim,
                                ),
                              ]),
                            ),
                          ]);

                          final transportRow = ClampedTextScale.chrome(
                            child: LayoutBuilder(
                              builder: (context, tc) {
                                final rowW = tc.maxWidth;
                                final playSize = (rowW * 0.235).clamp(54.0, shortH ? 70.0 : 84.0);
                                final skipDim = (rowW * 0.15).clamp(40.0, 56.0);
                                final skipIco = (skipDim * 0.57).clamp(22.0, 32.0);
                                final sideDim = (rowW * 0.125).clamp(34.0, 46.0);
                                final sideStyle = layout.compactIconButtonStyle(size: sideDim);
                                final skipStyle = IconButton.styleFrom(
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: Size.square(skipDim),
                                  fixedSize: Size.square(skipDim),
                                  padding: EdgeInsets.zero,
                                );
                                return Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    ValueListenableBuilder<bool>(
                                      valueListenable: audio.shuffleOn,
                                      builder: (context, shufOn, _) {
                                        final shufIco = (sideDim * 0.54).clamp(19.0, 23.0);
                                        void onTapShuffle() {
                                          tick();
                                          audio.toggleShuffle();
                                        }

                                        if (shufOn) {
                                          return IconButton.filledTonal(
                                            style: sideStyle.copyWith(
                                              backgroundColor: WidgetStatePropertyAll(s.secondaryContainer),
                                              foregroundColor: WidgetStatePropertyAll(s.onSecondaryContainer),
                                            ),
                                            iconSize: shufIco,
                                            tooltip: tr('Вперемешку'),
                                            onPressed: onTapShuffle,
                                            icon: const Icon(Icons.shuffle_rounded),
                                          );
                                        }
                                        return IconButton(
                                          style: sideStyle,
                                          iconSize: shufIco,
                                          tooltip: tr('Вперемешку'),
                                          onPressed: onTapShuffle,
                                          icon: Icon(Icons.shuffle_rounded, color: s.onSurfaceVariant),
                                        );
                                      },
                                    ),
                                    IconButton.filledTonal(
                                      style: skipStyle,
                                      iconSize: skipIco,
                                      onPressed: audio.skipToPrevious,
                                      icon: const Icon(Icons.skip_previous_rounded),
                                    ),
                                    _PlayPause(size: playSize),
                                    IconButton.filledTonal(
                                      style: skipStyle,
                                      iconSize: skipIco,
                                      onPressed: audio.skipToNext,
                                      icon: const Icon(Icons.skip_next_rounded),
                                    ),
                                    DownloadButton(track: audio.current, size: sideDim, keepSlot: true),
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
                                                const SizedBox(height: 18),
                                                PlayerTabs(initialTab: widget.initialTab),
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
                          final chromeReserve = h < 520 ? 258.0 : (h < 700 ? 316.0 : 344.0);
                          final heightBudget = (h - chromeReserve).clamp(116.0, 420.0);
                          final coverSide = math.min(innerW, heightBudget);
                          final vGap = h < 560 ? 10.0 : (shortH ? 14.0 : 18.0);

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
                                    SizedBox(height: h < 560 ? 6 : 12),
                                    buildCover(coverSide),
                                    SizedBox(height: h < 560 ? 12 : (shortH ? 16 : 24)),
                                    titleRow,
                                    SizedBox(height: vGap),
                                    scrubber,
                                    SizedBox(height: vGap),
                                    transportRow,
                                    SizedBox(height: h < 560 ? 16 : 26),
                                    PlayerTabs(initialTab: widget.initialTab),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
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
  late final AnimationController phase = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100))..repeat();
  double? dragging;

  @override
  void dispose() {
    phase.dispose();
    super.dispose();
  }

  String fmt(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    const timeFeatures = [FontFeature.tabularFigures()];
    final baseTrack = s.onSurface.withValues(alpha: 0.16);
    final hotTrack = Color.lerp(s.primary, Colors.white, 0.18)!.withValues(alpha: 0.80);
    return StreamBuilder<Duration>(
      stream: audio.player.positionStream,
      initialData: audio.player.position,
      builder: (context, snap) {
        final total = audio.player.duration ?? audio.mediaItem.valueOrNull?.duration ?? Duration.zero;
        final pos = snap.data ?? Duration.zero;
        final frac = dragging ?? (total.inMilliseconds > 0 ? pos.inMilliseconds / total.inMilliseconds : 0.0).clamp(0.0, 1.0);
        final playing = audio.player.playing;
        final hot = widget.hot;
        final inHot = hot != null && frac >= hot.$1 && frac <= hot.$2;
        final stamp = hot == null
            ? null
            : (widget.hotLabel ?? (total > Duration.zero ? fmt(total * hot.$1) : null));
        return Column(children: [
          LayoutBuilder(builder: (context, c) {
            final w = math.max(1.0, c.maxWidth);
            void at(double x) => setState(() => dragging = (x / w).clamp(0.0, 1.0));
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragStart: (d) => at(d.localPosition.dx),
              onHorizontalDragUpdate: (d) => at(d.localPosition.dx),
              onHorizontalDragEnd: (_) {
                if (dragging != null) audio.seek(total * dragging!);
                setState(() => dragging = null);
              },
              onHorizontalDragCancel: () => setState(() => dragging = null),
              onTapUp: (d) => audio.seek(total * (d.localPosition.dx / w).clamp(0.0, 1.0)),
              child: SizedBox(
                height: 30,
                width: double.infinity,
                child: AnimatedBuilder(
                  animation: phase,
                  builder: (_, _) => CustomPaint(
                    painter: _WavePainter(
                      frac: frac,
                      phase: playing ? phase.value : 0,
                      active: s.primary,
                      track: baseTrack,
                      hotColor: hotTrack,
                      hot: hot,
                      scrubbing: dragging != null,
                    ),
                  ),
                ),
              ),
            );
          }),
          const SizedBox(height: 2),
          ClampedTextScale.chrome(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 24),
              child: Row(children: [
                Text(
                  fmt(total * frac),
                  style: TextStyle(
                    color: s.onSurfaceVariant.withValues(alpha: 0.78),
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    fontFeatures: timeFeatures,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Center(
                    child: hot == null
                        ? const SizedBox.shrink()
                        : Material(
                            color: Colors.transparent,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(999),
                              onTap: widget.onHot == null
                                  ? null
                                  : () {
                                      tick();
                                      widget.onHot!();
                                    },
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 220),
                                curve: Curves.easeOutCubic,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                                decoration: BoxDecoration(
                                  color: inHot
                                      ? s.primary.withValues(alpha: 0.16)
                                      : s.onSurface.withValues(alpha: 0.07),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: inHot
                                        ? s.primary.withValues(alpha: 0.34)
                                        : s.onSurface.withValues(alpha: 0.11),
                                    width: 0.8,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.graphic_eq_rounded,
                                      size: 13.5,
                                      color: inHot ? s.primary : s.primary.withValues(alpha: 0.88),
                                    ),
                                    const SizedBox(width: 5),
                                    Flexible(
                                      child: Text(
                                        stamp == null || stamp.isEmpty
                                            ? tr('Лучший момент')
                                            : '${tr('Лучший момент')} · $stamp',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: inHot ? s.onSurface : s.onSurface.withValues(alpha: 0.86),
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          letterSpacing: -0.1,
                                          fontFeatures: timeFeatures,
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
                const SizedBox(width: 8),
                Text(
                  '-${fmt(total - total * frac)}',
                  style: TextStyle(
                    color: s.onSurfaceVariant.withValues(alpha: 0.78),
                    fontSize: 12.5,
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
    required this.phase,
    required this.active,
    required this.track,
    required this.hotColor,
    this.hot,
    this.scrubbing = false,
  });

  final double frac, phase;
  final Color active, track, hotColor;
  final (double, double)? hot;
  final bool scrubbing;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2;
    final x = (size.width * frac).clamp(0.0, size.width);
    const strokeW = 4.0;
    const handleGap = 6.5;
    const hotGap = 3.5;

    // 1. Played left side: smooth tapered sine wave ending cleanly before the handle.
    final leftEnd = x - handleGap;
    if (leftEnd > 1.5) {
      const amp = 3.2;
      const wl = 26.0;
      const taperPx = 10.0;
      final wave = Path()..moveTo(0, cy);
      for (double i = 1.5; i < leftEnd; i += 1.5) {
        final edge = math.min(i, leftEnd - i);
        final env = (edge / taperPx).clamp(0.0, 1.0);
        final smoothEnv = env * env * (3 - 2 * env);
        wave.lineTo(i, cy + amp * smoothEnv * math.sin((i / wl + phase) * 2 * math.pi));
      }
      wave.lineTo(leftEnd, cy);
      canvas.drawPath(
        wave,
        Paint()
          ..color = active
          ..strokeWidth = strokeW
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    // 2. Unplayed right side: flush 4dp track with crisp M3 micro-gap highlight for [hot].
    final rightStart = x + handleGap;
    final rightEnd = size.width;
    void seg(double a, double b, Color color) {
      if (b - a < 1.5) return;
      canvas.drawLine(
        Offset(a, cy),
        Offset(b, cy),
        Paint()
          ..color = color
          ..strokeWidth = strokeW
          ..strokeCap = StrokeCap.round,
      );
    }

    if (rightEnd - rightStart >= 1.5) {
      final h = hot;
      final hStart = h == null ? -1.0 : (size.width * h.$1).clamp(0.0, size.width);
      final hEnd = h == null ? -1.0 : (size.width * h.$2).clamp(0.0, size.width);
      final visHotStart = math.max(rightStart, hStart);
      final visHotEnd = math.min(rightEnd, hEnd);
      if (h != null && visHotEnd - visHotStart >= 3.0) {
        final beforeEnd = visHotStart - hotGap;
        if (beforeEnd - rightStart >= 2.0) {
          seg(rightStart, beforeEnd, track);
        }
        seg(visHotStart, visHotEnd, hotColor);
        final afterStart = visHotEnd + hotGap;
        if (rightEnd - afterStart >= 2.0) {
          seg(afterStart, rightEnd, track);
        }
      } else {
        seg(rightStart, rightEnd, track);
      }
    }

    // 3. Crisp M3 Expressive vertical pill thumb.
    final thumbW = scrubbing ? 5.5 : 4.0;
    final thumbH = scrubbing ? 24.0 : 20.0;
    final thumbX = x.clamp(thumbW / 2, math.max(thumbW / 2, size.width - thumbW / 2)).toDouble();
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(thumbX, cy), width: thumbW, height: thumbH),
        const Radius.circular(999),
      ),
      Paint()..color = active,
    );
  }

  @override
  bool shouldRepaint(_WavePainter o) =>
      o.frac != frac ||
      o.phase != phase ||
      o.hot != hot ||
      o.scrubbing != scrubbing ||
      o.active != active ||
      o.track != track ||
      o.hotColor != hotColor;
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
      'local' => tr('на телефоне'),
      _ => 'SoundCloud',
    };

/// The player's full-width cover: the largest size the CDN offers (lists keep 800 px).
String? _bigCover(String? url) => url?.replaceFirst('=w800-h800-', '=w1200-h1200-');
