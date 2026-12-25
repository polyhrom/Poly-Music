import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/anim_settings.dart' show AnimationQuality, animQuality;
import 'package:poly_music/api.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/desktop_motion.dart'
    show DesktopSmoothScrollWrapper;
import 'package:poly_music/desktop/desktop_player_bar.dart';
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopSearchView;
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart';

class _FakeSearchCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<(String query, String source)> searchInCalls = [];
  final List<String> searchCalls = [];

  List<String> suggestions = const [];
  List<PlaylistInfo> mockPlaylists = const [];
  List<Track> mockFavorites = const [];
  Map<String, List<Track>> searchInResults = const {};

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
  Future<List<String>> crateApiCoreSuggest({required String prefix}) async =>
      suggestions;

  @override
  Future<List<Track>> crateApiCoreSearch({required String query}) async {
    searchCalls.add(query);
    return searchInResults['all'] ??
        searchInResults['soundcloud'] ??
        const <Track>[];
  }

  @override
  Future<List<Track>> crateApiCoreSearchIn({
    required String query,
    required String source,
  }) async {
    searchInCalls.add((query, source));
    return searchInResults[source] ??
        searchInResults['all'] ??
        const <Track>[];
  }

  @override
  Future<List<Track>> crateApiLibraryFavorites() async => mockFavorites;

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async => const [];

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      mockFavorites.any((t) => t.source == source && t.id == id);

  @override
  Future<bool> crateApiLibraryToggleFavorite({required Track track}) async {
    final idx = mockFavorites.indexWhere(
      (t) => t.source == track.source && t.id == track.id,
    );
    final next = List<Track>.of(mockFavorites);
    if (idx >= 0) {
      next.removeAt(idx);
      mockFavorites = next;
      return false;
    }
    next.add(track);
    mockFavorites = next;
    return true;
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => mockPlaylists;

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => const [];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 1, hours: 0.1);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];

  @override
  Future<void> crateApiLibraryRememberSearch({required String query}) async {}

  @override
  Future<List<String>> crateApiWinAudioWinAudioListDevices() async => const [];

  @override
  Future<void> crateApiWinAudioWinAudioSetDevice({String? name}) async {}

  @override
  Future<Snippet?> crateApiCoreSnippet({
    required String source,
    required String id,
    required double durationSec,
  }) async =>
      null;
}

class _FakePlayerView implements PolyPlayerView {
  bool mockPlaying = false;
  int? mockCurrentIndex;
  final _playingCtrl = StreamController<bool>.broadcast();
  final _positionCtrl = StreamController<Duration>.broadcast();
  final _durationCtrl = StreamController<Duration?>.broadcast();
  final _indexCtrl = StreamController<int?>.broadcast();
  final _loopCtrl = StreamController<LoopMode>.broadcast();

  @override
  bool get playing => mockPlaying;

  @override
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Duration get position => Duration.zero;

  @override
  Stream<Duration> get positionStream => _positionCtrl.stream;

  @override
  Duration? get duration => const Duration(seconds: 215);

  @override
  Stream<Duration?> get durationStream => _durationCtrl.stream;

  @override
  int? get currentIndex => mockCurrentIndex;

  @override
  Stream<int?> get currentIndexStream => _indexCtrl.stream;

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  Stream<LoopMode> get loopModeStream => _loopCtrl.stream;

  @override
  double get speed => 1.0;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  bool get hasNext => false;

  @override
  bool get hasPrevious => false;

  Future<void> dispose() async {
    await _playingCtrl.close();
    await _positionCtrl.close();
    await _durationCtrl.close();
    await _indexCtrl.close();
    await _loopCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingDesktopAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  final _player = _FakePlayerView();
  final List<(List<Track>, int)> playListCalls = [];
  final List<String> actions = [];
  final List<double> volumeChanges = [];

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(0.5);

  @override
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);

  @override
  List<Track> tracks = <Track>[];

