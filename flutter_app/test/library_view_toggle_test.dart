import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/library_page.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart' show defaultThemePresetId, flowDarkPresetId, themePreset;
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/wave_feedback.dart';
import 'package:poly_music/web_core.dart';

const List<Track> _testTracks = [
  Track(
    source: 'soundcloud',
    id: 'sc-1',
    title: 'Судно',
    artist: 'Молчат Дома',
    artwork: null,
    durationSec: 215,
    url: 'http://127.0.0.1:0/sc-1',
  ),
  Track(
    source: 'youtube',
    id: 'yt-2',
    title: 'Heaven or Las Vegas',
    artist: 'Cocteau Twins',
    artwork: null,
    durationSec: 298,
    url: 'http://127.0.0.1:0/yt-2',
  ),
  Track(
    source: 'bandcamp',
    id: 'bc-3',
    title: 'На заре',
    artist: 'Альянс',
    artwork: null,
    durationSec: 342,
    url: 'http://127.0.0.1:0/bc-3',
  ),
  Track(
    source: 'local',
    id: 'loc-4',
    title: 'Ночной бит',
    artist: 'Poly',
    artwork: null,
    durationSec: 120,
    url: 'http://127.0.0.1:0/loc-4',
  ),
];

class _StubAudioPlayer implements AudioPlayer, PolyPlayerView {
  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();
  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();
  @override
  Duration? get duration => const Duration(seconds: 215);
  @override
  Duration get position => Duration.zero;
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  bool get playing => false;
  @override
  int? get currentIndex => 0;
  @override
  double get speed => 1.0;
  @override
  LoopMode get loopMode => LoopMode.off;
  @override
  bool get hasNext => false;
  @override
  bool get hasPrevious => false;
  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> seek(Duration? position, {int? index}) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  @override
  final PolyPlayerView player = _StubAudioPlayer();
  @override
  RoomLink? room;
  @override
  int windowStart = 0;
  @override
  int get globalIndex => 0;
  @override
  List<Track> get queueFromWindow => tracks;
  @override
  List<Track> tracks = List<Track>.of(_testTracks);
  @override
  Track? get current => tracks.isEmpty ? null : tracks.first;
  @override
  DateTime? sleepAt;
  @override
  int? sleepAfterTracks;
  @override
  set messenger(ScaffoldMessengerState? m) {}
  @override
  int fadeSec = 0;
  @override
  bool isWave = false;
  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);
  @override
  final ValueNotifier<bool> fast = ValueNotifier<bool>(false);
  @override
  String? loopKey;
  @override
  bool loopOn(Track t) => loopKey == '${t.source}:${t.id}';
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
    isWave = wave;
    if (shuffle != null) shuffleOn.value = shuffle;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestLibraryCore extends WebRustCore {
  final Map<String, String> settings = {'import_offered': '1'};
  final Set<String> downloadedKeys = {'youtube:yt-2'};

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async => settings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    settings[key] = value;
  }

  @override
  Future<List<Track>> crateApiLibraryFavorites() async => _testTracks;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => [
        PlaylistInfo(
          id: 'pl-alpha',
          name: 'Пост-панк волна',
          tracks: [_testTracks[0], _testTracks[2]],
        ),
        PlaylistInfo(
          id: 'pl-beta',
          name: 'Дрим-поп',
          tracks: [_testTracks[1]],
        ),
        PlaylistInfo(
          id: 'pl-gamma',
          name: 'Пустой плейлист',
          tracks: const [],
        ),
      ];

  @override
  Future<bool> crateApiCoreIsDownloaded({
    required String source,
    required String id,
  }) async =>
      downloadedKeys.contains('$source:$id');

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 120, hours: 8.5, topArtist: 'Молчат Дома');

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({required int limit}) async => const [
        ('Молчат Дома', 50),
      ];
}

