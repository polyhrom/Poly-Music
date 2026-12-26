import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/flow_surface.dart' show FlowSurfaceCanvas;
import 'package:poly_music/main.dart';
import 'package:poly_music/maintenance.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/library.dart'
    show FollowedArtist, PlaylistInfo, Stats;
import 'package:poly_music/src/rust/frb_generated.dart' show RustLib;
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart' show WebRustCore;

const List<Track> _sampleTracks = <Track>[
  Track(
    source: 'soundcloud',
    id: 'sc-swipe-1',
    title: 'Midnight Signal',
    artist: 'Poly Artist',
    artwork: null,
    durationSec: 210,
    url: 'http://127.0.0.1:0/sc-swipe-1',
  ),
  Track(
    source: 'youtube',
    id: 'yt-swipe-2',
    title: 'Neon Drift',
    artist: 'Wave Synth',
    artwork: null,
    durationSec: 195,
    url: 'http://127.0.0.1:0/yt-swipe-2',
  ),
];

class _StubPlayerView implements PolyPlayerView {
  final _playing = StreamController<bool>.broadcast();
  final _pos = StreamController<Duration>.broadcast();
  final _dur = StreamController<Duration?>.broadcast();
  final _idx = StreamController<int?>.broadcast();
  final _loop = StreamController<LoopMode>.broadcast();

  @override
  bool get playing => false;

  @override
  Stream<bool> get playingStream => _playing.stream;

  @override
  Duration get position => Duration.zero;

  @override
  Stream<Duration> get positionStream => _pos.stream;

  @override
  Duration? get duration => const Duration(seconds: 210);

  @override
  Stream<Duration?> get durationStream => _dur.stream;

  @override
  int? get currentIndex => 0;

  @override
  Stream<int?> get currentIndexStream => _idx.stream;

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  Stream<LoopMode> get loopModeStream => _loop.stream;

  @override
  double get speed => 1.0;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Duration get bufferedPosition => const Duration(seconds: 60);

  @override
  bool get hasNext => true;

  @override
  bool get hasPrevious => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _StubAudioHandler() {
    tracks = List<Track>.of(_sampleTracks);
    final items = tracks.map(toItem).toList();
    queue.add(items);
    mediaItem.add(items.first);
    playbackState.add(
      PlaybackState(
        controls: const [
          MediaControl.skipToPrevious,
          MediaControl.play,
          MediaControl.skipToNext,
        ],
        processingState: AudioProcessingState.ready,
        playing: false,
        updatePosition: Duration.zero,
        queueIndex: 0,
      ),
    );
  }

  @override
  final PolyPlayerView player = _StubPlayerView();

  @override
  List<Track> tracks = <Track>[];

  @override
  Track? get current => tracks.isEmpty ? null : tracks.first;

  @override
  bool isWave = true;

  @override
  int fadeSec = 0;

  @override
  bool normLoudness = true;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<bool> fast = ValueNotifier<bool>(false);

  @override
  String? loopKey;

  @override
  bool loopOn(Track t) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSwipeCore extends WebRustCore {
  final Map<String, String> _settings = <String, String>{
    'import_offered': '1',
  };

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async =>
      _settings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    _settings[key] = value;
  }

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => _sampleTracks;

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => _sampleTracks;

  @override
  Future<List<Track>> crateApiCoreTrending() async => _sampleTracks;