  @override
  bool isWave = false;

  @override
  DateTime? sleepAt;

  @override
  int? sleepAfterTracks;

  @override
  RoomLink? room;

  Track? mockCurrent;

  @override
  Track? get current => mockCurrent;

  @override
  PolyPlayerView get player => _player;

  @override
  bool loopOn(Track t) => false;

  @override
  Future<void> setMasterVolume(double v) async {
    final clamped = v.clamp(0.0, 1.0);
    volumeChanges.add(clamped);
    masterVolume.value = clamped;
    muted.value = clamped <= 0.001;
  }

  @override
  Future<void> toggleMute() async {
    muted.value = !muted.value;
  }

  @override
  Future<void> playList(
    List<Track> list,
    int index, {
    Future<List<Track>> Function()? more,
    bool remote = false,
    bool wave = false,
    bool? shuffle,
    bool applySourceOverrides = true,
  }) async {
    playListCalls.add((List<Track>.of(list), index));
    tracks = List<Track>.of(list);
    mockCurrent = list.isNotEmpty ? list[index.clamp(0, list.length - 1)] : null;
    _player.mockCurrentIndex = mockCurrent == null ? null : index;
    _player.mockPlaying = true;
    actions.add('playList');
  }

  @override
  Future<void> play() async {
    _player.mockPlaying = true;
    actions.add('play');
  }

  @override
  Future<void> pause() async {
    _player.mockPlaying = false;
    actions.add('pause');
  }

  @override
  Future<void> stop() async {
    _player.mockPlaying = false;
    actions.add('stop');
  }

  Future<void> dispose() async {
    shuffleOn.dispose();
    masterVolume.dispose();
    muted.dispose();
    await _player.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void _installDesktopChannelMock() {
  const channel = MethodChannel('poly/windows');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'getWindowState') {
      return <String, Object>{
        'maximized': false,
        'minimized': false,
        'focused': true,
      };
    }
    if (call.method == 'isWindowMaximized') {
      return false;
    }
    return null;
  });
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
}