Future<void> _pumpSettled(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  late _TestLibraryCore fakeCore;

  setUpAll(() {
    fakeCore = _TestLibraryCore();
    RustLib.initMock(api: fakeCore);
    audio = _StubAudioHandler();
  });

  setUp(() {
    appLang.value = 'ru';
    themePreset.value = 'obsidian_violet';
    fakeCore.settings
      ..clear()
      ..['import_offered'] = '1';
    TileOrder.instance.resetForTest();
    WaveFeedback.clear();
  });

  tearDown(() {
    themePreset.value = defaultThemePresetId;
  });

  testWidgets(
    'Медиатека Grid ↔ List toggle renders Spotify-style rows, preserves Любимое + playlists, supports reorder & persists across rebuilds',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(412, 915));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // Customize Любимое icon & palette and pin pl-beta before mounting.
      await TileOrder.instance.setFavVisual(icon: 'star', style: 'ocean');
      await TileOrder.instance.togglePin('pl-beta');

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LibraryPage()),
        ),
      );
      await _pumpSettled(tester);

      // 1. Starts in Grid mode: shows List toggle icon ('Вид списка') and GridView.
      expect(TileOrder.instance.isListView, isFalse);
      expect(find.byTooltip('Вид списка'), findsOneWidget);
      expect(find.byIcon(Icons.format_list_bulleted_rounded), findsOneWidget);
      expect(find.byType(SliverGrid), findsOneWidget);
      expect(find.byType(SliverReorderableList), findsNothing);
      expect(find.text('Любимое'), findsOneWidget);
      expect(find.text('Пост-панк волна'), findsOneWidget);
      expect(find.text('Дрим-поп'), findsOneWidget);

      // 2. Tap toggle -> switches to List ('в ряд') mode.
      await tester.tap(find.byTooltip('Вид списка'));
      await _pumpSettled(tester);

      expect(TileOrder.instance.isListView, isTrue);
      expect(fakeCore.settings['tiles_view'], 'list');
      expect(find.byTooltip('Вид плитками'), findsOneWidget);
      expect(find.byIcon(Icons.grid_view_rounded), findsOneWidget);
      expect(find.byType(SliverReorderableList), findsOneWidget);

      // Preserves Любимое custom star icon, subtitles, downloaded & pinned indicators, 3-dots & drag handles.
      expect(find.byIcon(Icons.star_rounded), findsOneWidget);
      expect(find.text('Любимое · 4 трека'), findsOneWidget);
      expect(find.text('Плейлист · 2 трека'), findsOneWidget);
      expect(find.text('Плейлист · 1 трек'), findsOneWidget);
      expect(find.text('Плейлист · 0 треков'), findsOneWidget);
      expect(find.text('Новый плейлист'), findsOneWidget);
      expect(find.byIcon(Icons.push_pin_rounded), findsOneWidget);
      expect(find.byIcon(Icons.download_done_rounded), findsOneWidget);
      expect(find.byIcon(Icons.more_vert_rounded), findsNWidgets(4));
      expect(find.byIcon(Icons.drag_handle_rounded), findsNWidgets(4));

      // Verify 52x52 compact cover thumbnail geometry on list rows.
      final favCoverClip = find.ancestor(
        of: find.byIcon(Icons.star_rounded),
        matching: find.byType(SizedBox),
      );
      final coverBoxes = favCoverClip
          .evaluate()
          .map((e) => e.renderObject as RenderBox)
          .where((b) => (b.size.width - 52).abs() < 0.5 && (b.size.height - 52).abs() < 0.5)
          .toList();
      expect(coverBoxes, isNotEmpty);

      // 3. Open 3-dots customization menu on Любимое row.
      await tester.tap(find.byIcon(Icons.more_vert_rounded).first);
      await _pumpSettled(tester);
      expect(find.text('Оформление плитки'), findsOneWidget);
      expect(find.text('Слушать'), findsOneWidget);
      expect(find.text('Перемешать'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10)); // dismiss bottom sheet
      await _pumpSettled(tester);

      // 4. Reorder via drag handle without gesture conflicts.
      final orderBefore = List<String>.of(TileOrder.instance.order);
      expect(orderBefore.first, favTileId);
      final firstHandle = find.byIcon(Icons.drag_handle_rounded).first;
      await tester.drag(firstHandle, const Offset(0, 140));
      await _pumpSettled(tester);
      final orderAfter = List<String>.of(TileOrder.instance.order);
      expect(orderAfter, isNot(equals(orderBefore)));
      expect(orderAfter.first, isNot(equals(favTileId)));

      // 5. Unmount, cold-reset TileOrder in memory, and rebuild LibraryPage -> persists List mode & order!
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      TileOrder.instance.resetForTest();
      expect(TileOrder.instance.isListView, isFalse);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LibraryPage()),
        ),
      );
      await _pumpSettled(tester);

      expect(TileOrder.instance.isListView, isTrue);
      expect(TileOrder.instance.order, equals(orderAfter));
      expect(find.byTooltip('Вид плитками'), findsOneWidget);
      expect(find.byType(SliverReorderableList), findsOneWidget);
      expect(find.text('Любимое · 4 трека'), findsOneWidget);
    },
  );

  testWidgets(
    'Медиатека Grid ↔ List toggle works cleanly on Landscape (800x360) and Desktop (1080x800)',
    (tester) async {
      for (final size in [const Size(800, 360), const Size(1080, 800)]) {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.binding.setSurfaceSize(size);
        fakeCore.settings
          ..clear()
          ..['import_offered'] = '1'
          ..['tiles_view'] = 'grid';
        TileOrder.instance.resetForTest();

        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(size),
            home: const Scaffold(body: LibraryPage()),
          ),
        );
        await _pumpSettled(tester);
        expect(tester.takeException(), isNull);
        expect(find.byTooltip('Вид списка'), findsOneWidget);

        await tester.tap(find.byTooltip('Вид списка'));
        await _pumpSettled(tester);
        expect(tester.takeException(), isNull);
        expect(find.byTooltip('Вид плитками'), findsOneWidget);
        expect(find.byType(SliverReorderableList), findsOneWidget);
      }
      await tester.binding.setSurfaceSize(null);
    },
  );

  test('TileOrder sync JSON round-trips view mode and preserves extra web fields', () async {
    await TileOrder.instance.setFavVisual(icon: 'bolt', style: '#3b82f6');
    await TileOrder.instance.setView('list');

    final exported = jsonDecode(TileOrder.instance.exportSyncJson()) as Map<String, dynamic>;
    expect(exported['view'], 'list');
    expect((exported['fav'] as Map)['icon'], 'bolt');

    // Simulate incoming payload from Web with view='grid' and an extra unknown top-level field.
    final webPayload = jsonEncode({
      'order': ['pl-alpha', favTileId],
      'pinned': ['pl-alpha'],
      'fav': {'icon': 'diamond', 'style': 'emerald', 'cover': ''},
      'covers': {'pl-alpha': 'https://music.polyhrome.online/avatars/c1.jpg'},
      'view': 'grid',
      'web_custom_meta': {'compact': true},
    });

    await TileOrder.instance.importSyncJson(webPayload);
    expect(TileOrder.instance.view, 'grid');
    expect(TileOrder.instance.isListView, isFalse);
    expect(TileOrder.instance.favIcon, 'diamond');
    expect(TileOrder.instance.favStyle, 'emerald');
    expect(fakeCore.settings['tiles_view'], 'grid');

    // Flipping back to 'list' on mobile must preserve web_custom_meta on export!
    await TileOrder.instance.setView('list');
    final reExported = jsonDecode(TileOrder.instance.exportSyncJson()) as Map<String, dynamic>;
    expect(reExported['view'], 'list');
    expect(reExported['web_custom_meta'], equals({'compact': true}));
    expect(reExported['pinned'], equals(['pl-alpha']));

    // Backward compatibility: older payload without 'view' keeps existing view.
    await TileOrder.instance.importSyncJson(jsonEncode({
      'order': [favTileId, 'pl-alpha'],
    }));
    expect(TileOrder.instance.view, 'list');
  });

  test('WaveFeedback.claim prevents duplicate skip dispatch across concurrent wave & feedback calls', () {
    WaveFeedback.note('soundcloud', 'sc-1', 'Судно', 'Молчат Дома', 'skip', inWave: true);

    final firstClaim = WaveFeedback.claim();
    expect(firstClaim, hasLength(1));

    // Concurrent caller while first HTTP call is in-flight gets empty claim, preventing double-skip!
    final secondClaim = WaveFeedback.claim();
    expect(secondClaim, isEmpty);

    // New event arriving while first is in-flight can be claimed independently.
    WaveFeedback.note('youtube', 'yt-2', 'Heaven or Las Vegas', 'Cocteau Twins', 'like', inWave: true);
    final thirdClaim = WaveFeedback.claim();
    expect(thirdClaim, hasLength(1));
    expect(thirdClaim.single['id'], 'yt-2');

    // Releasing a failed batch makes it claimable again; consuming removes only completed events.
    WaveFeedback.release(firstClaim);
    WaveFeedback.consume(thirdClaim);
    final retryClaim = WaveFeedback.claim();
    expect(retryClaim, hasLength(1));
    expect(retryClaim.single['id'], 'sc-1');

    WaveFeedback.consume(retryClaim);
    expect(WaveFeedback.peek(), isEmpty);
  });

  testWidgets('Flow Matrix mobile Library defaults to 4-tab layout with Плейлисты active, Любимое tile inside, and no Любимое tab (375px & 394px)', (tester) async {
    themePreset.value = flowDarkPresetId;
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final width in const [375.0, 394.0]) {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.binding.setSurfaceSize(Size(width, 853));
      TileOrder.instance.resetForTest();
      resetLibraryMemoryCaches();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const Scaffold(body: LibraryPage()),
        ),
      );
      await _pumpSettled(tester);

      // 4 underline tabs: Плейлисты (default), Подписки, Загрузки, История — NO Любимое tab!
      expect(find.text('Плейлисты'), findsOneWidget);
      expect(find.text('Подписки'), findsOneWidget);
      expect(find.text('Загрузки'), findsOneWidget);
      expect(find.text('История'), findsOneWidget);
      expect(find.byKey(const ValueKey('flow_favorites_tab_play_btn')), findsNothing);

      // Grid/List toggle is available immediately on default tab 0 (Плейлисты).
      expect(find.byTooltip('Вид списка'), findsOneWidget);

      // Любимое appears ONCE — strictly as the first playlist tile inside Плейлисты.
      expect(find.text('Любимое'), findsOneWidget);
      expect(find.text('Пост-панк волна'), findsOneWidget);
      expect(find.text('Дрим-поп'), findsOneWidget);

      // All 4 tab labels stay on ONE single horizontal row.
      final yPl = tester.getCenter(find.text('Плейлисты')).dy;
      expect((tester.getCenter(find.text('Подписки')).dy - yPl).abs(), lessThan(4.0));
      expect((tester.getCenter(find.text('Загрузки')).dy - yPl).abs(), lessThan(4.0));
      expect((tester.getCenter(find.text('История')).dy - yPl).abs(), lessThan(4.0));

      // Любимое tile sits below the underline tabs row (i.e. inside the playlists grid, not in the tab bar).
      expect(tester.getCenter(find.text('Любимое')).dy, greaterThan(yPl + 24.0));
      expect(tester.takeException(), isNull);
    }
  });
}
