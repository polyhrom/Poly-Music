import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show AudioPlayer, LoopMode, ProcessingState;
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/artist_page.dart'
    show downloadTrack, removeTrackDownload;
import 'package:poly_music/audio.dart'
    show PolyAudioHandler, PolyPlayerView, RoomLink;
import 'package:poly_music/desktop/desktop_library_view.dart'
    show DesktopLibraryView, resetDesktopLibraryMemoryCache;
import 'package:poly_music/desktop/desktop_theme_tokens.dart'
    show DesktopNavController;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/library_page.dart'
    show
        FavoritesPage,
        PlaylistPage,
        playlistsSync,
        resetLibraryMemoryCaches;
import 'package:poly_music/main.dart' as app_main;
import 'package:poly_music/music_folder_io.dart'
    show debugOfflineSupportDirProvider;
import 'package:poly_music/offline_manager.dart'
    show OfflineManager, TrackDownloadBadge;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/library.dart' show PlaylistInfo;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart'
    show
        defaultThemePresetId,
        flowDarkPresetId,
        flowLightPresetId,
        resolveAppTheme,
        themeAccent,
        themePreset;
import 'package:poly_music/tile_order.dart' show TileOrder;
import 'package:poly_music/web_core.dart';

const String _captureBadgePng = String.fromEnvironment(
  'CAPTURE_BADGE_PNG',
  defaultValue: '',
);

const List<Track> _sampleTracks = <Track>[
  Track(
    source: 'soundcloud',
    id: 'dl-1',
    title: 'Судно (Борис Рыжий)',
    artist: 'Молчат Дома',
    artwork: null,
    durationSec: 141.0,
    url: 'http://127.0.0.1:0/dl-1',
  ),
  Track(
    source: 'yandex',
    id: 'dl-2',
    title: 'Nightcall',
    artist: 'Kavinsky',
    artwork: null,
    durationSec: 258.0,
    url: 'http://127.0.0.1:0/dl-2',
  ),
  Track(
    source: 'vk',
    id: 'dl-3',
    title: 'Спокойная ночь',
    artist: 'Кино',
    artwork: null,
    durationSec: 384.0,
    url: 'http://127.0.0.1:0/dl-3',
  ),
  Track(
    source: 'youtube',
    id: 'dl-4',
    title: 'Afterglow',
    artist: 'Chromatics',
    artwork: null,
    durationSec: 234.0,
    url: 'http://127.0.0.1:0/dl-4',
  ),
  Track(
    source: 'soundcloud',
    id: 'dl-5',
    title: 'На заре',
    artist: 'Альянс',
    artwork: null,
    durationSec: 342.0,
    url: 'http://127.0.0.1:0/dl-5',
  ),
];

class _FakePlayer implements AudioPlayer, PolyPlayerView {
  @override
  bool get playing => true;
  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();
  @override
  int? get currentIndex => 0;
  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();
  @override
  Duration get position => const Duration(seconds: 48);
  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();
  @override
  Duration? get duration => const Duration(seconds: 141);
  @override
  Stream<Duration?> get durationStream => const Stream<Duration?>.empty();
  @override
  Duration get bufferedPosition => position;
  @override
  double get speed => 1.0;
  @override
  LoopMode get loopMode => LoopMode.off;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  bool get hasNext => true;
  @override
  bool get hasPrevious => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _FakeAudioHandler({Track? currentTrack}) {
    final t = currentTrack;
    if (t != null) {
      tracks = [t];
      mediaItem.add(
        MediaItem(
          id: t.url,
          title: t.title,
          artist: t.artist,
          duration: Duration(seconds: t.durationSec.round()),
        ),
      );
      playbackState.add(
        PlaybackState(
          playing: true,
          processingState: AudioProcessingState.ready,
          queueIndex: 0,
        ),
      );
    }
  }

  final _FakePlayer _player = _FakePlayer();

  @override
  PolyPlayerView get player => _player;

  @override
  RoomLink? room;