void main() {
  late _FakeSearchCore fakeCore;
  late _RecordingDesktopAudioHandler fakeAudio;
  late AnimationQuality prevAnimQuality;

  setUpAll(() {
    fakeCore = _FakeSearchCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    prevAnimQuality = animQuality.value;
    animQuality.value = AnimationQuality.smooth;
    DesktopSmoothScrollWrapper.debugAllowInTests = false;
    fakeCore.settings.clear();
    fakeCore.searchInCalls.clear();
    fakeCore.searchCalls.clear();
    fakeCore.suggestions = const [];
    fakeCore.mockPlaylists = const [];
    fakeCore.mockFavorites = const [];
    fakeCore.searchInResults = const {};
    fakeAudio = _RecordingDesktopAudioHandler();
    audio = fakeAudio;
  });

  tearDown(() async {
    DesktopSmoothScrollWrapper.debugAllowInTests = false;
    animQuality.value = prevAnimQuality;
    Api.instance.account.value = null;
    desktopUiZoom.value = 1.0;
    await WinPlatformService.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
    await fakeAudio.dispose();
  });

  group('DesktopSmoothScrollWrapper Linux mouse wheel scroll', () {
    testWidgets(
      'smoothly scrolls downward across repeated 53.33px and 120px wheel events without livelock',
      (tester) async {
        DesktopSmoothScrollWrapper.debugAllowInTests = true;
        final controller = ScrollController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: DesktopSmoothScrollWrapper(
              child: Scaffold(
                body: ListView.builder(
                  controller: controller,
                  itemCount: 100,
                  itemExtent: 80,
                  itemBuilder: (_, i) => Text('Row $i'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final center = tester.getCenter(find.byType(ListView));
        var ts = const Duration(milliseconds: 16);

        // 1. Repeated 53.33px downward wheel detents (typical Linux X11/Wayland step).
        for (var i = 0; i < 3; i++) {
          GestureBinding.instance.handlePointerEvent(
            PointerScrollEvent(
              timeStamp: ts,
              kind: PointerDeviceKind.mouse,
              device: 1,
              position: center,
              scrollDelta: const Offset(0, 53.33),
            ),
          );
          ts += const Duration(milliseconds: 16);
          await tester.pump(const Duration(milliseconds: 16));
        }

        // Let smooth micro-steps settle over VSync frames.
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        final afterSmall = controller.offset;
        expect(
          afterSmall,
          greaterThan(140.0),
          reason: '3 x 53.33px downward detents should advance ~160px',
        );

        // 2. Repeated 120px downward wheel detents (previously triggered >= 8px re-intercept livelock).
        for (var i = 0; i < 3; i++) {
          GestureBinding.instance.handlePointerEvent(
            PointerScrollEvent(
              timeStamp: ts,
              kind: PointerDeviceKind.mouse,
              device: 1,
              position: center,
              scrollDelta: const Offset(0, 120.0),
            ),
          );
          ts += const Duration(milliseconds: 16);
          await tester.pump(const Duration(milliseconds: 16));
        }

        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        final afterLarge = controller.offset;
        expect(
          afterLarge,
          greaterThan(afterSmall + 330.0),
          reason: '3 x 120px downward detents should advance ~360px without stalling',
        );
      },
    );

    testWidgets(
      'volume wheel listener inside DesktopSmoothScrollWrapper ignores synthetic micro-steps and adjusts once per detent',
      (tester) async {
        DesktopSmoothScrollWrapper.debugAllowInTests = true;
        final nav = DesktopNavController();
        addTearDown(nav.dispose);

        tester.view.physicalSize = const Size(1280, 200);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        fakeAudio.masterVolume.value = 0.5;
        fakeAudio.volumeChanges.clear();

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: DesktopSmoothScrollWrapper(
              child: Scaffold(
                body: Center(
                  child: DesktopPlayerBar(nav: nav),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final sliderCenter = tester.getCenter(find.byType(Slider));
        GestureBinding.instance.handlePointerEvent(
          PointerScrollEvent(
            timeStamp: const Duration(milliseconds: 16),
            kind: PointerDeviceKind.mouse,
            device: 1,
            position: sliderCenter,
            scrollDelta: const Offset(0, -120.0),
          ),
        );

        // Pump enough frames for all synthetic micro-steps to fire.
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }

        expect(
          fakeAudio.volumeChanges.length,
          1,
          reason: '1 wheel detent must adjust volume exactly once, not once per synthetic frame',
        );
        expect(fakeAudio.masterVolume.value, closeTo(0.55, 0.001));
      },
    );

    testWidgets(
      '180 Hz smooth spring scroll emits single ScrollStart/ScrollEnd, preserves momentum on cursor drift, and allows tapping mid-glide',
      (tester) async {
        DesktopSmoothScrollWrapper.debugAllowInTests = true;
        final controller = ScrollController();
        addTearDown(controller.dispose);

        var startCount = 0;
        var endCount = 0;
        var tappedRow = -1;

        await tester.pumpWidget(
          MaterialApp(
            home: DesktopSmoothScrollWrapper(
              child: Scaffold(
                body: NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    if (n is ScrollStartNotification) startCount++;
                    if (n is ScrollEndNotification) endCount++;
                    return false;
                  },
                  child: ListView.builder(
                    controller: controller,
                    itemCount: 80,
                    itemExtent: 80,
                    itemBuilder: (_, i) => GestureDetector(
                      onTap: () => tappedRow = i,
                      child: SizedBox(
                        height: 80,
                        child: Text('Tile $i'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final center = tester.getCenter(find.byType(ListView));
        const frame180Hz = Duration(microseconds: 5556);
        var ts = frame180Hz;

        // First wheel notch.
        GestureBinding.instance.handlePointerEvent(
          PointerScrollEvent(
            timeStamp: ts,
            kind: PointerDeviceKind.mouse,
            device: 1,
            position: center,
            scrollDelta: const Offset(0, 120.0),
          ),
        );
        expect(DesktopSmoothScrollWrapper.isScrolling, isTrue);

        // Advance 4 frames at 180 Hz (~22ms) and verify smooth ramp-in (no huge frame-1 snap).
        final deltas = <double>[];
        var prevOffset = controller.offset;
        for (var i = 0; i < 4; i++) {
          ts += frame180Hz;
          await tester.pump(frame180Hz);
          deltas.add(controller.offset - prevOffset);
          prevOffset = controller.offset;
        }
        expect(deltas.first, lessThan(8.0), reason: 'Frame-1 step at 180Hz must ramp in smoothly without snapping');
        expect(deltas.last, greaterThan(0.0));

        // Second wheel notch with cursor shifted by 80px (> old 36px reset bug): must NOT wipe momentum.
        GestureBinding.instance.handlePointerEvent(
          PointerScrollEvent(
            timeStamp: ts,
            kind: PointerDeviceKind.mouse,
            device: 1,
            position: center + const Offset(80, 0),
            scrollDelta: const Offset(0, 120.0),
          ),
        );

        // Pump 180Hz frames until fully settled (~600ms).
        for (var i = 0; i < 110; i++) {
          await tester.pump(frame180Hz);
        }

        expect(controller.offset, closeTo(240.0, 2.0));
        expect(DesktopSmoothScrollWrapper.isScrolling, isFalse);
        expect(startCount, 1, reason: 'Direct ScrollActivity must emit 1 ScrollStart, not 1 per frame');
        expect(endCount, 1, reason: 'Direct ScrollActivity must emit 1 ScrollEnd, not 1 per frame');

        // Start a new glide and tap a tile mid-glide: click must register immediately (shouldIgnorePointer == false).
        GestureBinding.instance.handlePointerEvent(
          PointerScrollEvent(
            timeStamp: ts + const Duration(milliseconds: 700),
            kind: PointerDeviceKind.mouse,
            device: 1,
            position: center,
            scrollDelta: const Offset(0, 120.0),
          ),
        );
        await tester.pump(frame180Hz);
        await tester.pump(frame180Hz);
        expect(DesktopSmoothScrollWrapper.isScrolling, isTrue);

        await tester.tap(find.text('Tile 5'));
        await tester.pump(frame180Hz);
        expect(tappedRow, 5);
      },
    );

    testWidgets(
      'nested horizontal shelf inside vertical ListView scrolls smoothly on dx wheel while vertical wheel scrolls outer list',
      (tester) async {
        DesktopSmoothScrollWrapper.debugAllowInTests = true;
        final vCtrl = ScrollController();
        final hCtrl = ScrollController();
        addTearDown(vCtrl.dispose);
        addTearDown(hCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: DesktopSmoothScrollWrapper(
              child: Scaffold(
                body: ListView(
                  controller: vCtrl,
                  children: [
                    SizedBox(
                      height: 200,
                      child: ListView.builder(
                        controller: hCtrl,
                        scrollDirection: Axis.horizontal,
                        itemCount: 30,
                        itemExtent: 160,
                        itemBuilder: (_, i) => Text('ShelfTile $i'),
                      ),
                    ),
                    const SizedBox(height: 1600),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final shelfCenter = tester.getCenter(find.text('ShelfTile 1'));
        // Horizontal dx wheel scrolls inner horizontal shelf.
        GestureBinding.instance.handlePointerEvent(
          PointerScrollEvent(
            timeStamp: const Duration(milliseconds: 16),
            kind: PointerDeviceKind.mouse,
            device: 1,
            position: shelfCenter,
            scrollDelta: const Offset(120.0, 0.0),
          ),
        );
        for (var i = 0; i < 35; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(hCtrl.offset, closeTo(120.0, 2.0));
        expect(vCtrl.offset, closeTo(0.0, 0.1));

        // Vertical dy wheel over the same horizontal shelf scrolls the outer vertical ListView.
        GestureBinding.instance.handlePointerEvent(
          PointerScrollEvent(
            timeStamp: const Duration(milliseconds: 600),
            kind: PointerDeviceKind.mouse,
            device: 1,
            position: shelfCenter,
            scrollDelta: const Offset(0.0, 140.0),
          ),
        );
        for (var i = 0; i < 35; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(vCtrl.offset, closeTo(140.0, 2.0));
        expect(hCtrl.offset, closeTo(120.0, 2.0));
      },
    );
  });

  group('DesktopShell search suggestions and quick track result', () {
    const localTrack = Track(
      source: 'soundcloud',
      id: 'local-1',
      title: 'Midnight Signal',
      artist: 'Poly Synth',
      artwork: 'https://example.com/midnight.jpg',
      durationSec: 222.0,
      url: 'http://127.0.0.1:0/local-1',
    );

    const onlineTrack = Track(
      source: 'soundcloud',
      id: 'online-1',
      title: 'Get Lucky',
      artist: 'Daft Punk',
      artwork: 'https://example.com/getlucky.jpg',
      durationSec: 248.0,
      url: 'http://127.0.0.1:0/online-1',
    );

    const unrelatedTrack = Track(
      source: 'youtube',
      id: 'unrelated-1',
      title: 'Completely Different Song',
      artist: 'Another Band',
      artwork: null,
      durationSec: 180.0,
      url: 'http://127.0.0.1:0/unrelated-1',
    );

    testWidgets(
      'clicking a suggestion in DesktopShell submits search and is not swallowed by onTapOutside',
      (tester) async {
        _installDesktopChannelMock();

        fakeCore.suggestions = const ['daft punk', 'daft punk live'];
        fakeCore.searchInResults = const {'soundcloud': [onlineTrack]};

        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: const DesktopShell(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          final searchField = find.byType(TextField).first;
          await tester.tap(searchField);
          await tester.pump();
          await tester.enterText(searchField, 'daft');
          // Wait past 240ms suggest debounce.
          await tester.pump(const Duration(milliseconds: 280));
          await tester.pump();

          expect(find.text('daft punk'), findsOneWidget);

          // Clicking suggestion must NOT be eaten by TextField.onTapOutside.
          await tester.tap(find.text('daft punk'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.byType(DesktopSearchView), findsOneWidget);
          expect(
            tester.widget<TextField>(searchField).controller?.text,
            'daft punk',
          );
          expect(
            fakeCore.searchInCalls.any((c) => c.$1 == 'daft punk') ||
                fakeCore.searchCalls.contains('daft punk'),
            isTrue,
            reason: 'Clicking a search suggestion must submit the search query',
          );

          // Clicking another suggestion while ALREADY on DesktopNavTab.search must also submit.
          fakeCore.searchInCalls.clear();
          fakeCore.searchCalls.clear();
          await tester.tap(searchField);
          await tester.pump();
          await tester.enterText(searchField, 'daft p');
          await tester.pump(const Duration(milliseconds: 280));
          await tester.pump();

          expect(find.text('daft punk live'), findsOneWidget);
          await tester.tap(find.text('daft punk live'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(
            tester.widget<TextField>(searchField).controller?.text,
            'daft punk live',
          );
          expect(
            fakeCore.searchInCalls.any((c) => c.$1 == 'daft punk live') ||
                fakeCore.searchCalls.contains('daft punk live'),
            isTrue,
            reason: 'Submitting while already on search tab must trigger a new search',
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 500));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'Spotify-style dropdown triggers from 1 char with bold suggestions, track covers, + favorite toggle, and click-to-play',
      (tester) async {
        _installDesktopChannelMock();

        fakeCore.mockPlaylists = const [
          PlaylistInfo(
            id: 'pl-1',
            name: 'Synth Night',
            tracks: [localTrack],
          ),
        ];
        fakeCore.suggestions = const ['midnight signal remix', 'midnight city'];

        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: const DesktopShell(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          final searchField = find.byType(TextField).first;
          await tester.tap(searchField);
          await tester.pump();
          // 1-char query immediately matches local track starting with "M".
          await tester.enterText(searchField, 'M');
          await tester.pump(const Duration(milliseconds: 50));

          expect(find.text('Midnight Signal'), findsOneWidget);
          expect(find.text('Poly Synth'), findsOneWidget);
          expect(find.text('3:42'), findsOneWidget);

          // Tapping '+' toggles favorite without closing the search dropdown.
          expect(find.byIcon(Icons.add_circle_outline_rounded), findsOneWidget);
          await tester.tap(find.byIcon(Icons.add_circle_outline_rounded));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
          expect(find.text('Midnight Signal'), findsOneWidget);

          // Tap the track row -> plays via audio.playList([localTrack], 0) and closes dropdown.
          await tester.tap(find.text('Midnight Signal'));
          await tester.pump();

          expect(fakeAudio.playListCalls, hasLength(1));
          expect(fakeAudio.playListCalls.single.$1, [localTrack]);
          expect(fakeAudio.playListCalls.single.$2, 0);
          expect(find.byIcon(Icons.check_circle_rounded), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 500));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'online debounced track results respect >= 60 confidence and toggle pause if already current',
      (tester) async {
        _installDesktopChannelMock();

        fakeCore.suggestions = const ['get lucky daft punk'];
        fakeCore.searchInResults = const {
          'soundcloud': [unrelatedTrack, onlineTrack],
          'youtube': [unrelatedTrack],
        };

        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: const DesktopShell(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          final searchField = find.byType(TextField).first;
          await tester.tap(searchField);
          await tester.pump();

          // 1. Confident online match ("Get Lucky").
          await tester.enterText(searchField, 'Get Luc');
          await tester.pump(const Duration(milliseconds: 360));
          await tester.pump();

          expect(find.text('Get Lucky'), findsOneWidget);
          expect(find.text('Daft Punk'), findsOneWidget);
          expect(find.text('4:08'), findsOneWidget);

          await tester.tap(find.text('Get Lucky'));
          await tester.pump();

          expect(fakeAudio.playListCalls, hasLength(1));
          expect(fakeAudio.playListCalls.single.$1, [onlineTrack]);
          expect(fakeAudio.playListCalls.single.$2, 0);

          // 2. Track is now current & playing: tapping quick track again toggles pause.
          fakeAudio.playListCalls.clear();
          fakeAudio.actions.clear();
          await tester.tap(searchField);
          await tester.pump();
          await tester.enterText(searchField, 'Daft Punk Get');
          await tester.pump(const Duration(milliseconds: 360));
          await tester.pump();

          final quickCardTitle = find.descendant(
            of: find.byType(InkWell),
            matching: find.text('Get Lucky'),
          );
          expect(quickCardTitle, findsOneWidget);
          await tester.tap(quickCardTitle);
          await tester.pump();

          expect(fakeAudio.playListCalls, isEmpty);
          expect(fakeAudio.actions, contains('pause'));

          // 3. Low-confidence query (< 60) must NOT show unrelated tracks.
          fakeCore.suggestions = const ['zzzzz query'];
          fakeCore.searchInResults = const {
            'soundcloud': [unrelatedTrack],
            'youtube': [unrelatedTrack],
          };
          await tester.tap(searchField);
          await tester.pump();
          await tester.enterText(searchField, 'zzzzq');
          await tester.pump(const Duration(milliseconds: 360));
          await tester.pump();

          expect(find.text('zzzzz query'), findsOneWidget);
          expect(find.text('Completely Different Song'), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 500));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