  @override
  Future<List<Track>> crateApiLibraryFavorites() async => _sampleTracks;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async =>
      const ['poly artist', 'neon drift'];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 42, hours: 3.5, topArtist: 'Poly Artist');

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({required int limit}) async =>
      const [('Poly Artist', 20)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const statusTop = 48.0;
  const viewSize = Size(412, 915);

  setUpAll(() {
    RustLib.initMock(api: _FakeSwipeCore());
    audio = _StubAudioHandler();
  });

  setUp(() {
    themePreset.value = flowDarkPresetId;
    themeAccent.value = presetById(flowDarkPresetId)!.accentHex;
    MaintenanceController.instance.resetForTest();
    Api.instance.account.value = null;
  });

  tearDown(() {
    MaintenanceController.instance.resetForTest();
  });

  Widget buildHarness({required String presetId}) {
    themePreset.value = presetId;
    final preset = presetById(presetId)!;
    themeAccent.value = preset.accentHex;
    final dark = preset.brightness == Brightness.dark;
    return MaterialApp(
      theme: ThemeData(
        brightness: preset.brightness,
        colorScheme: dark
            ? const ColorScheme.dark()
            : const ColorScheme.light(),
        useMaterial3: true,
      ),
      home: MediaQuery(
        data: const MediaQueryData(
          size: viewSize,
          padding: EdgeInsets.only(top: statusTop, bottom: 24),
          viewPadding: EdgeInsets.only(top: statusTop, bottom: 24),
        ),
        child: const Shell(),
      ),
    );
  }

  Rect pageViewRect(WidgetTester tester) {
    final pvFinder = find.byType(PageView);
    expect(pvFinder, findsOneWidget);
    final box = tester.renderObject<RenderBox>(pvFinder);
    final topLeft = box.localToGlobal(Offset.zero);
    return topLeft & box.size;
  }

  testWidgets(
    'PageView dy and height stay bit-identical before, mid-drag (0.4, 0.6), and after Home <-> Search swipe in Flow Matrix & Flow Paper',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = viewSize;
      addTearDown(tester.view.reset);

      var textInputHideCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.textInput, (call) async {
        if (call.method == 'TextInput.hide') textInputHideCalls++;
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.textInput, null);
      });

      for (final presetId in const [flowDarkPresetId, flowLightPresetId]) {
        textInputHideCalls = 0;
        await tester.pumpWidget(buildHarness(presetId: presetId));
        await tester.pump(const Duration(milliseconds: 80));
        await tester.pump(const Duration(milliseconds: 80));

        // Home wave settings `⋯` button exists in Flow Home top bar.
        expect(find.byKey(const ValueKey('home_wave_settings_btn')), findsOneWidget);

        // Verify allowImplicitScrolling is enabled so SearchPage pre-builds offscreen.
        final pvWidget = tester.widget<PageView>(find.byType(PageView));
        expect(pvWidget.allowImplicitScrolling, isTrue);

        final beforeRect = pageViewRect(tester);
        expect(beforeRect.top, 0.0, reason: 'PageView must stay full-bleed at y=0 for $presetId');
        expect(beforeRect.height, greaterThan(600.0));

        // Drag Home -> Search through 0.4 and 0.6 (crossing the old 0.5 onPageChanged jump).
        final center = beforeRect.center;
        final drag = await tester.startGesture(center);

        // ~0.4 page progress
        await drag.moveBy(Offset(-viewSize.width * 0.40, 0));
        await tester.pump();
        final mid04Rect = pageViewRect(tester);
        expect(mid04Rect.top, beforeRect.top, reason: 'dy jumped at 0.4 drag ($presetId)');
        expect(mid04Rect.height, beforeRect.height, reason: 'height jumped at 0.4 drag ($presetId)');

        // ~0.6 page progress (past 0.50 -> triggers onPageChanged(1) mid-drag!)
        await drag.moveBy(Offset(-viewSize.width * 0.20, 0));
        await tester.pump();
        final mid06Rect = pageViewRect(tester);
        expect(mid06Rect.top, beforeRect.top, reason: 'dy jumped at 0.6 drag ($presetId)');
        expect(mid06Rect.height, beforeRect.height, reason: 'height jumped at 0.6 drag ($presetId)');

        // Complete swipe to Search (tab 1)
        await drag.moveBy(Offset(-viewSize.width * 0.30, 0));
        await drag.up();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));

        final afterSearchRect = pageViewRect(tester);
        expect(afterSearchRect.top, beforeRect.top, reason: 'dy changed on Search ($presetId)');
        expect(afterSearchRect.height, beforeRect.height, reason: 'height changed on Search ($presetId)');

        // Guard check: no TextInput.hide IPC when nothing had text focus during Home -> Search swipe.
        expect(textInputHideCalls, 0, reason: 'TextInput.hide fired unnecessarily on $presetId');

        // Verify SearchPage Flow plasma extends full-bleed from y = 0 with height 148 + statusTop.
        final searchCanvasFinder = find.descendant(
          of: find.byType(SearchPage),
          matching: find.byType(FlowSurfaceCanvas),
        );
        expect(searchCanvasFinder, findsOneWidget);
        final canvasBox = tester.renderObject<RenderBox>(searchCanvasFinder);
        expect(canvasBox.localToGlobal(Offset.zero).dy, 0.0);
        expect(canvasBox.size.height, closeTo(148.0 + statusTop, 0.01));

        // Drag Search -> Home back across 0.6 and 0.4
        final dragBack = await tester.startGesture(center);
        await dragBack.moveBy(Offset(viewSize.width * 0.40, 0));
        await tester.pump();
        final back06Rect = pageViewRect(tester);
        expect(back06Rect.top, beforeRect.top);
        expect(back06Rect.height, beforeRect.height);

        await dragBack.moveBy(Offset(viewSize.width * 0.25, 0));
        await tester.pump();
        final back04Rect = pageViewRect(tester);
        expect(back04Rect.top, beforeRect.top);
        expect(back04Rect.height, beforeRect.height);

        await dragBack.up();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));

        final afterHomeRect = pageViewRect(tester);
        expect(afterHomeRect.top, beforeRect.top);
        expect(afterHomeRect.height, beforeRect.height);
      }
    },
  );

  testWidgets(
    'PageView height stays invariant when MaintenanceBanner is active across Home <-> Search',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = viewSize;
      addTearDown(tester.view.reset);

      MaintenanceController.instance.setDebugState(
        serverFlagActive: true,
        message: 'Плановые работы',
      );

      await tester.pumpWidget(buildHarness(presetId: flowDarkPresetId));
      await tester.pump(const Duration(milliseconds: 100));

      final homeRect = pageViewRect(tester);
      expect(homeRect.top, greaterThanOrEqualTo(statusTop));

      final drag = await tester.startGesture(homeRect.center);
      await drag.moveBy(Offset(-viewSize.width * 0.60, 0));
      await tester.pump();
      final midRect = pageViewRect(tester);
      expect(midRect.top, homeRect.top);
      expect(midRect.height, homeRect.height);

      await drag.up();
      await tester.pump(const Duration(milliseconds: 300));
      final searchRect = pageViewRect(tester);
      expect(searchRect.top, homeRect.top);
      expect(searchRect.height, homeRect.height);
    },
  );
}
