import 'dart:async';
import 'dart:convert' show jsonDecode;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/album_page.dart'
    show AlbumData, clearTrackAlbumCache, seedTrackAlbumCache;
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/art.dart' show SoftBlurredCover;
import 'package:poly_music/audio.dart';
import 'package:poly_music/avatar.dart' show PolyStarburstMark;
import 'package:poly_music/desktop/desktop_account_view.dart'
    show DesktopAccountView;
import 'package:poly_music/desktop/desktop_motion.dart';
import 'package:poly_music/desktop/desktop_profile_view.dart'
    show DesktopProfileView;
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopAlbumView, DesktopArtistView;
import 'package:poly_music/desktop/desktop_settings_view.dart'
    show DesktopSettingsView;
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_side_panel.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/lyric_hit.dart'
    show
        LyricsData,
        clearLyricsMemoryCache,
        peekLyricsOffset,
        seedLyricsMemoryCache,
        setLyricsOffset,
        lyricsTrackKey;
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/settings_page.dart' show SettingsPage;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/web_core.dart';

class _FakeResizePlayer implements AudioPlayer, PolyPlayerView {
  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration?>.broadcast();
  final _playCtrl = StreamController<bool>.broadcast();
  final _loopCtrl = StreamController<LoopMode>.broadcast();
  final _idxCtrl = StreamController<int?>.broadcast();

  @override
  Stream<Duration> get positionStream async* {
    yield const Duration(seconds: 12);
    yield* _posCtrl.stream;
  }

  @override
  Stream<Duration?> get durationStream async* {
    yield const Duration(seconds: 210);
    yield* _durCtrl.stream;
  }

  @override
  Stream<bool> get playingStream async* {
    yield true;
    yield* _playCtrl.stream;
  }

  @override
  Stream<LoopMode> get loopModeStream async* {
    yield LoopMode.off;
    yield* _loopCtrl.stream;
  }

  @override
  Stream<int?> get currentIndexStream async* {
    yield 0;
    yield* _idxCtrl.stream;
  }

  @override
  Duration? get duration => const Duration(seconds: 210);

  @override
  Duration get position => const Duration(seconds: 12);

  @override
  Duration get bufferedPosition => const Duration(seconds: 60);

  @override
  bool get playing => true;

  @override
  int? get currentIndex => 0;

  @override
  double get speed => 1.0;

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  bool get hasNext => true;

  @override
  bool get hasPrevious => false;

  Future<void> closeStreams() async {
    await _posCtrl.close();
    await _durCtrl.close();
    await _playCtrl.close();
    await _loopCtrl.close();
    await _idxCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResizeAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _FakeResizeAudioHandler(List<Track> list) : tracks = List<Track>.of(list) {
    final items = tracks.map(toItem).toList();
    queue.add(items);
    if (items.isNotEmpty) {
      mediaItem.add(items.first);
    }
  }

  final _p = _FakeResizePlayer();

  @override
  PolyPlayerView get player => _p;

  @override
  RoomLink? room;

  @override
  int windowStart = 0;

  @override
  int get globalIndex => 0;

  @override
  List<Track> get queueFromWindow => tracks;

  @override
  List<Track> tracks;

  @override
  Track? get current => tracks.isEmpty ? null : tracks.first;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<bool> fast = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(1.0);

  @override
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);

  @override
  DateTime? sleepAt;

  @override
  int? sleepAfterTracks;

  @override
  int fadeSec = 0;

  @override
  bool isWave = false;

  @override
  String? loopKey;

  @override
  bool loopOn(Track t) => false;

  @override
  Future<void> toggleShuffle() async => shuffleOn.value = !shuffleOn.value;

  @override
  Future<void> toggleMute() async => muted.value = !muted.value;

  @override
  Future<void> setMasterVolume(double v) async =>
      masterVolume.value = v.clamp(0.0, 1.0);

  @override
  Future<void> seek(Duration position) async {}

  Future<void> disposeForTest() async {
    shuffleOn.dispose();
    fast.dispose();
    masterVolume.dispose();
    muted.dispose();
    await _p.closeStreams();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSidebarCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<(String key, String value)> settingWrites = [];
  List<PlaylistInfo>? playlistsOverride;

  static const Track sampleTrackA = Track(
    source: 'soundcloud',
    id: 'resize-track-1',
    title: 'Neon Boulevard (Extended Club Mix)',
    artist: 'Midnight Synthesizers Collective',
    artwork: null,
    durationSec: 210.0,
    url: 'http://127.0.0.1:0/resize-track-1',
  );

  static const Track sampleTrackB = Track(
    source: 'youtube',
    id: 'resize-track-2',
    title: 'Analog Horizon',
    artist: 'Poly Synth',
    artwork: null,
    durationSec: 184.0,
    url: 'http://127.0.0.1:0/resize-track-2',
  );

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async =>
      settings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    settings[key] = value;
    settingWrites.add((key, value));
  }

  @override
  Future<List<Track>> crateApiLibraryFavorites() async =>
      const [sampleTrackA, sampleTrackB];

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async => const [];

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      id == sampleTrackA.id;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      playlistsOverride ??
      const [
        PlaylistInfo(
          id: 'pl_resize_1',
          name: 'Very Long Playlist Name For Narrow Sidebar Testing',
          tracks: [sampleTrackA, sampleTrackB],
        ),
      ];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async =>
      const [sampleTrackA, sampleTrackB];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 7, hours: 0.8);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Poly Synth', 7)];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];

  @override
  Future<List<Track>> crateApiCoreRelated({
    required String source,
    required String id,
  }) async =>
      const [sampleTrackB];

  @override
  Future<Artist> crateApiCoreArtist({
    required String source,
    required String name,
    String? seedId,
  }) async =>
      Artist(
        name: name,
        avatar: 'https://example.com/artist_avatar.jpg',
        followers: '124500',
        tracks: const [sampleTrackA, sampleTrackB],
      );
}