  @override
  int windowStart = 0;

  @override
  int get globalIndex => 0;

  @override
  List<Track> get queueFromWindow => tracks;

  @override
  List<Track> tracks = const [];

  @override
  Track? get current => tracks.isEmpty ? null : tracks.first;

  @override
  bool isWave = false;

  @override
  DateTime? sleepAt;

  @override
  int? sleepAfterTracks;

  @override
  int fadeSec = 0;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<bool> fast = ValueNotifier<bool>(false);

  @override
  String? loopKey;

  @override
  bool loopOn(Track t) => false;

  @override
  Future<void> playList(
    List<Track> list,
    int index, {
    Future<List<Track>> Function()? more,
    bool remote = false,
    bool wave = false,
    bool? shuffle,
    bool applySourceOverrides = true,
    bool autoPlay = true,
    Duration? initialPosition,
  }) async {
    tracks = List<Track>.of(list);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeOfflineCore extends WebRustCore {
  final Map<String, String> settings = {'import_offered': '1'};
  List<Track> favTracks = List<Track>.of(_sampleTracks);
  List<PlaylistInfo> storedPlaylists = <PlaylistInfo>[
    PlaylistInfo(
      id: 'pl-dl',
      name: 'Ночной драйв',
      tracks: List<Track>.of(_sampleTracks),
    ),
  ];
  final Map<String, Track> downloadedByKey = <String, Track>{};
  final Map<String, Completer<void>> downloadGates = <String, Completer<void>>{};
  Completer<void>? exportGate;
  int exportsCount = 0;

  void reset() {
    settings
      ..clear()
      ..['import_offered'] = '1';
    favTracks = List<Track>.of(_sampleTracks);
    storedPlaylists = <PlaylistInfo>[
      PlaylistInfo(
        id: 'pl-dl',
        name: 'Ночной драйв',
        tracks: List<Track>.of(_sampleTracks),
      ),
    ];
    downloadedByKey.clear();
    downloadGates.clear();
    exportGate = null;
    exportsCount = 0;
  }

  void markDownloaded(Track t) {
    downloadedByKey['${t.source}:${t.id}'] = t;
  }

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
      List<Track>.of(favTracks);

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(storedPlaylists);

  @override
  Future<String> crateApiLibraryDownloadsExport() async {
    exportsCount++;
    final gate = exportGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    final buf = StringBuffer();
    for (final t in downloadedByKey.values) {
      buf.writeln(
        '${t.source}\x1f${t.id}\x1f${t.title}\x1f${t.artist}\x1f${t.artwork ?? ''}\x1f${t.durationSec}',
      );
    }
    return buf.toString();
  }

  @override
  Future<void> crateApiCoreDownload({
    required String source,
    required String id,
  }) async {
    final key = '$source:$id';
    final gate = downloadGates[key];
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    downloadedByKey.putIfAbsent(
      key,
      () => Track(
        source: source,
        id: id,
        title: id,
        artist: 'Artist',
        artwork: null,
        durationSec: 200,
        url: 'http://127.0.0.1:0/$id',
      ),
    );
  }

  @override
  Future<void> crateApiCoreRemoveDownload({
    required String source,
    required String id,
  }) async {
    downloadedByKey.remove('$source:$id');
  }

  @override
  Future<void> crateApiLibraryRememberDownload({required Track track}) async {
    downloadedByKey['${track.source}:${track.id}'] = track;
  }

  @override
  Future<void> crateApiLibraryForgetDownload({
    required String source,
    required String id,
  }) async {
    downloadedByKey.remove('$source:$id');
  }

  @override
  Future<bool> crateApiCoreIsDownloaded({
    required String source,
    required String id,
  }) async =>
      downloadedByKey.containsKey('$source:$id');
}

Future<void> _pumpFrames(WidgetTester tester, {int count = 6}) async {
  await tester.pump();
  for (var i = 0; i < count; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 12)),
    );
    await tester.pump(const Duration(milliseconds: 45));
  }
}

