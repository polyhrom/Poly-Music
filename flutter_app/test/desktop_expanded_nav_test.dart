import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/desktop_home_view.dart';
import 'package:poly_music/desktop/desktop_motion.dart';
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/smart_wave.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/web_core.dart';

class _FakePlayer implements AudioPlayer, PolyPlayerView {
  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration?>.broadcast();
  final _playCtrl = StreamController<bool>.broadcast();
  final _loopCtrl = StreamController<LoopMode>.broadcast();
  final _idxCtrl = StreamController<int?>.broadcast();

  @override
  Stream<Duration> get positionStream async* {
    yield const Duration(seconds: 18);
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
  Duration get position => const Duration(seconds: 18);

  @override
  Duration get bufferedPosition => const Duration(seconds: 90);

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

class _FakeAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _FakeAudioHandler(List<Track> list) : tracks = List<Track>.of(list) {
    final items = tracks.map(toItem).toList();
    queue.add(items);
    if (items.isNotEmpty) {
      mediaItem.add(items.first);
    }
  }

  final _p = _FakePlayer();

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

class _FakeExpandedNavCore extends WebRustCore {
  final Map<String, String> settings = {};
  int myWaveCalls = 0;
  List<Track> myWaveTracks = const [sampleTrackA, sampleTrackB];

  static const Track sampleTrackA = Track(
    source: 'soundcloud',
    id: 'exp-nav-1',
    title: 'Flow Matrix Drift',
    artist: 'Poly Synth',
    artwork: null,
    durationSec: 210.0,
    url: 'http://127.0.0.1:0/exp-nav-1',
  );

  static const Track sampleTrackB = Track(
    source: 'youtube',
    id: 'exp-nav-2',
    title: 'Paper Horizon',
    artist: 'Monochrome Unit',
    artwork: null,
    durationSec: 184.0,
    url: 'http://127.0.0.1:0/exp-nav-2',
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
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [
        PlaylistInfo(
          id: 'pl_exp_1',
          name: 'Night Drive',
          tracks: [sampleTrackA, sampleTrackB],
        ),
      ];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<String> crateApiLibrarySyncExport({required String key}) async => '';

  @override
  Future<List<Track>> crateApiLibraryMyWave() async {
    myWaveCalls++;
    return myWaveTracks;
  }

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 12, hours: 1.5);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Poly Synth', 12)];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];

  @override
  Future<List<Track>> crateApiCoreRelated({
    required String source,
    required String id,
  }) async =>
      const [sampleTrackB];
}

void main() {
  late _FakeExpandedNavCore fakeCore;
  late _FakeAudioHandler fakeAudio;
  late AnimationQuality prevAnimQuality;

  setUpAll(() {
    fakeCore = _FakeExpandedNavCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    prevAnimQuality = animQuality.value;
    animQuality.value = AnimationQuality.smooth;
    fakeCore.settings.clear();
    fakeCore.myWaveCalls = 0;
    fakeCore.myWaveTracks = const [
      _FakeExpandedNavCore.sampleTrackA,
      _FakeExpandedNavCore.sampleTrackB,
    ];
    waveMood.value = 0;
    waveCharacter.value = 0;
    waveDurationFilter.value = true;
    waveTrackBans.value = const [];
    Api.instance.account.value = Account({
      'id': 77,
      'username': 'poly_exp_tester',
      'display_name': 'Poly Exp Tester',
      'tester': true,
    });
    appLang.value = 'ru';
    appGradient.value = const AppGradient();
    desktopUiZoom.value = 1.0;
    TileOrder.instance.resetForTest();
    WinPlatformService.instance.debugResetWindowState();
    fakeAudio = _FakeAudioHandler(const [
      _FakeExpandedNavCore.sampleTrackA,
      _FakeExpandedNavCore.sampleTrackB,
    ]);
    audio = fakeAudio;
  });

  tearDown(() async {
    animQuality.value = prevAnimQuality;
    Api.instance.account.value = null;
    waveMood.value = 0;
    waveCharacter.value = 0;
    waveDurationFilter.value = true;
    waveTrackBans.value = const [];
    appLang.value = 'ru';
    appGradient.value = const AppGradient();
    desktopUiZoom.value = 1.0;
    TileOrder.instance.resetForTest();
    await WinPlatformService.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
    await fakeAudio.disposeForTest();
  });

  group('Desktop expanded player auto-hide left sidebar', () {
    test('DesktopNavController playerNavOpen toggles only in expanded player and resets on every navigation', () {
      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      expect(nav.playerNavOpen, isFalse);

      // Outside expanded player, setPlayerNavOpen(true) and togglePlayerNav() do not leak state.
      nav.setPlayerNavOpen(true);
      expect(nav.playerNavOpen, isFalse);
      nav.togglePlayerNav();
      expect(nav.playerNavOpen, isFalse);

      // Entering expanded player starts closed and allows toggling.
      nav.setFullscreenPlayer(true);
      expect(nav.tab, DesktopNavTab.player);
      expect(nav.fullscreenPlayer, isTrue);
      expect(nav.playerNavOpen, isFalse);

      nav.setPlayerNavOpen(true);
      expect(nav.playerNavOpen, isTrue);

      nav.togglePlayerNav();
      expect(nav.playerNavOpen, isFalse);

      nav.togglePlayerNav();
      expect(nav.playerNavOpen, isTrue);

      // Leaving expanded player resets playerNavOpen.
      nav.setFullscreenPlayer(false);
      expect(nav.playerNavOpen, isFalse);

      // Navigating via selectTab, openPlaylist, detail views, and goBack all reset playerNavOpen.
      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.selectTab(DesktopNavTab.player);
      expect(nav.playerNavOpen, isFalse);

      nav.setPlayerNavOpen(true);
      nav.selectTab(DesktopNavTab.search);
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.openPlaylist('pl_exp_1');
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.openUserProfileView('alice');
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.openArtistView('Poly Synth');
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.openSharedPlaylistView('share-code');
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.openAlbumView(_FakeExpandedNavCore.sampleTrackA);
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.openCollectionView({'id': 'col-1'});
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.openSettingsUpdates();
      expect(nav.playerNavOpen, isFalse);

      nav.setFullscreenPlayer(true);
      nav.setPlayerNavOpen(true);
      nav.goBack();
      expect(nav.playerNavOpen, isFalse);
    });

    testWidgets(
      'Normal sidebar visible; expanded player hides sidebar to 0 & shows >; tapping > opens sidebar; tapping < hides it; collapsing restores normal sidebar',
      (tester) async {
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

          // 1. Normal mode: sidebar is visible, reveal '>' button is absent.
          final revealFinder =
              find.byKey(const ValueKey('desktop_player_nav_reveal'));
          final collapseFinder =
              find.byKey(const ValueKey('desktop_sidebar_collapse_toggle'));
          expect(find.text('Poly Music'), findsOneWidget);
          expect(collapseFinder, findsOneWidget);
          expect(revealFinder, findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            greaterThan(200.0),
          );

          final navCtrl =
              DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;

          // 2. Expand track -> left sidebar hides completely to 0px and '>' reveal appears.
          navCtrl.setFullscreenPlayer(true);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));

          expect(navCtrl.tab, DesktopNavTab.player);
          expect(navCtrl.playerNavOpen, isFalse);
          expect(find.text('Poly Music'), findsNothing);
          expect(collapseFinder, findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            closeTo(0.0, 0.5),
          );
          expect(revealFinder, findsOneWidget);
          expect(
            find.descendant(
              of: revealFinder,
              matching: find.byIcon(Icons.chevron_right_rounded),
            ),
            findsOneWidget,
          );
          expect(find.byTooltip('Показать боковую панель'), findsOneWidget);

          // 3. Tap '>' -> full expanded sidebar slides out and '>' hides.
          await tester.tap(revealFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));

          expect(navCtrl.playerNavOpen, isTrue);
          expect(revealFinder, findsNothing);
          expect(find.text('Poly Music'), findsOneWidget);
          expect(collapseFinder, findsOneWidget);
          expect(
            find.descendant(
              of: collapseFinder,
              matching: find.byIcon(Icons.chevron_left_rounded),
            ),
            findsOneWidget,
          );
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            greaterThan(200.0),
          );

          // 4. Tap '<' inside sidebar -> hides sidebar cleanly back to 0px and re-shows '>'.
          await tester.tap(collapseFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));

          expect(navCtrl.playerNavOpen, isFalse);
          expect(find.text('Poly Music'), findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            closeTo(0.0, 0.5),
          );
          expect(revealFinder, findsOneWidget);

          // 5. Collapse expanded player -> restores normal sidebar cleanly.
          navCtrl.setFullscreenPlayer(false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));