void main() {
  late _FakeSidebarCore fakeCore;
  late _FakeResizeAudioHandler fakeAudio;
  late AnimationQuality prevAnimQuality;

  setUpAll(() {
    fakeCore = _FakeSidebarCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    prevAnimQuality = animQuality.value;
    animQuality.value = AnimationQuality.smooth;
    clearLyricsMemoryCache();
    fakeCore.settings.clear();
    fakeCore.settingWrites.clear();
    fakeCore.playlistsOverride = null;
    Api.instance.account.value = Account({
      'id': 42,
      'username': 'poly_desktop_tester',
      'display_name': 'Poly Desktop Tester',
      'tester': true,
    });
    appLang.value = 'ru';
    appGradient.value = const AppGradient();
    desktopUiZoom.value = 1.0;
    TileOrder.instance.resetForTest();
    WinPlatformService.instance.debugResetWindowState();
    fakeAudio = _FakeResizeAudioHandler(const [
      _FakeSidebarCore.sampleTrackA,
      _FakeSidebarCore.sampleTrackB,
    ]);
    audio = fakeAudio;
  });

  tearDown(() async {
    animQuality.value = prevAnimQuality;
    Api.instance.account.value = null;
    appLang.value = 'ru';
    appGradient.value = const AppGradient();
    desktopUiZoom.value = 1.0;
    TileOrder.instance.resetForTest();
    await WinPlatformService.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
    await fakeAudio.disposeForTest();
  });

  group('Desktop sidebar toggles, TickerMode recovery & nav hooks', () {
    test('DesktopNavController persists widths, hardens toggleSide, and exposes album/collection hooks', () async {
      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      expect(nav.navWidth, DesktopTokens.navWidth);
      expect(nav.sideWidth, DesktopTokens.sideWidth);

      // toggleSide(DesktopSideMode.none) when closed must open instead of no-op.
      nav.sideMode = DesktopSideMode.none;
      nav.lastOpenSideMode = DesktopSideMode.none;
      nav.toggleSide(DesktopSideMode.none);
      expect(nav.sideMode, DesktopSideMode.queue);
      expect(nav.lastOpenSideMode, DesktopSideMode.queue);

      // Toggling while open closes; toggling none again reopens lastOpenSideMode.
      nav.setSideMode(DesktopSideMode.lyrics);
      nav.toggleSide(DesktopSideMode.lyrics);
      expect(nav.sideMode, DesktopSideMode.none);
      nav.toggleSide(DesktopSideMode.none);
      expect(nav.sideMode, DesktopSideMode.lyrics);

      // Clamping & persistence for navWidth / sideWidth.
      nav.setNavWidth(999, persist: true);
      expect(nav.navWidth, DesktopTokens.navMaxWidth);
      nav.setSideWidth(100, persist: true);
      expect(nav.sideWidth, DesktopTokens.sideMinWidth);
      expect(fakeCore.settings['ui_desktop_nav_width'], '360.0');
      expect(fakeCore.settings['ui_desktop_side_width'], '260.0');

      final nav2 = DesktopNavController();
      addTearDown(nav2.dispose);
      await nav2.loadPersistedState();
      expect(nav2.navWidth, DesktopTokens.navMaxWidth);
      expect(nav2.sideWidth, DesktopTokens.sideMinWidth);

      nav2.resetNavWidth();
      nav2.resetSideWidth();
      expect(nav2.navWidth, DesktopTokens.navWidth);
      expect(nav2.sideWidth, DesktopTokens.sideWidth);

      // Album & collection navigation hooks.
      nav.selectTab(DesktopNavTab.library);
      nav.openAlbumView(_FakeSidebarCore.sampleTrackA);
      expect(nav.tab, DesktopNavTab.album);
      expect(nav.previousTab, DesktopNavTab.library);
      expect(nav.activeAlbumSeed, _FakeSidebarCore.sampleTrackA);
      nav.goBack();
      expect(nav.tab, DesktopNavTab.library);

      final collectionToken = <String, Object>{'id': 'wave-col-1'};
      nav.openCollectionView(collectionToken);
      expect(nav.tab, DesktopNavTab.collection);
      expect(nav.previousTab, DesktopNavTab.library);
      expect(nav.activeCollection, same(collectionToken));
      nav.goBack();
      expect(nav.tab, DesktopNavTab.library);
    });

    test('WinPlatformService clears stale hiddenToTray on visible or unfocused->focused state maps', () async {
      final winSvc = WinPlatformService.instance;
      await winSvc.debugHandleMethodCall(const MethodCall('onHiddenToTray'));
      expect(winSvc.hiddenToTray.value, isTrue);

      await winSvc.debugHandleMethodCall(
        const MethodCall('onWindowStateChanged', {
          'maximized': false,
          'minimized': false,
          'focused': true,
        }),
      );
      expect(winSvc.hiddenToTray.value, isFalse);
      expect(winSvc.isWindowVisible, isTrue);

      await winSvc.debugHandleMethodCall(const MethodCall('onHiddenToTray'));
      expect(winSvc.hiddenToTray.value, isTrue);
      await winSvc.debugHandleMethodCall(
        const MethodCall('onWindowStateChanged', {
          'maximized': false,
          'minimized': false,
          'focused': false,
          'visible': true,
        }),
      );
      expect(winSvc.hiddenToTray.value, isFalse);
    });

    testWidgets('DesktopCollapsibleSidePane snaps immediately when TickerMode is disabled', (tester) async {
      var open = true;
      var tickersEnabled = false;
      late StateSetter outerSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              outerSetState = setState;
              return TickerMode(
                enabled: tickersEnabled,
                child: Row(
                  children: [
                    DesktopCollapsibleSidePane(
                      open: open,
                      width: 240,
                      fromLeft: true,
                      child: const ColoredBox(
                        key: ValueKey('pane_body'),
                        color: Colors.blue,
                        child: SizedBox.expand(),
                      ),
                    ),
                    const Expanded(child: SizedBox.expand()),
                  ],
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('pane_body')), findsOneWidget);

      // Collapse while TickerMode is disabled -> must snap closed immediately.
      outerSetState(() => open = false);
      await tester.pump();
      expect(find.byKey(const ValueKey('pane_body')), findsNothing);

      // Re-open while TickerMode is disabled -> must snap open immediately.
      outerSetState(() => open = true);
      await tester.pump();
      expect(find.byKey(const ValueKey('pane_body')), findsOneWidget);

      // Enable tickers mid-life -> stays cleanly open with zero stuck state.
      outerSetState(() => tickersEnabled = true);
      await tester.pump();
      expect(find.byKey(const ValueKey('pane_body')), findsOneWidget);
    });

    testWidgets('Left sidebar single arrow & right panel button recover after hiddenToTray / TickerMode(enabled: false) without hover-peek', (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final winSvc = WinPlatformService.instance;
      TestGesture? hoverGesture;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // Top-bar TV/panel toggle and old Pin / double-arrow / hide-nav buttons are gone.
        expect(find.byTooltip('Очередь и текст'), findsNothing);
        expect(find.byTooltip('Скрыть боковую панель'), findsNothing);
        expect(find.byIcon(Icons.push_pin_outlined), findsNothing);
        expect(find.byIcon(Icons.push_pin_rounded), findsNothing);
        expect(
          find.byIcon(Icons.keyboard_double_arrow_left_rounded),
          findsNothing,
        );
        expect(
          find.byIcon(Icons.keyboard_double_arrow_right_rounded),
          findsNothing,
        );

        final toggleFinder =
            find.byKey(const ValueKey('desktop_sidebar_collapse_toggle'));
        expect(toggleFinder, findsOneWidget);
        expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);
        expect(find.byType(DesktopSidePanel), findsOneWidget);

        // Simulate stale hiddenToTray (mutes TickerMode inside DesktopShell).
        await winSvc.debugHandleMethodCall(const MethodCall('onHiddenToTray'));
        await tester.pump();
        expect(winSvc.hiddenToTray.value, isTrue);

        // Clicking single chevron arrow clears stale hiddenToTray AND collapses to miniature rail.
        // Collapsed rail hides any '>' chevron and turns the Eye-Star logo into the expand trigger.
        await tester.tap(toggleFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(winSvc.hiddenToTray.value, isFalse);
        expect(find.text('Poly Music'), findsNothing);
        expect(
          find.descendant(
            of: find.byType(DesktopCollapsibleSidePane).first,
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(DesktopCollapsibleSidePane).first,
            matching: find.byIcon(Icons.chevron_left_rounded),
          ),
          findsNothing,
        );
        final logoExpandFinder =
            find.byKey(const ValueKey('desktop_sidebar_logo_expand'));
        expect(logoExpandFinder, findsOneWidget);
        expect(
          find.descendant(
            of: logoExpandFinder,
            matching: find.byType(PolyStarburstMark),
          ),
          findsOneWidget,
        );
        expect(find.byTooltip('Развернуть панель'), findsOneWidget);
        expect(
          tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width -
              DesktopTokens.shellGap,
          closeTo(DesktopTokens.navCompactWidth, 0.5),
        );
        expect(fakeCore.settings['ui_desktop_rail_collapsed'], '1');

        // Hovering over the collapsed miniature rail MUST NOT auto-expand it.
        hoverGesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hoverGesture.addPointer(location: const Offset(24, 160));
        await tester.pump();
        await hoverGesture.moveTo(const Offset(36, 180));
        await tester.pump(const Duration(milliseconds: 320));
        expect(find.text('Poly Music'), findsNothing);
        expect(
          tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width -
              DesktopTokens.shellGap,
          closeTo(DesktopTokens.navCompactWidth, 0.5),
        );

        // Simulate stale windowMinimized too before expanding left sidebar via clicking the Eye-Star logo.
        winSvc.windowMinimized.value = true;
        await tester.pump();
        await tester.tap(logoExpandFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(winSvc.windowMinimized.value, isFalse);
        expect(find.text('Poly Music'), findsOneWidget);
        expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);
        expect(logoExpandFinder, findsNothing);
        expect(fakeCore.settings['ui_desktop_rail_collapsed'], '0');

        // Moving mouse outside expanded sidebar MUST NOT auto-collapse it.
        await hoverGesture.moveTo(const Offset(900, 400));
        await tester.pump(const Duration(milliseconds: 320));
        expect(find.text('Poly Music'), findsOneWidget);

        // Programmatic navHidden shows clean chevron_right_rounded restore button in top bar.
        final navCtrl =
            DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;
        navCtrl.setNavHidden(true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(find.byTooltip('Показать боковую панель'), findsOneWidget);
        await tester.tap(find.byTooltip('Показать боковую панель'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(find.byTooltip('Показать боковую панель'), findsNothing);
        expect(find.text('Poly Music'), findsOneWidget);

        // Simulate stale hiddenToTray before toggling right sidebar via bottom-bar «Очередь».
        await winSvc.debugHandleMethodCall(const MethodCall('onHiddenToTray'));
        await tester.pump();
        await tester.tap(find.byTooltip('Очередь'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(winSvc.hiddenToTray.value, isFalse);
        expect(find.byType(DesktopSidePanel), findsNothing);

        // Re-open right sidebar while TickerMode was muted.
        await winSvc.debugHandleMethodCall(const MethodCall('onHiddenToTray'));
        await tester.pump();
        await tester.tap(find.byTooltip('Очередь'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(find.byType(DesktopSidePanel), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      } finally {
        if (hoverGesture != null) {
          await hoverGesture.removePointer();
        }
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('Left sidebar single arrow toggles cleanly in compact window width (< 1040px) without hover-peek', (tester) async {
      tester.view.physicalSize = const Size(960, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = errors.add;
      TestGesture? hoverGesture;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // Compact width starts collapsed into miniature rail with clickable Eye-Star logo (no '>' arrow) and no resizer.
        final toggleFinder =
            find.byKey(const ValueKey('desktop_sidebar_collapse_toggle'));
        final logoExpandFinder =
            find.byKey(const ValueKey('desktop_sidebar_logo_expand'));
        expect(find.text('Poly Music'), findsNothing);
        expect(toggleFinder, findsOneWidget);
        expect(logoExpandFinder, findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(DesktopCollapsibleSidePane).first,
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsNothing,
        );
        expect(find.byTooltip('Развернуть панель'), findsOneWidget);
        expect(find.byKey(const ValueKey('desktop_nav_resizer')), findsNothing);

        // Hovering does not auto-expand in narrow width either.
        hoverGesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hoverGesture.addPointer(location: const Offset(28, 180));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Poly Music'), findsNothing);

        // Clicking Eye-Star logo expands cleanly; clicking chevron left collapses back to logo-only rail.
        await tester.tap(logoExpandFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(find.text('Poly Music'), findsOneWidget);
        expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);
        expect(logoExpandFinder, findsNothing);

        await tester.tap(toggleFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(find.text('Poly Music'), findsNothing);
        expect(logoExpandFinder, findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(DesktopCollapsibleSidePane).first,
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsNothing,
        );
        expect(find.byTooltip('Развернуть панель'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      } finally {
        if (hoverGesture != null) {
          await hoverGesture.removePointer();
        }
        FlutterError.onError = prevOnError;
        debugDefaultTargetPlatformOverride = null;
      }

      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );
    });

    testWidgets('Sidebar removes Profile/Feedback, keeps Together, moves Favorites into Playlists, and bottom card opens Profile', (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = errors.add;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: resolveAppTheme(
              presetId: flowDarkPresetId,
              accentId: themeAccent.value,
            ),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // Removed nav items are absent; Together stays in sidebar.
        expect(find.text('Профиль'), findsNothing);
        expect(find.text('Обратная связь'), findsNothing);
        expect(find.text('Слушать вместе'), findsOneWidget);
        expect(find.byTooltip('Очередь и текст'), findsNothing);

        // «Любимое» sits below «ПЛЕЙЛИСТЫ» header inside the playlists section.
        final plHeaderY = tester
            .getTopLeft(find.byKey(const ValueKey('desktop_playlists_header')))
            .dy;
        final favRowY = tester.getTopLeft(find.text('Любимое').first).dy;
        expect(favRowY, greaterThan(plHeaderY));

        // Clicking «Любимое» inside playlists opens Favorites.
        final navCtrl =
            DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;
        await tester.tap(find.text('Любимое').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(navCtrl.tab, DesktopNavTab.favorites);

        // Clicking bottom-left account card opens Profile (NOT Account).
        await tester.tap(find.byKey(const ValueKey('desktop_me_card')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        expect(navCtrl.tab, DesktopNavTab.profile);
        expect(find.byType(DesktopProfileView), findsOneWidget);
        expect(find.byType(DesktopAccountView), findsNothing);

        // Account tab remains wired for Profile header menu navigation.
        navCtrl.selectTab(DesktopNavTab.account);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(DesktopAccountView), findsOneWidget);

        // Collapsed miniature rail still exposes clickable «Любимое» and playlist icons,
        // and smooth frame-by-frame collapse/expand animations have zero RenderFlex overflows.
        await tester.tap(
          find.byKey(const ValueKey('desktop_sidebar_collapse_toggle')),
        );
        for (var i = 0; i < 18; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(find.byTooltip('Любимое'), findsOneWidget);
        await tester.tap(find.byTooltip('Любимое'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(navCtrl.tab, DesktopNavTab.favorites);

        // Smooth frame-by-frame re-expand also has zero RenderFlex overflows.
        await tester.tap(
          find.byKey(const ValueKey('desktop_sidebar_collapse_toggle')),
        );
        for (var i = 0; i < 18; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(find.text('Poly Music'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      } finally {
        FlutterError.onError = prevOnError;
        debugDefaultTargetPlatformOverride = null;
      }

      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );
    });

    testWidgets('Playlists hover menu supports Edit (pin + reorder persistence) and Expand/Collapse full column', (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      fakeCore.playlistsOverride = const [
        PlaylistInfo(
          id: 'pl_alpha',
          name: 'Night Drive',
          tracks: [_FakeSidebarCore.sampleTrackA],
        ),
        PlaylistInfo(
          id: 'pl_beta',
          name: 'Late Synth',
          tracks: [
            _FakeSidebarCore.sampleTrackA,
            _FakeSidebarCore.sampleTrackB,
          ],
        ),
      ];

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = errors.add;
      TestGesture? hoverGesture;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: resolveAppTheme(
              presetId: flowDarkPresetId,
              accentId: themeAccent.value,
            ),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final headerFinder =
            find.byKey(const ValueKey('desktop_playlists_header'));
        final menuBtnFinder =
            find.byKey(const ValueKey('desktop_playlists_header_menu'));
        expect(headerFinder, findsOneWidget);
        // Header ⋯ button is hidden before hover.
        expect(menuBtnFinder, findsNothing);

        // Hover playlists header -> ⋯ button appears.
        hoverGesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hoverGesture.addPointer(location: const Offset(400, 400));
        await tester.pump();
        await hoverGesture.moveTo(tester.getCenter(headerFinder));
        await tester.pump();
        expect(menuBtnFinder, findsOneWidget);

        // Open ⋯ popup menu -> shows «Изменить» and «Развернуть».
        await tester.tap(menuBtnFinder);
        await tester.pumpAndSettle();
        expect(find.text('Изменить'), findsOneWidget);
        expect(find.text('Развернуть'), findsOneWidget);

        // Enter edit mode via «Изменить».
        await tester.tap(find.text('Изменить'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('desktop_playlists_done_btn')),
          findsOneWidget,
        );
        expect(find.text('Готово'), findsOneWidget);

        // Initial order: Любимое < Night Drive < Late Synth.
        double rowY(String id) => tester
            .getTopLeft(find.byKey(ValueKey<String>('sidebar_pl_edit_$id')))
            .dy;
        expect(rowY('__favorites__'), lessThan(rowY('pl_alpha')));
        expect(rowY('pl_alpha'), lessThan(rowY('pl_beta')));

        // Pin «Late Synth» -> jumps above «Любимое» and persists.
        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_pl_pin_pl_beta')),
        );
        await tester.pumpAndSettle();
        expect(rowY('pl_beta'), lessThan(rowY('__favorites__')));
        expect(rowY('__favorites__'), lessThan(rowY('pl_alpha')));
        final pinnedSaved = (jsonDecode(
          fakeCore.settings['desktop_pinned_playlists_v1']!,
        ) as List)
            .cast<String>();
        expect(pinnedSaved, contains('pl_beta'));

        // Drag unpinned «Night Drive» above «Любимое» (staying below pinned «Late Synth»).
        final dragStart = tester.getCenter(
          find.byKey(const ValueKey<String>('sidebar_pl_drag_pl_alpha')),
        );
        final dragGesture = await tester.startGesture(
          dragStart,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        for (var step = 0; step < 4; step++) {
          await dragGesture.moveBy(const Offset(0, -10));
          await tester.pump(const Duration(milliseconds: 40));
        }
        await dragGesture.up();
        await tester.pumpAndSettle();

        expect(rowY('pl_beta'), lessThan(rowY('pl_alpha')));
        expect(rowY('pl_alpha'), lessThan(rowY('__favorites__')));
        final orderSaved = (jsonDecode(
          fakeCore.settings['desktop_playlist_order_v1']!,
        ) as List)
            .cast<String>();
        expect(orderSaved, ['pl_beta', 'pl_alpha', '__favorites__']);

        // Also drag «Night Drive» back down below «Любимое» and back up to verify
        // both directions work cleanly with onReorderItem.
        final dragDownStart = tester.getCenter(
          find.byKey(const ValueKey<String>('sidebar_pl_drag_pl_alpha')),
        );
        final dragDown = await tester.startGesture(
          dragDownStart,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        for (var step = 0; step < 4; step++) {
          await dragDown.moveBy(const Offset(0, 10));
          await tester.pump(const Duration(milliseconds: 40));
        }
        await dragDown.up();
        await tester.pumpAndSettle();
        expect(rowY('__favorites__'), lessThan(rowY('pl_alpha')));

        final dragUpAgain = await tester.startGesture(
          tester.getCenter(
            find.byKey(const ValueKey<String>('sidebar_pl_drag_pl_alpha')),
          ),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        for (var step = 0; step < 4; step++) {
          await dragUpAgain.moveBy(const Offset(0, -10));
          await tester.pump(const Duration(milliseconds: 40));
        }
        await dragUpAgain.up();
        await tester.pumpAndSettle();
        expect(rowY('pl_beta'), lessThan(rowY('pl_alpha')));
        expect(rowY('pl_alpha'), lessThan(rowY('__favorites__')));

        // Exit edit mode via «Готово».
        await tester.tap(
          find.byKey(const ValueKey('desktop_playlists_done_btn')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('desktop_playlists_done_btn')),
          findsNothing,
        );
        // Pinned indicator stays visible on pinned playlist.
        expect(find.byIcon(Icons.push_pin_rounded), findsOneWidget);

        // Hover header again and click «Развернуть» -> expands playlists to full column!
        await hoverGesture.moveTo(const Offset(500, 500));
        await tester.pump();
        await hoverGesture.moveTo(tester.getCenter(headerFinder));
        await tester.pump();
        await tester.tap(menuBtnFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Развернуть'));
        await tester.pumpAndSettle();

        // Top nav items hidden while playlists fill column; «Свернуть» button at top.
        expect(find.text('Главная'), findsNothing);
        expect(find.text('Медиатека'), findsNothing);
        expect(find.text('Слушать вместе'), findsNothing);
        expect(
          find.byKey(const ValueKey('desktop_playlists_collapse_btn')),
          findsOneWidget,
        );
        expect(find.text('Любимое'), findsOneWidget);
        expect(find.text('Late Synth'), findsOneWidget);
        expect(find.text('Night Drive'), findsOneWidget);

        // Entering Edit mode while playlists are expanded works cleanly too.
        await tester.tap(menuBtnFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Изменить'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('desktop_playlists_done_btn')),
          findsOneWidget,
        );
        expect(find.text('ПЛЕЙЛИСТЫ'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('desktop_playlists_done_btn')),
        );
        await tester.pumpAndSettle();

        // Click «Свернуть» -> normal sidebar layout returns cleanly.
        await tester.tap(
          find.byKey(const ValueKey('desktop_playlists_collapse_btn')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Главная'), findsOneWidget);
        expect(find.text('Медиатека'), findsOneWidget);
        expect(find.text('Слушать вместе'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('desktop_playlists_collapse_btn')),
          findsNothing,
        );

        // Remount fresh DesktopShell -> persisted pin & order restored!
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpWidget(
          MaterialApp(
            theme: resolveAppTheme(
              presetId: flowLightPresetId,
              accentId: themeAccent.value,
            ),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final betaY = tester.getTopLeft(find.text('Late Synth')).dy;
        final alphaY = tester.getTopLeft(find.text('Night Drive')).dy;
        final favY = tester.getTopLeft(find.text('Любимое')).dy;
        expect(betaY, lessThan(alphaY));
        expect(alphaY, lessThan(favY));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      } finally {
        if (hoverGesture != null) {
          await hoverGesture.removePointer();
        }
        FlutterError.onError = prevOnError;
        debugDefaultTargetPlatformOverride = null;
      }

      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );
    });
  });

  group('Mouse-draggable column resizing & adaptive DesktopSidePanel', () {
    testWidgets('Dragging left column resizer resizes within clamped bounds, persists on release, and double-click resets', (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = errors.add;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final navResizer = find.byKey(const ValueKey('desktop_nav_resizer'));
        expect(navResizer, findsOneWidget);

        final navCtrl =
            DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;
        expect(navCtrl.navWidth, DesktopTokens.navWidth);

        double leftPaneWidth() =>
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width -
            DesktopTokens.shellGap;
        expect(leftPaneWidth(), closeTo(DesktopTokens.navWidth, 0.5));

        // Drag right by +64px with a real mouse pointer.
        fakeCore.settingWrites.clear();
        final drag1 = await tester.startGesture(
          tester.getCenter(navResizer),
          kind: PointerDeviceKind.mouse,
        );
        await drag1.moveBy(const Offset(32, 0));
        await tester.pump();
        await drag1.moveBy(const Offset(32, 0));
        await tester.pump();
        // Should not have written SQLite during drag frames.
        expect(
          fakeCore.settingWrites
              .where((w) => w.$1 == 'ui_desktop_nav_width'),
          isEmpty,
        );
        await drag1.up();
        await tester.pump();

        expect(navCtrl.navWidth, closeTo(DesktopTokens.navWidth + 64.0, 2.5));
        expect(leftPaneWidth(), closeTo(navCtrl.navWidth, 0.5));
        expect(
          fakeCore.settingWrites
              .where((w) => w.$1 == 'ui_desktop_nav_width')
              .length,
          1,
        );

        // Drag far right -> clamps to navMaxWidth (360).
        final dragMax = await tester.startGesture(
          tester.getCenter(navResizer),
          kind: PointerDeviceKind.mouse,
        );
        await dragMax.moveBy(const Offset(400, 0));
        await tester.pump();
        await dragMax.up();
        await tester.pump();
        expect(navCtrl.navWidth, closeTo(DesktopTokens.navMaxWidth, 0.5));
        expect(leftPaneWidth(), closeTo(DesktopTokens.navMaxWidth, 0.5));

        // Drag far left -> clamps to navMinWidth (180) with zero RenderFlex overflow.
        final dragMin = await tester.startGesture(
          tester.getCenter(navResizer),
          kind: PointerDeviceKind.mouse,
        );
        await dragMin.moveBy(const Offset(-400, 0));
        await tester.pump();
        await dragMin.up();
        await tester.pump();
        expect(navCtrl.navWidth, closeTo(DesktopTokens.navMinWidth, 0.5));
        expect(leftPaneWidth(), closeTo(DesktopTokens.navMinWidth, 0.5));

        // Double-click resizer resets back to DesktopTokens.navWidth (236).
        final center = tester.getCenter(navResizer);
        await tester.tapAt(center);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(center);
        await tester.pump(const Duration(milliseconds: 300));
        expect(navCtrl.navWidth, closeTo(DesktopTokens.navWidth, 0.5));
        expect(leftPaneWidth(), closeTo(DesktopTokens.navWidth, 0.5));
        expect(fakeCore.settings['ui_desktop_nav_width'], '236.0');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      } finally {
        FlutterError.onError = prevOnError;
        debugDefaultTargetPlatformOverride = null;
      }

      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );
    });

    testWidgets('Dragging right column resizer resizes within clamped bounds, reserves >=460px main pane, and double-click resets', (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = errors.add;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final sideResizer = find.byKey(const ValueKey('desktop_side_resizer'));
        expect(sideResizer, findsOneWidget);

        final navCtrl =
            DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;
        expect(navCtrl.sideWidth, DesktopTokens.sideWidth);
        expect(
          tester.getSize(find.byType(DesktopSidePanel)).width,
          closeTo(DesktopTokens.sideWidth, 0.5),
        );

        // Drag left (-70px) increases right sidebar width by ~70px.
        fakeCore.settingWrites.clear();
        final dragGrow = await tester.startGesture(
          tester.getCenter(sideResizer),
          kind: PointerDeviceKind.mouse,
        );
        await dragGrow.moveBy(const Offset(-35, 0));
        await tester.pump();
        await dragGrow.moveBy(const Offset(-35, 0));
        await tester.pump();
        expect(
          fakeCore.settingWrites
              .where((w) => w.$1 == 'ui_desktop_side_width'),
          isEmpty,
        );
        await dragGrow.up();
        await tester.pump();

        expect(navCtrl.sideWidth, closeTo(DesktopTokens.sideWidth + 70.0, 2.5));
        expect(
          tester.getSize(find.byType(DesktopSidePanel)).width,
          closeTo(navCtrl.sideWidth, 0.5),
        );
        expect(
          fakeCore.settingWrites
              .where((w) => w.$1 == 'ui_desktop_side_width')
              .length,
          1,
        );

        // Widen left sidebar to max (360), then drag right sidebar far left ->
        // must clamp so center main pane stays >= 460px!
        navCtrl.setNavWidth(DesktopTokens.navMaxWidth);
        await tester.pump();
        final dragMax = await tester.startGesture(
          tester.getCenter(sideResizer),
          kind: PointerDeviceKind.mouse,
        );
        await dragMax.moveBy(const Offset(-500, 0));
        await tester.pump();
        await dragMax.up();
        await tester.pump();

        final leftW =
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width;
        final rightW =
            tester.getSize(find.byType(DesktopCollapsibleSidePane).last).width;
        final mainW = 1280.0 - DesktopTokens.shellPadding * 2 - leftW - rightW;
        expect(mainW, greaterThanOrEqualTo(460.0 - 0.5));
        expect(navCtrl.sideWidth, lessThanOrEqualTo(DesktopTokens.sideMaxWidth));

        // Drag far right -> clamps to sideMinWidth (260) with zero overflows.
        final dragMin = await tester.startGesture(
          tester.getCenter(sideResizer),
          kind: PointerDeviceKind.mouse,
        );
        await dragMin.moveBy(const Offset(500, 0));
        await tester.pump();
        await dragMin.up();
        await tester.pump();
        expect(navCtrl.sideWidth, closeTo(DesktopTokens.sideMinWidth, 0.5));
        expect(
          tester.getSize(find.byType(DesktopSidePanel)).width,
          closeTo(DesktopTokens.sideMinWidth, 0.5),
        );

        // Double-click resizer resets back to DesktopTokens.sideWidth (340).
        final center = tester.getCenter(sideResizer);
        await tester.tapAt(center);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(center);
        await tester.pump(const Duration(milliseconds: 300));
        expect(navCtrl.sideWidth, closeTo(DesktopTokens.sideWidth, 0.5));
        expect(
          tester.getSize(find.byType(DesktopSidePanel)).width,
          closeTo(DesktopTokens.sideWidth, 0.5),
        );
        expect(fakeCore.settings['ui_desktop_side_width'], '340.0');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      } finally {
        FlutterError.onError = prevOnError;
        debugDefaultTargetPlatformOverride = null;
      }

      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );
    });

    testWidgets('DesktopSidePanel renders all tabs with zero RenderFlex overflows at 260px and 520px', (tester) async {
      const track = _FakeSidebarCore.sampleTrackA;
      seedLyricsMemoryCache(track, (
        const LyricsData(
          plain: 'First neon line in the dark\nSecond line rolling through the synth',
          synced: [
            LyricLine(timeSec: 4.0, text: 'First neon line in the dark'),
            LyricLine(
              timeSec: 12.0,
              text: 'Second line rolling through the synth',
            ),
          ],
          provider: 'lrclib',
        ),
        'LRCLIB',
      ));
      await setLyricsOffset(lyricsTrackKey(track), -1.5);

      final nav = DesktopNavController()..sideMode = DesktopSideMode.queue;
      addTearDown(nav.dispose);

      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = errors.add;
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;

      try {
        for (final width in const [260.0, 340.0, 520.0]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: width,
                    height: 700,
                    child: DesktopSidePanel(nav: nav),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));

          expect(
            tester.getSize(find.byType(DesktopSidePanel)).width,
            closeTo(width, 0.5),
          );

          // Centered Далее · Текст · Похожие tabs breathe generously when width allows.
          final daleeRect = tester.getRect(find.text('Далее').first);
          final tekstRect = tester.getRect(find.text('Текст'));
          final pohozhieRect = tester.getRect(find.text('Похожие'));
          final gap1 = tekstRect.left - daleeRect.right;
          final gap2 = pohozhieRect.left - tekstRect.right;
          if (width >= 340.0) {
            expect(gap1, greaterThanOrEqualTo(32.0));
            expect(gap2, greaterThanOrEqualTo(32.0));
          } else {
            expect(gap1, greaterThanOrEqualTo(16.0));
            expect(gap2, greaterThanOrEqualTo(16.0));
          }

          // Queue tab renders cleanly.
          expect(find.text('Neon Boulevard (Extended Club Mix)'), findsOneWidget);

          // Lyrics tab (with synced offset badge active!) renders cleanly with discreet bottom-right control
          // and WITHOUT the clunky permanent top sync/provider header bar.
          nav.setSideMode(DesktopSideMode.lyrics);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));
          expect(find.text('First neon line in the dark'), findsOneWidget);
          expect(find.text('Синхронизировано · LRCLIB'), findsNothing);
          expect(find.text('−0,5 с'), findsNothing);
          expect(find.text('+0,5 с'), findsNothing);
          expect(
            find.byKey(const ValueKey('desktop_lyrics_options_btn')),
            findsOneWidget,
          );
          expect(find.text('−1,5 с'), findsOneWidget);

          // Related tab renders cleanly.
          nav.setSideMode(DesktopSideMode.related);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));
          expect(find.text('Analog Horizon'), findsOneWidget);

          nav.setSideMode(DesktopSideMode.queue);
          await tester.pump();
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      } finally {
        FlutterError.onError = prevOnError;
        debugDefaultTargetPlatformOverride = null;
      }

      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );
    });
  });

  group('4 targeted UI/UX fixes (updates focus, clean album rows, discreet lyrics menu, borderless artist hero)', () {
    testWidgets('Fix 1: openSettingsUpdates jumps straight to Settings tab 4 («О приложении») and Mobile SettingsPage accepts focusUpdates', (tester) async {
      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      var notifications = 0;
      nav.addListener(() => notifications++);

      nav.selectTab(DesktopNavTab.library);
      expect(nav.settingsTab, 0);
      expect(nav.settingsFocusUpdateSeq, 0);

      nav.openSettingsUpdates();
      expect(nav.tab, DesktopNavTab.settings);
      expect(nav.previousTab, DesktopNavTab.library);
      expect(nav.settingsTab, 4);
      expect(nav.settingsFocusUpdateSeq, 1);
      expect(nav.fullscreenPlayer, isFalse);
      expect(nav.playerSideOpen, isFalse);
      expect(nav.activePlaylistId, isNull);

      // Calling openSettingsUpdates again while already on Settings ALWAYS notifies listeners & increments seq.
      final prevNotifs = notifications;
      nav.openSettingsUpdates();
      expect(nav.settingsFocusUpdateSeq, 2);
      expect(notifications, greaterThan(prevNotifs));

      // Mount DesktopSettingsView after openSettingsUpdates() -> starts immediately on tab 4
      // and scrolls the Update («О ПРИЛОЖЕНИИ») card into view!
      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: Scaffold(body: DesktopSettingsView(nav: nav)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('О ПРИЛОЖЕНИИ'), findsOneWidget);
      expect(find.text('Проверить обновления'), findsOneWidget);
      final scrollAfterInit = tester
          .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .controller!;
      expect(scrollAfterInit.offset, greaterThan(0.0));

      // Scroll back up, switch to tab 0 manually, then fire openSettingsUpdates() while mounted
      // -> snaps straight back to tab 4 and scrolls to «О ПРИЛОЖЕНИИ».
      await tester.ensureVisible(find.text('Интерфейс'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Интерфейс'));
      await tester.pumpAndSettle();
      expect(nav.settingsTab, 0);
      expect(find.text('О ПРИЛОЖЕНИИ'), findsNothing);

      nav.openSettingsUpdates();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(nav.settingsTab, 4);
      expect(find.text('О ПРИЛОЖЕНИИ'), findsOneWidget);
      expect(scrollAfterInit.offset, greaterThan(0.0));

      // Clean unmount cancels highlight/focus timers cleanly.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // Mobile SettingsPage(focusUpdates: true) renders cleanly.
      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: const SettingsPage(focusUpdates: true),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(SettingsPage), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('Fix 2: DesktopAlbumView hides repeated album cover per row when all tracks share album.artwork, keeps art when distinct', (tester) async {
      clearTrackAlbumCache();
      addTearDown(clearTrackAlbumCache);

      const sharedCover = 'https://example.com/album_cover.jpg';
      const distinctCover = 'https://example.com/track2_distinct.jpg';
      const seed = Track(
        source: 'youtube',
        id: 'alb-t1',
        title: 'Track One',
        artist: 'FACE',
        artwork: sharedCover,
        durationSec: 185.0,
        url: 'http://127.0.0.1:0/alb-t1',
      );
      const t2Same = Track(
        source: 'youtube',
        id: 'alb-t2',
        title: 'Track Two',
        artist: 'FACE',
        artwork: sharedCover,
        durationSec: 192.0,
        url: 'http://127.0.0.1:0/alb-t2',
      );
      const t2Distinct = Track(
        source: 'soundcloud',
        id: 'alb-t2-d',
        title: 'Track Two Distinct',
        artist: 'FACE',
        artwork: distinctCover,
        durationSec: 192.0,
        url: 'http://127.0.0.1:0/alb-t2-d',
      );

      const uniformAlbum = AlbumData(
        id: 'alb-1',
        source: 'youtube',
        title: 'Uniform Studio Album',
        artist: 'FACE',
        artwork: sharedCover,
        year: 2021,
        tracks: [seed, t2Same],
      );
      expect(uniformAlbum.hasDistinctTrackArt, isFalse);

      seedTrackAlbumCache(seed, uniformAlbum);
      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: Scaffold(
            body: DesktopAlbumView(nav: nav, seedTrack: seed),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('Uniform Studio Album'), findsOneWidget);
      expect(find.text('Track One'), findsOneWidget);
      expect(find.text('Track Two'), findsOneWidget);
      // In widget tests `_canLoadArtUrl` is false, so `_DesktopTrackRow` with `showArt: true`
      // renders `Icons.music_note_rounded` placeholder tiles; with `showArt: false`, zero!
      expect(find.byIcon(Icons.music_note_rounded), findsNothing);
      // Original Track objects still retain their real artwork URL untouched!
      expect(uniformAlbum.tracks[0].artwork, sharedCover);
      expect(uniformAlbum.tracks[1].artwork, sharedCover);

      // Now seed a compilation / SoundCloud set with distinct per-track covers.
      const distinctAlbum = AlbumData(
        id: 'alb-2',
        source: 'soundcloud',
        title: 'Mixed Covers Set',
        artist: 'FACE',
        artwork: sharedCover,
        tracks: [seed, t2Distinct],
      );
      expect(distinctAlbum.hasDistinctTrackArt, isTrue);
      seedTrackAlbumCache(t2Distinct, distinctAlbum);

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: Scaffold(
            body: DesktopAlbumView(nav: nav, seedTrack: t2Distinct),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('Mixed Covers Set'), findsOneWidget);
      expect(find.byIcon(Icons.music_note_rounded), findsNWidgets(2));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('Fix 3: Discreet lyrics options menu exposes provider badge, sync controls, reset, and switch lyrics', (tester) async {
      const track = _FakeSidebarCore.sampleTrackA;
      seedLyricsMemoryCache(track, (
        const LyricsData(
          plain: 'Line 1\nLine 2',
          synced: [
            LyricLine(timeSec: 4.0, text: 'Line 1'),
            LyricLine(timeSec: 12.0, text: 'Line 2'),
          ],
          provider: 'lrclib',
        ),
        'LRCLIB',
      ));
      await setLyricsOffset(lyricsTrackKey(track), 0.0);

      final nav = DesktopNavController()..sideMode = DesktopSideMode.lyrics;
      addTearDown(nav.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: Scaffold(
            body: SizedBox(
              width: 340,
              height: 620,
              child: DesktopSidePanel(nav: nav),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      // Zero offset: no top banner and no offset pill cluttering the view.
      expect(find.text('Line 1'), findsOneWidget);
      expect(find.text('Синхронизировано · LRCLIB'), findsNothing);
      expect(find.text('−0,5 с'), findsNothing);
      expect(find.text('+0,5 с'), findsNothing);

      // Tap discreet ⋯ button -> menu shows provider badge, sync controls & switch lyrics.
      await tester.tap(find.byKey(const ValueKey('desktop_lyrics_options_btn')));
      await tester.pumpAndSettle();
      expect(find.text('Синхронизировано · LRCLIB'), findsOneWidget);
      expect(find.text('Раньше на 0,5 с'), findsOneWidget);
      expect(find.text('Позже на 0,5 с'), findsOneWidget);
      expect(find.text('Другой текст'), findsOneWidget);
      expect(find.text('Сбросить сдвиг'), findsNothing);

      // Select «Раньше на 0,5 с» -> offset becomes -0.5 and compact pill appears.
      await tester.tap(find.text('Раньше на 0,5 с'));
      await tester.pumpAndSettle();
      expect(peekLyricsOffset(lyricsTrackKey(track)), closeTo(-0.5, 0.01));
      expect(find.text('−0,5 с'), findsOneWidget);

      // Open menu again -> «Сбросить сдвиг» now appears and resets offset back to 0.0.
      await tester.tap(find.byKey(const ValueKey('desktop_lyrics_options_btn')));
      await tester.pumpAndSettle();
      expect(find.text('Сбросить сдвиг'), findsOneWidget);
      await tester.tap(find.text('Сбросить сдвиг'));
      await tester.pumpAndSettle();
      expect(peekLyricsOffset(lyricsTrackKey(track)), closeTo(0.0, 0.01));
      expect(find.text('−0,5 с'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('Fix 4: DesktopArtistView renders borderless Artist Hero without SoftBlurredCover at wide & compact widths', (tester) async {
      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = errors.add;

      try {
        for (final width in const [920.0, 460.0]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(
                body: SizedBox(
                  width: width,
                  height: 760,
                  child: DesktopArtistView(
                    nav: nav,
                    artistName: 'FACE',
                    source: 'youtube',
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(find.byType(SoftBlurredCover), findsNothing);
          expect(find.text('ИСПОЛНИТЕЛЬ'), findsOneWidget);
          expect(find.text('FACE'), findsOneWidget);
          expect(find.textContaining('подписчиков'), findsOneWidget);
          expect(find.byTooltip('Слушать'), findsOneWidget);
          expect(find.byTooltip('Перемешать'), findsOneWidget);
          expect(find.text('SoundCloud'), findsOneWidget);
          expect(find.text('YouTube'), findsOneWidget);
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      } finally {
        FlutterError.onError = prevOnError;
      }

      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );
    });
  });
}