Future<void> _loadRealFonts() async {
  Future<bool> load(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return false;
    final bytes = f.readAsBytesSync();
    final loader = FontLoader(family)
      ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
    await loader.load();
    return true;
  }

  await load('Onest', 'assets/fonts/Onest.ttf');
  await load('Ahem', 'assets/fonts/Onest.ttf');
  await load('FlutterTest', 'assets/fonts/Onest.ttf');
  await load('Roboto', 'assets/fonts/Onest.ttf');
  await load('sans-serif', 'assets/fonts/Onest.ttf');

  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ?? '';
  final iconCandidates = <String>[
    'C:/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
    if (home.isNotEmpty)
      '$home/dev/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
    if (flutterRoot.isNotEmpty)
      '$flutterRoot/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
  ];
  for (final candidate in iconCandidates) {
    if (await load('MaterialIcons', candidate)) break;
  }
}

ValueKey<String> _offlineKey(Track t) =>
    ValueKey<String>('track_offline_badge_${t.source}:${t.id}');

ValueKey<String> _downloadingKey(Track t) =>
    ValueKey<String>('track_downloading_badge_${t.source}:${t.id}');

void main() {
  late _FakeOfflineCore fakeCore;
  late Directory isolatedSupportDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    isolatedSupportDir = Directory.systemTemp.createTempSync('poly_dl_badge_');
    debugOfflineSupportDirProvider = () async => isolatedSupportDir;
    fakeCore = _FakeOfflineCore();
    RustLib.initMock(api: fakeCore);
    app_main.audio = _FakeAudioHandler(currentTrack: _sampleTracks.first);
  });

  tearDownAll(() {
    debugOfflineSupportDirProvider = null;
    if (isolatedSupportDir.existsSync()) {
      try {
        isolatedSupportDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() {
    fakeCore.reset();
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
    themeAccent.value = '#00D2FF';
    appGradient.value = const AppGradient();
    animQuality.value = AnimationQuality.smooth;
    playlistsSync = null;
    resetLibraryMemoryCaches();
    resetDesktopLibraryMemoryCache();
    TileOrder.instance.resetForTest();
    OfflineManager.instance.resetForTests();
    app_main.audio = _FakeAudioHandler(currentTrack: _sampleTracks.first);
  });

  tearDown(() {
    themePreset.value = defaultThemePresetId;
    playlistsSync = null;
    resetLibraryMemoryCaches();
    resetDesktopLibraryMemoryCache();
    TileOrder.instance.resetForTest();
    OfflineManager.instance.resetForTests();
    debugDefaultTargetPlatformOverride = null;
  });

  group('Mobile PlaylistPage & FavoritesPage download status indicators', () {
    testWidgets(
      'shows crisp monochrome downloaded badge inline before artist (incl. playing track), hides on non-downloaded, and uses single shared FFI fetch',
      (tester) async {
        fakeCore.markDownloaded(_sampleTracks[0]); // also currently playing!
        fakeCore.markDownloaded(_sampleTracks[1]);

        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final theme = resolveAppTheme(
          presetId: flowDarkPresetId,
          accentId: themeAccent.value,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: const PlaylistPage(id: 'pl-dl'),
          ),
        );
        await _pumpFrames(tester);

        // Downloaded tracks show monochrome badge; non-downloaded tracks show NONE.
        expect(find.byKey(_offlineKey(_sampleTracks[0])), findsOneWidget);
        expect(find.byKey(_offlineKey(_sampleTracks[1])), findsOneWidget);
        expect(find.byKey(_offlineKey(_sampleTracks[2])), findsNothing);
        expect(find.byKey(_offlineKey(_sampleTracks[3])), findsNothing);
        expect(find.byKey(_offlineKey(_sampleTracks[4])), findsNothing);

        // O(1) cache verification: 5 track rows must NOT trigger 5 FFI fetches.
        expect(fakeCore.exportsCount, lessThanOrEqualTo(2));

        // Verify Tooltip message and Flow Matrix monochrome ink alpha (~0.68).
        final badgeIcon = tester.widget<Icon>(
          find.byKey(_offlineKey(_sampleTracks[0])),
        );
        expect(badgeIcon.size, inInclusiveRange(13.0, 14.0));
        expect(badgeIcon.color, const Color(0xFFF6F6F8).withValues(alpha: 0.68));
        final tooltip = tester.widget<Tooltip>(
          find.ancestor(
            of: find.byKey(_offlineKey(_sampleTracks[0])),
            matching: find.byType(Tooltip),
          ),
        );
        expect(tooltip.message, 'Скачано');

        // Inline placement check: badge sits right before Artist text on same baseline.
        final badgeRect = tester.getRect(find.byKey(_offlineKey(_sampleTracks[0])));
        final subtitleRect = tester.getRect(find.text('Молчат Дома · SoundCloud'));
        expect(badgeRect.right, lessThanOrEqualTo(subtitleRect.left + 0.5));
        expect((badgeRect.center.dy - subtitleRect.center.dy).abs(), lessThan(4.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'live-transitions downloading -> downloaded -> removed in PlaylistPage without reopening',
      (tester) async {
        final target = _sampleTracks[2];
        final gate = Completer<void>();
        fakeCore.downloadGates['${target.source}:${target.id}'] = gate;

        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#00D2FF'),
            home: const PlaylistPage(id: 'pl-dl'),
          ),
        );
        await _pumpFrames(tester);

        expect(find.byKey(_offlineKey(target)), findsNothing);
        expect(find.byKey(_downloadingKey(target)), findsNothing);

        // 1. Start batch download -> immediately shows compact monochrome progress ring.
        final batchFuture = OfflineManager.instance.downloadBatch(
          null,
          targetId: 'pl-dl',
          label: 'Ночной драйв',
          tracks: [target],
          silent: true,
        );
        await _pumpFrames(tester, count: 3);

        expect(find.byKey(_downloadingKey(target)), findsOneWidget);
        expect(find.byKey(_offlineKey(target)), findsNothing);
        final ring = tester.widget<CircularProgressIndicator>(
          find.descendant(
            of: find.byKey(_downloadingKey(target)),
            matching: find.byType(CircularProgressIndicator),
          ),
        );
        expect(ring.strokeWidth, closeTo(1.6, 0.05));
        expect(ring.color, const Color(0xFFF6F6F8).withValues(alpha: 0.78));

        // 2. Complete download -> live-transitions to downloaded badge!
        gate.complete();
        await tester.runAsync(() => batchFuture);
        await _pumpFrames(tester, count: 4);

        expect(find.byKey(_downloadingKey(target)), findsNothing);
        expect(find.byKey(_offlineKey(target)), findsOneWidget);

        // 3. Remove download -> badge immediately disappears!
        await tester.runAsync(
          () => OfflineManager.instance.removeDownloads([target]),
        );
        await _pumpFrames(tester, count: 4);

        expect(find.byKey(_offlineKey(target)), findsNothing);
        expect(find.byKey(_downloadingKey(target)), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'reacts live to single-track downloadTrack / removeTrackDownload and determinate progress updates',
      (tester) async {
        final target = _sampleTracks[3];
        final gate = Completer<void>();
        fakeCore.downloadGates['${target.source}:${target.id}'] = gate;

        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        late BuildContext capturedCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#00D2FF'),
            home: Builder(
              builder: (ctx) {
                capturedCtx = ctx;
                return const PlaylistPage(id: 'pl-dl');
              },
            ),
          ),
        );
        await _pumpFrames(tester);

        // Determinate progress update via OfflineManager.setTrackDownloadProgress.
        OfflineManager.instance.setTrackDownloadProgress(target.source, target.id, 0.58);
        await tester.pump();
        expect(find.byKey(_downloadingKey(target)), findsOneWidget);
        final detRing = tester.widget<CircularProgressIndicator>(
          find.descendant(
            of: find.byKey(_downloadingKey(target)),
            matching: find.byType(CircularProgressIndicator),
          ),
        );
        expect(detRing.value, closeTo(0.58, 0.001));
        OfflineManager.instance.setTrackDownloadProgress(target.source, target.id, null);
        await tester.pump();
        expect(find.byKey(_downloadingKey(target)), findsNothing);

        // Single-track downloadTrack (artist_page.dart) -> progress ring -> downloaded -> removed.
        final dlFuture = downloadTrack(capturedCtx, target);
        await _pumpFrames(tester, count: 3);
        expect(find.byKey(_downloadingKey(target)), findsOneWidget);

        gate.complete();
        await tester.runAsync(() => dlFuture);
        await _pumpFrames(tester, count: 4);
        expect(find.byKey(_downloadingKey(target)), findsNothing);
        expect(find.byKey(_offlineKey(target)), findsOneWidget);

        await tester.runAsync(() => removeTrackDownload(target));
        await _pumpFrames(tester, count: 4);
        expect(find.byKey(_offlineKey(target)), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'works cleanly in Flow Paper (#F4F3EE), narrow 320px width, FavoritesPage, and reorder mode without overflow',
      (tester) async {
        themePreset.value = flowLightPresetId;
        appLang.value = 'en';
        fakeCore.markDownloaded(_sampleTracks[0]);
        fakeCore.markDownloaded(_sampleTracks[2]);

        await tester.binding.setSurfaceSize(const Size(320, 640));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: resolveAppTheme(presetId: flowLightPresetId, accentId: '#00D2FF'),
            home: const FavoritesPage(),
          ),
        );
        await _pumpFrames(tester);

        expect(find.byKey(_offlineKey(_sampleTracks[0])), findsOneWidget);
        expect(find.byKey(_offlineKey(_sampleTracks[2])), findsOneWidget);
        expect(find.byKey(_offlineKey(_sampleTracks[1])), findsNothing);

        // Flow Paper uses dark monochrome ink (#101012 @ 0.68).
        final icon = tester.widget<Icon>(find.byKey(_offlineKey(_sampleTracks[0])));
        expect(icon.color, const Color(0xFF101012).withValues(alpha: 0.68));
        final tooltip = tester.widget<Tooltip>(
          find.ancestor(
            of: find.byKey(_offlineKey(_sampleTracks[0])),
            matching: find.byType(Tooltip),
          ),
        );
        expect(tooltip.message, 'Downloaded');

        // Enter reorder mode on narrow 320px screen -> badges & drag handles coexist with ZERO overflow!
        await tester.tap(find.byKey(const ValueKey('favorites_more_btn')));
        await _pumpFrames(tester, count: 4);
        await tester.tap(find.byKey(const ValueKey('favorites_menu_reorder_tile')));
        await _pumpFrames(tester, count: 4);

        expect(find.byIcon(Icons.drag_handle_rounded), findsWidgets);
        expect(find.byKey(_offlineKey(_sampleTracks[0])), findsOneWidget);
        expect(find.byKey(_offlineKey(_sampleTracks[2])), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'never renders badge for source == local tracks',
      (tester) async {
        const localTrack = Track(
          source: 'local',
          id: 'file-1',
          title: 'Local Demo',
          artist: 'Me',
          artwork: null,
          durationSec: 180,
          url: 'file:///demo.mp3',
        );
        fakeCore.markDownloaded(localTrack);
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: TrackDownloadBadge(
                track: localTrack,
                color: Colors.white,
                progressColor: Colors.white,
              ),
            ),
          ),
        );
        await _pumpFrames(tester, count: 2);
        expect(find.byKey(_offlineKey(localTrack)), findsNothing);
        expect(find.byKey(_downloadingKey(localTrack)), findsNothing);
      },
    );

    testWidgets(
      'resetForAccountSwitch notifies mounted badges when prior cache was empty or fetch was in-flight',
      (tester) async {
        final target = _sampleTracks[0];

        // Case 1: Account A had an in-flight downloadsExport() when account switch happens.
        final firstGate = Completer<void>();
        fakeCore.exportGate = firstGate;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TrackDownloadBadge(
                track: target,
                color: Colors.white,
                progressColor: Colors.white,
              ),
            ),
          ),
        );
        await tester.pump();
        expect(fakeCore.exportsCount, 1);
        expect(find.byKey(_offlineKey(target)), findsNothing);

        // Switch to Account B (which has target downloaded) while Account A fetch is still in flight.
        fakeCore.exportGate = null;
        fakeCore.markDownloaded(target);
        OfflineManager.instance.resetForAccountSwitch();

        // Complete stale Account A fetch; generation check must drop it while mounted badge refreshes for Account B.
        firstGate.complete();
        await _pumpFrames(tester, count: 4);

        expect(fakeCore.exportsCount, greaterThanOrEqualTo(2));
        expect(find.byKey(_offlineKey(target)), findsOneWidget);

        // Case 2: Account B switches to Account C (empty cache -> cached empty {}), then to Account D (downloaded).
        fakeCore.downloadedByKey.clear();
        OfflineManager.instance.resetForAccountSwitch();
        await _pumpFrames(tester, count: 4);
        expect(find.byKey(_offlineKey(target)), findsNothing);
        expect(OfflineManager.instance.peekDownloadedKeys(), isEmpty);

        // Account C cached empty `{}` -> switch to Account D without bumping downloadsVersion.
        fakeCore.markDownloaded(target);
        OfflineManager.instance.resetForAccountSwitch();
        await _pumpFrames(tester, count: 4);

        expect(find.byKey(_offlineKey(target)), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Desktop DesktopLibraryView playlist & Favorites download indicators', () {
    testWidgets(
      'renders inline monochrome badges in Desktop playlist view (Flow Matrix & Flow Paper) and live-transitions states',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        try {
          fakeCore.markDownloaded(_sampleTracks[0]);
          fakeCore.markDownloaded(_sampleTracks[1]);

          final target = _sampleTracks[2];
          final gate = Completer<void>();
          fakeCore.downloadGates['${target.source}:${target.id}'] = gate;

          await tester.binding.setSurfaceSize(const Size(1280, 820));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final nav = DesktopNavController();
          addTearDown(nav.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#00D2FF'),
              home: Scaffold(
                backgroundColor: const Color(0xFF000000),
                body: DesktopLibraryView(
                  nav: nav,
                  playlistId: 'pl-dl',
                ),
              ),
            ),
          );
          await _pumpFrames(tester, count: 6);

          expect(find.byKey(_offlineKey(_sampleTracks[0])), findsOneWidget);
          expect(find.byKey(_offlineKey(_sampleTracks[1])), findsOneWidget);
          expect(find.byKey(_offlineKey(target)), findsNothing);

          // Inline before artist name on Desktop too.
          final badgeRect = tester.getRect(find.byKey(_offlineKey(_sampleTracks[0])));
          final artistRect = tester.getRect(find.text('Молчат Дома'));
          expect(badgeRect.right, lessThanOrEqualTo(artistRect.left + 0.5));
          expect((badgeRect.center.dy - artistRect.center.dy).abs(), lessThan(4.0));

          // Live download -> downloaded -> removed transition in Desktop playlist!
          final dlFuture = OfflineManager.instance.downloadBatch(
            null,
            targetId: 'pl-dl',
            label: 'Ночной драйв',
            tracks: [target],
            silent: true,
          );
          await _pumpFrames(tester, count: 3);
          expect(find.byKey(_downloadingKey(target)), findsOneWidget);

          gate.complete();
          await tester.runAsync(() => dlFuture);
          await _pumpFrames(tester, count: 4);
          expect(find.byKey(_downloadingKey(target)), findsNothing);
          expect(find.byKey(_offlineKey(target)), findsOneWidget);

          await tester.runAsync(
            () => OfflineManager.instance.removeDownloads([target]),
          );
          await _pumpFrames(tester, count: 4);
          expect(find.byKey(_offlineKey(target)), findsNothing);

          // Verify Desktop Favorites view in Flow Paper (#F4F3EE).
          themePreset.value = flowLightPresetId;
          await tester.pumpWidget(
            MaterialApp(
              theme: resolveAppTheme(presetId: flowLightPresetId, accentId: '#00D2FF'),
              home: Scaffold(
                backgroundColor: const Color(0xFFF4F3EE),
                body: DesktopLibraryView(
                  nav: nav,
                  favoritesOnly: true,
                ),
              ),
            ),
          );
          await _pumpFrames(tester, count: 6);

          expect(find.byKey(_offlineKey(_sampleTracks[0])), findsOneWidget);
          expect(find.byKey(_offlineKey(_sampleTracks[1])), findsOneWidget);
          final lightIcon = tester.widget<Icon>(
            find.byKey(_offlineKey(_sampleTracks[0])),
          );
          expect(lightIcon.color, const Color(0xFF111214).withValues(alpha: 0.68));
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });

  testWidgets(
    'Visual capture: Playlist with 2 downloaded, 1 actively downloading, and 2 non-downloaded tracks (Flow Matrix 390x844 @ 2x)',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        if (_captureBadgePng.isNotEmpty) {
          await _loadRealFonts();
        }

        // 2 downloaded (tracks 0 & 1), 1 actively downloading (track 2 @ 64%), 2 non-downloaded (tracks 3 & 4).
        fakeCore.markDownloaded(_sampleTracks[0]);
        fakeCore.markDownloaded(_sampleTracks[1]);
        OfflineManager.instance.setTrackDownloadProgress(
          _sampleTracks[2].source,
          _sampleTracks[2].id,
          0.64,
        );

        const logicalSize = Size(390, 844);
        const dpr = 2.0;
        tester.view.devicePixelRatio = dpr;
        tester.view.physicalSize =
            Size(logicalSize.width * dpr, logicalSize.height * dpr);
        addTearDown(tester.view.reset);

        final theme = resolveAppTheme(
          presetId: flowDarkPresetId,
          accentId: '#00D2FF',
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: const ValueKey('capture_dl_badges_root'),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: theme,
              darkTheme: theme,
              themeMode: ThemeMode.dark,
              home: const PlaylistPage(id: 'pl-dl'),
            ),
          ),
        );
        await _pumpFrames(tester, count: 8);

        // Assert exact badge states on all 5 rows.
        expect(find.byKey(_offlineKey(_sampleTracks[0])), findsOneWidget);
        expect(find.byKey(_offlineKey(_sampleTracks[1])), findsOneWidget);
        expect(find.byKey(_downloadingKey(_sampleTracks[2])), findsOneWidget);
        expect(find.byKey(_offlineKey(_sampleTracks[3])), findsNothing);
        expect(find.byKey(_downloadingKey(_sampleTracks[3])), findsNothing);
        expect(find.byKey(_offlineKey(_sampleTracks[4])), findsNothing);
        expect(find.byKey(_downloadingKey(_sampleTracks[4])), findsNothing);
        expect(tester.takeException(), isNull);

        if (_captureBadgePng.isNotEmpty) {
          final outFile = File(_captureBadgePng);
          if (!outFile.parent.existsSync()) {
            outFile.parent.createSync(recursive: true);
          }
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(const ValueKey('capture_dl_badges_root')),
          );
          final bytes = await tester.runAsync<Uint8List?>(() async {
            final image = await boundary.toImage(pixelRatio: dpr);
            final byteData =
                await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            return byteData?.buffer.asUint8List();
          });
          expect(bytes, isNotNull, reason: 'Failed to encode PNG capture');
          outFile.writeAsBytesSync(bytes!);
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