          expect(navCtrl.fullscreenPlayer, isFalse);
          expect(navCtrl.playerNavOpen, isFalse);
          expect(revealFinder, findsNothing);
          expect(find.text('Poly Music'), findsOneWidget);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            greaterThan(200.0),
          );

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
      },
    );

    testWidgets(
      'Expanded player opens full sidebar even when normal railCollapsed is true, and restores icon rail on collapse',
      (tester) async {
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
                presetId: flowLightPresetId,
                accentId: themeAccent.value,
              ),
              home: const DesktopShell(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          final navCtrl =
              DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;
          final collapseFinder =
              find.byKey(const ValueKey('desktop_sidebar_collapse_toggle'));
          final logoExpandFinder =
              find.byKey(const ValueKey('desktop_sidebar_logo_expand'));
          final revealFinder =
              find.byKey(const ValueKey('desktop_player_nav_reveal'));

          // Collapse normal sidebar to compact icon rail (76px).
          await tester.tap(collapseFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.railCollapsed, isTrue);
          expect(logoExpandFinder, findsOneWidget);
          expect(find.text('Poly Music'), findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width -
                DesktopTokens.shellGap,
            closeTo(DesktopTokens.navCompactWidth, 0.5),
          );

          // Expand player -> sidebar completely hidden (0px, NO icon rail), '>' visible.
          navCtrl.setFullscreenPlayer(true);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(logoExpandFinder, findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            closeTo(0.0, 0.5),
          );
          expect(revealFinder, findsOneWidget);

          // Tap '>' -> full expanded sidebar slides out (NOT stuck in compact rail!).
          await tester.tap(revealFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.playerNavOpen, isTrue);
          expect(find.text('Poly Music'), findsOneWidget);
          expect(logoExpandFinder, findsNothing);
          expect(
            find.descendant(
              of: collapseFinder,
              matching: find.byIcon(Icons.chevron_left_rounded),
            ),
            findsOneWidget,
          );
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            greaterThan(200.0),
          );

          // Tap '<' -> hides back to 0px while keeping railCollapsed intact.
          await tester.tap(collapseFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.playerNavOpen, isFalse);
          expect(navCtrl.railCollapsed, isTrue);
          expect(revealFinder, findsOneWidget);

          // Collapse player -> normal 76px icon rail is restored untouched.
          navCtrl.setFullscreenPlayer(false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(revealFinder, findsNothing);
          expect(logoExpandFinder, findsOneWidget);
          expect(find.text('Poly Music'), findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width -
                DesktopTokens.shellGap,
            closeTo(DesktopTokens.navCompactWidth, 0.5),
          );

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
      },
    );

    testWidgets(
      'Ctrl+B toggles playerNavOpen in expanded player without mutating navHidden, and nav click resets playerNavOpen',
      (tester) async {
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

          final navCtrl =
              DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;
          final revealFinder =
              find.byKey(const ValueKey('desktop_player_nav_reveal'));

          navCtrl.setFullscreenPlayer(true);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.playerNavOpen, isFalse);
          expect(navCtrl.navHidden, isFalse);
          expect(revealFinder, findsOneWidget);

          // Ctrl+B opens sidebar in expanded player without flipping navHidden.
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));

          expect(navCtrl.playerNavOpen, isTrue);
          expect(navCtrl.navHidden, isFalse);
          expect(revealFinder, findsNothing);
          expect(find.text('Poly Music'), findsOneWidget);

          // Ctrl+B again hides it back to 0px.
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));

          expect(navCtrl.playerNavOpen, isFalse);
          expect(navCtrl.navHidden, isFalse);
          expect(revealFinder, findsOneWidget);
          expect(find.text('Poly Music'), findsNothing);

          // Open via '>' and click a tab ('Поиск') -> exits player & resets playerNavOpen.
          await tester.tap(revealFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.playerNavOpen, isTrue);

          await tester.tap(find.text('Поиск').first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.tab, DesktopNavTab.search);
          expect(navCtrl.fullscreenPlayer, isFalse);
          expect(navCtrl.playerNavOpen, isFalse);

          // Re-entering expanded player starts auto-hidden again.
          navCtrl.setFullscreenPlayer(true);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.playerNavOpen, isFalse);
          expect(revealFinder, findsOneWidget);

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
      },
    );

    testWidgets(
      'Narrow window (< 1040px) hides sidebar to 0 in expanded player, slides out via >, hides back on toggle, and restores normal rail',
      (tester) async {
        tester.view.physicalSize = const Size(960, 820);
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

          final revealFinder =
              find.byKey(const ValueKey('desktop_player_nav_reveal'));
          final toggleFinder =
              find.byKey(const ValueKey('desktop_sidebar_collapse_toggle'));
          final logoExpandFinder =
              find.byKey(const ValueKey('desktop_sidebar_logo_expand'));

          // Normal narrow mode: compact rail (76px), no '>' reveal button.
          expect(logoExpandFinder, findsOneWidget);
          expect(revealFinder, findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width -
                DesktopTokens.shellGap,
            closeTo(DesktopTokens.navCompactWidth, 0.5),
          );

          final navCtrl =
              DesktopNavScope.peek(tester.element(logoExpandFinder))!;

          // Expand player -> hides completely to 0px, shows '>'.
          navCtrl.setFullscreenPlayer(true);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(logoExpandFinder, findsNothing);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            closeTo(0.0, 0.5),
          );
          expect(revealFinder, findsOneWidget);

          // Tap '>' -> opens sidebar (compact rail when !_narrowExpanded), hides '>'.
          await tester.tap(revealFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.playerNavOpen, isTrue);
          expect(revealFinder, findsNothing);
          expect(toggleFinder, findsOneWidget);

          // Tap toggle -> hides sidebar back to 0px and restores '>'.
          await tester.tap(toggleFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.playerNavOpen, isFalse);
          expect(revealFinder, findsOneWidget);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width,
            closeTo(0.0, 0.5),
          );

          // Collapse player -> restores normal compact rail.
          navCtrl.setFullscreenPlayer(false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(revealFinder, findsNothing);
          expect(logoExpandFinder, findsOneWidget);
          expect(
            tester.getSize(find.byType(DesktopCollapsibleSidePane).first).width -
                DesktopTokens.shellGap,
            closeTo(DesktopTokens.navCompactWidth, 0.5),
          );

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
      },
    );
  });

  group('Desktop Home top-bar wave settings button', () {
    testWidgets(
      'desktop_home_wave_settings_btn appears on Home immediately left of notification bell, opens Wave dialog, and hides on other tabs',
      (tester) async {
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

          final waveBtnFinder =
              find.byKey(const ValueKey('desktop_home_wave_settings_btn'));
          final bellFinder = find.byTooltip('Уведомления');

          // 1. Visible on Home right before the notification bell with 8px gap.
          expect(waveBtnFinder, findsOneWidget);
          expect(bellFinder, findsOneWidget);
          expect(
            find.descendant(
              of: waveBtnFinder,
              matching: find.byIcon(Icons.more_horiz_rounded),
            ),
            findsOneWidget,
          );
          expect(find.byTooltip('Настройка волны'), findsOneWidget);

          final waveRect = tester.getRect(waveBtnFinder);
          final bellRect = tester.getRect(bellFinder);
          expect(waveRect.right, lessThan(bellRect.left));
          expect(bellRect.left - waveRect.right, closeTo(8.0, 1.0));
          expect((waveRect.center.dy - bellRect.center.dy).abs(), lessThan(1.0));
          expect(waveRect.size, bellRect.size);

          // Hero stays pure with single CTA (no tune button).
          expect(find.byIcon(Icons.tune_rounded), findsNothing);
          expect(find.byTooltip('Настроить волну'), findsNothing);

          // 2. Tapping opens the Wave Settings dialog cleanly, and Esc dismisses it.
          await tester.tap(waveBtnFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.byType(Dialog), findsOneWidget);

          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.byType(Dialog), findsNothing);
          expect(waveBtnFinder, findsOneWidget);

          // 3. Hides on every non-Home tab (and fullscreen player), while bell stays visible.
          final navCtrl =
              DesktopNavScope.peek(tester.element(find.text('Poly Music')))!;
          for (final tab in const [
            DesktopNavTab.search,
            DesktopNavTab.library,
            DesktopNavTab.favorites,
            DesktopNavTab.week,
            DesktopNavTab.history,
            DesktopNavTab.notifications,
            DesktopNavTab.settings,
          ]) {
            navCtrl.selectTab(tab);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 200));
            expect(
              waveBtnFinder,
              findsNothing,
              reason: 'wave button must hide on $tab',
            );
            expect(bellFinder, findsOneWidget);
          }

          // Fullscreen player also hides the Home wave button.
          navCtrl.selectTab(DesktopNavTab.home);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(waveBtnFinder, findsOneWidget);

          navCtrl.setFullscreenPlayer(true);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(waveBtnFinder, findsNothing);
          expect(bellFinder, findsOneWidget);

          // Collapsing fullscreen player back to Home restores the button.
          navCtrl.setFullscreenPlayer(false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(navCtrl.tab, DesktopNavTab.home);
          expect(waveBtnFinder, findsOneWidget);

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
      },
    );

    testWidgets(
      'Changing wave mood, character, or duration filter refreshes DesktopHomeView wave tracks',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        // Signed-out path routes smartWave() directly through local myWave().
        Api.instance.account.value = null;
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final errors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = errors.add;

        try {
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

          final afterInit = fakeCore.myWaveCalls;
          expect(afterInit, greaterThanOrEqualTo(1));

          waveMood.value = 2;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(fakeCore.myWaveCalls, greaterThan(afterInit));

          final afterMood = fakeCore.myWaveCalls;
          waveCharacter.value = 1;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(fakeCore.myWaveCalls, greaterThan(afterMood));

          final afterChar = fakeCore.myWaveCalls;
          waveDurationFilter.value = false;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(fakeCore.myWaveCalls, greaterThan(afterChar));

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
      },
    );

    testWidgets(
      'Updating waveTrackBans live-filters hidden tracks out of DesktopHomeView without full reload',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1400);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        const banTarget = Track(
          source: 'soundcloud',
          id: 'wave-ban-live-1',
          title: 'Ban Target Track',
          artist: 'Wave Filter Artist',
          artwork: null,
          durationSec: 185.0,
          url: 'http://127.0.0.1:0/wave-ban-live-1',
        );
        const keepTrack = Track(
          source: 'youtube',
          id: 'wave-keep-live-2',
          title: 'Keep Visible Wave Track',
          artist: 'Wave Filter Artist',
          artwork: null,
          durationSec: 200.0,
          url: 'http://127.0.0.1:0/wave-keep-live-2',
        );
        fakeCore.myWaveTracks = const [banTarget, keepTrack];
        Api.instance.account.value = null;

        final nav = DesktopNavController();
        addTearDown(nav.dispose);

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
              home: Scaffold(
                body: DesktopHomeView(nav: nav),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          // Scroll down to «Для тебя» wave shelf if needed.
          final scrollable = find.byType(Scrollable).first;
          await tester.scrollUntilVisible(
            find.text('Ban Target Track'),
            200,
            scrollable: scrollable,
          );
          await tester.pump();

          expect(find.text('Ban Target Track'), findsOneWidget);
          expect(find.text('Keep Visible Wave Track'), findsOneWidget);
          final callsBeforeBan = fakeCore.myWaveCalls;

          // Banning a single track via waveTrackBans live-filters it out immediately.
          waveTrackBans.value = const [
            WaveTrackBanEntry(
              tk: 'soundcloud:wave-ban-live-1',
              source: 'soundcloud',
              id: 'wave-ban-live-1',
              title: 'Ban Target Track',
              artist: 'Wave Filter Artist',
            ),
          ];
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.text('Ban Target Track'), findsNothing);
          expect(find.text('Keep Visible Wave Track'), findsOneWidget);
          expect(fakeCore.myWaveCalls, callsBeforeBan);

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
      },
    );
  });
}
