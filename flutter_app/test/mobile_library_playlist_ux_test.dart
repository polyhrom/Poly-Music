import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show AudioPlayer, LoopMode;
import 'package:poly_music/audio.dart' show PolyAudioHandler, PolyPlayerView, RoomLink;
import 'package:poly_music/flow_surface.dart' show FlowSurfaceCanvas;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/library_page.dart'
    show FavoritesPage, LibraryPage, PlaylistPage, playlistsSync, resetLibraryMemoryCaches;
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/offline_manager.dart' show OfflineManager;
import 'package:poly_music/selection.dart' show SelectionBar;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/library.dart' show FollowedArtist, PlaylistInfo, Stats;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart'
    show defaultThemePresetId, flowDarkPresetId, flowLightPresetId, themePreset;
import 'package:poly_music/tile_order.dart' show TileOrder;
import 'package:poly_music/web_core.dart';

const List<Track> _sampleTracks = <Track>[
  Track(
    source: 'soundcloud',
    id: 'tr-1',
    title: 'Судно',
    artist: 'Молчат Дома',
    artwork: null,
    durationSec: 215,
    url: 'http://127.0.0.1:0/tr-1',
  ),
  Track(
    source: 'youtube',
    id: 'tr-2',
    title: 'Nightcall',
    artist: 'Kavinsky',
    artwork: null,
    durationSec: 258,
    url: 'http://127.0.0.1:0/tr-2',
  ),
  Track(
    source: 'vk',
    id: 'tr-3',
    title: 'На заре',
    artist: 'Альянс',
    artwork: null,
    durationSec: 342,
    url: 'http://127.0.0.1:0/tr-3',
  ),
];

class _StubPlayer implements AudioPlayer, PolyPlayerView {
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
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  @override
  final PolyPlayerView player = _StubPlayer();
  @override
  RoomLink? room;
  @override
  int windowStart = 0;
  @override
  int get globalIndex => 0;
  @override
  List<Track> get queueFromWindow => tracks;
  @override
  List<Track> tracks = List<Track>.of(_sampleTracks);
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

class _FakeMobileLibraryCore extends WebRustCore {
  final Map<String, String> settings = {'import_offered': '1'};
  List<Track> favTracks = List<Track>.of(_sampleTracks);
  List<PlaylistInfo> storedPlaylists = <PlaylistInfo>[
    PlaylistInfo(
      id: 'pl-multi',
      name: 'Ночной драйв',
      tracks: List<Track>.of(_sampleTracks),
    ),
    PlaylistInfo(
      id: 'pl-single',
      name: 'Один трек',
      tracks: [_sampleTracks.first],
    ),
  ];
  final List<List<String>> playlistReorderCalls = [];
  final List<List<String>> favoritesReorderCalls = [];

  void reset() {
    settings
      ..clear()
      ..['import_offered'] = '1';
    favTracks = List<Track>.of(_sampleTracks);
    storedPlaylists = <PlaylistInfo>[
      PlaylistInfo(
        id: 'pl-multi',
        name: 'Ночной драйв',
        tracks: List<Track>.of(_sampleTracks),
      ),
      PlaylistInfo(
        id: 'pl-single',
        name: 'Один трек',
        tracks: [_sampleTracks.first],
      ),
    ];
    playlistReorderCalls.clear();
    favoritesReorderCalls.clear();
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
  Future<void> crateApiLibraryReorderFavorites({
    required List<Track> tracks,
  }) async {
    favTracks = List<Track>.of(tracks);
    favoritesReorderCalls.add([for (final t in tracks) t.id]);
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(storedPlaylists);

  @override
  Future<void> crateApiLibraryReorderPlaylistTracks({
    required String id,
    required List<Track> tracks,
  }) async {
    storedPlaylists = [
      for (final p in storedPlaylists)
        if (p.id == id)
          PlaylistInfo(id: p.id, name: p.name, tracks: List<Track>.of(tracks))
        else
          p,
    ];
    playlistReorderCalls.add([for (final t in tracks) t.id]);
  }

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [
        FollowedArtist(source: 'soundcloud', name: 'Молчат Дома'),
      ];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 42, hours: 3.2, topArtist: 'Молчат Дома');

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Молчат Дома', 21)];

  @override
  Future<bool> crateApiCoreIsDownloaded({
    required String source,
    required String id,
  }) async =>
      false;
}

Future<void> _pumpSettled(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  late _FakeMobileLibraryCore fakeCore;

  setUpAll(() {
    fakeCore = _FakeMobileLibraryCore();
    RustLib.initMock(api: fakeCore);
    audio = _StubAudioHandler();
  });

  setUp(() {
    fakeCore.reset();
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
    playlistsSync = null;
    resetLibraryMemoryCaches();
    TileOrder.instance.resetForTest();
    OfflineManager.instance.resetForTests();
  });

  tearDown(() {
    themePreset.value = defaultThemePresetId;
    playlistsSync = null;
    resetLibraryMemoryCaches();
    TileOrder.instance.resetForTest();
  });

  group('Mobile Library 4-tab Flow layout & swipe safe top inset', () {
    testWidgets(
      'renders 4 underline tabs (no Любимое tab), keeps Любимое as first playlist tile opening FavoritesPage, and respects status-bar padding',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const MediaQuery(
              data: MediaQueryData(
                size: Size(390, 844),
                padding: EdgeInsets.only(top: 48),
              ),
              child: Scaffold(body: LibraryPage()),
            ),
          ),
        );
        await _pumpSettled(tester);

        // 4 Flow underline tabs: Плейлисты, Подписки, Загрузки, История.
        expect(find.text('Плейлисты'), findsOneWidget);
        expect(find.text('Подписки'), findsOneWidget);
        expect(find.text('Загрузки'), findsOneWidget);
        expect(find.text('История'), findsOneWidget);

        // FlowSurfaceCanvas stays full-bleed from y = 0 while header shifts below statusTop (48px).
        final canvasRect = tester.getRect(find.byType(FlowSurfaceCanvas));
        expect(canvasRect.top, closeTo(0.0, 0.5));
        final headerTop = tester.getTopLeft(find.text('МЕДИАТЕКА')).dy;
        expect(headerTop, greaterThanOrEqualTo(56.0));

        // Grid/List toggle is visible on default tab 0 (Плейлисты).
        expect(find.byTooltip('Вид списка'), findsOneWidget);

        // «Любимое» appears ONCE — as the first playlist tile inside Плейлисты, NOT in the tab bar.
        final yTabBar = tester.getCenter(find.text('Плейлисты')).dy;
        expect(find.text('Любимое'), findsOneWidget);
        expect(tester.getCenter(find.text('Любимое')).dy, greaterThan(yTabBar + 24.0));
        expect(find.text('Ночной драйв'), findsOneWidget);

        // Switching to Подписки hides the Grid/List toggle; switching back to Плейлисты restores it.
        await tester.tap(find.text('Подписки'));
        await _pumpSettled(tester);
        expect(find.byTooltip('Вид списка'), findsNothing);

        await tester.tap(find.text('Загрузки'));
        await _pumpSettled(tester);
        expect(find.byTooltip('Вид списка'), findsNothing);

        await tester.ensureVisible(find.text('История'));
        await tester.pump();
        await tester.tap(find.text('История'));
        await _pumpSettled(tester);
        expect(find.byTooltip('Вид списка'), findsNothing);

        await tester.ensureVisible(find.text('Плейлисты'));
        await tester.pump();
        await tester.tap(find.text('Плейлисты'));
        await _pumpSettled(tester);
        expect(find.byTooltip('Вид списка'), findsOneWidget);

        // Tapping the Любимое playlist tile opens FavoritesPage.
        await tester.tap(find.text('Любимое'));
        await _pumpSettled(tester);
        expect(find.byType(FavoritesPage), findsOneWidget);
        expect(find.byKey(const ValueKey('favorites_more_btn')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'classic non-Flow LibraryPage applies top SafeArea padding cleanly',
      (tester) async {
        themePreset.value = 'obsidian_violet';
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const MediaQuery(
              data: MediaQueryData(
                size: Size(390, 844),
                padding: EdgeInsets.only(top: 48),
              ),
              child: Scaffold(body: LibraryPage()),
            ),
          ),
        );
        await _pumpSettled(tester);

        expect(tester.getTopLeft(find.text('Медиатека')).dy, greaterThanOrEqualTo(56.0));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('PlaylistPage & FavoritesPage reorder mode toggle via ⋮ menu', () {
    testWidgets(
      'PlaylistPage hides drag handles by default, toggles reorder mode via ⋮ → Изменить порядок, supports drag, and exits via Готово or search',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const PlaylistPage(id: 'pl-multi'),
          ),
        );
        await _pumpSettled(tester);

        // Default: ZERO drag handles, track durations visible, no Готово button.
        expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
        expect(find.byKey(const ValueKey('playlist_reorder_done_btn')), findsNothing);
        expect(find.text('3:35'), findsOneWidget);
        expect(find.text('4:18'), findsOneWidget);
        expect(find.byKey(const ValueKey('playlist_more_btn')), findsOneWidget);

        // Open ⋮ menu -> contains «Изменить порядок».
        await tester.tap(find.byKey(const ValueKey('playlist_more_btn')));
        await _pumpSettled(tester);
        expect(find.byKey(const ValueKey('playlist_menu_reorder_tile')), findsOneWidget);
        expect(find.text('Изменить порядок'), findsOneWidget);

        // Tap «Изменить порядок» -> drag handles appear & Готово button appears in AppBar.
        await tester.tap(find.byKey(const ValueKey('playlist_menu_reorder_tile')));
        await _pumpSettled(tester);

        expect(find.byIcon(Icons.drag_handle_rounded), findsNWidgets(3));
        expect(find.byKey(const ValueKey('playlist_reorder_done_btn')), findsOneWidget);
        expect(find.text('Готово'), findsOneWidget);
        expect(find.byKey(const ValueKey('playlist_more_btn')), findsNothing);

        // Dragging track #1 (Nightcall) above track #0 (Судно) triggers reorder callback.
        final handle1 = tester.getCenter(find.byIcon(Icons.drag_handle_rounded).at(1));
        final row0 = tester.getCenter(find.text('Судно'));
        final drag = await tester.startGesture(handle1);
        await tester.pump(const Duration(milliseconds: 20));
        final dy = row0.dy - handle1.dy;
        for (var s = 0; s < 5; s++) {
          await drag.moveBy(Offset(0, dy / 5));
          await tester.pump(const Duration(milliseconds: 40));
        }
        await drag.up();
        await _pumpSettled(tester);
        expect(fakeCore.playlistReorderCalls, isNotEmpty);
        expect(fakeCore.playlistReorderCalls.last.first, 'tr-2');

        // Tap «Готово» -> disables drag handles and restores ⋮ button & durations.
        await tester.tap(find.byKey(const ValueKey('playlist_reorder_done_btn')));
        await _pumpSettled(tester);

        expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
        expect(find.byKey(const ValueKey('playlist_reorder_done_btn')), findsNothing);
        expect(find.byKey(const ValueKey('playlist_more_btn')), findsOneWidget);
        expect(find.text('3:35'), findsOneWidget);

        // Re-enter reorder mode and verify opening search auto-exits reorder mode.
        await tester.tap(find.byKey(const ValueKey('playlist_more_btn')));
        await _pumpSettled(tester);
        await tester.tap(find.byKey(const ValueKey('playlist_menu_reorder_tile')));
        await _pumpSettled(tester);
        expect(find.byIcon(Icons.drag_handle_rounded), findsNWidgets(3));

        await tester.tap(find.byTooltip('Поиск в плейлисте'));
        await _pumpSettled(tester);
        expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
        expect(find.byKey(const ValueKey('playlist_reorder_done_btn')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'PlaylistPage hides Изменить порядок inside ⋮ menu when playlist has <= 1 track',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const PlaylistPage(id: 'pl-single'),
          ),
        );
        await _pumpSettled(tester);

        await tester.tap(find.byKey(const ValueKey('playlist_more_btn')));
        await _pumpSettled(tester);
        expect(find.byKey(const ValueKey('playlist_menu_reorder_tile')), findsNothing);
        expect(find.text('Изменить порядок'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'FavoritesPage hides drag handles by default, toggles reorder mode via ⋮ → Изменить порядок (clearing active selection), and exits via Готово',
      (tester) async {
        themePreset.value = flowLightPresetId;
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.light(useMaterial3: true),
            home: const FavoritesPage(),
          ),
        );
        await _pumpSettled(tester);

        // Default: ZERO drag handles, track durations shown.
        expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
        expect(find.byKey(const ValueKey('playlist_reorder_done_btn')), findsNothing);
        expect(find.text('3:35'), findsOneWidget);

        // Select a track first via long-press, then enter reorder mode -> selection must clear!
        final trackCenter = tester.getCenter(find.text('Nightcall'));
        final lp = await tester.startGesture(trackCenter);
        await tester.pump(const Duration(milliseconds: 650));
        await lp.up();
        await _pumpSettled(tester);
        expect(find.byType(SelectionBar), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('favorites_more_btn')));
        await _pumpSettled(tester);
        expect(find.byKey(const ValueKey('favorites_menu_reorder_tile')), findsOneWidget);
        expect(find.text('Изменить порядок'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('favorites_menu_reorder_tile')));
        await _pumpSettled(tester);

        expect(find.byType(SelectionBar), findsNothing);
        expect(find.byIcon(Icons.drag_handle_rounded), findsNWidgets(3));
        expect(find.byKey(const ValueKey('playlist_reorder_done_btn')), findsOneWidget);

        // Tap «Готово» -> back to clean default view.
        await tester.tap(find.byKey(const ValueKey('playlist_reorder_done_btn')));
        await _pumpSettled(tester);

        expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
        expect(find.byKey(const ValueKey('playlist_reorder_done_btn')), findsNothing);
        expect(find.byKey(const ValueKey('favorites_more_btn')), findsOneWidget);
        expect(find.text('3:35'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Long-press track opens compact SelectionBar (height < 100px, never full-screen)', () {
    testWidgets(
      'PlaylistPage long-press mounts compact SelectionBar (< 100px) and keeps track list visible',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const PlaylistPage(id: 'pl-multi'),
          ),
        );
        await _pumpSettled(tester);

        final target = find.text('Nightcall');
        expect(target, findsOneWidget);
        final gesture = await tester.startGesture(tester.getCenter(target));
        await tester.pump(const Duration(milliseconds: 650));
        await tester.pump(const Duration(milliseconds: 100));

        final bar = find.byType(SelectionBar);
        expect(bar, findsOneWidget);
        final rect = tester.getRect(bar);
        expect(rect.height, greaterThan(40.0));
        expect(
          rect.height,
          lessThan(100.0),
          reason: 'SelectionBar in PlaylistPage must stay compact (<100px), got $rect',
        );
        // Tracks remain visible (not crushed to 0px height).
        expect(find.text('Судно'), findsOneWidget);
        expect(find.text('Nightcall'), findsOneWidget);

        await gesture.up();
        await _pumpSettled(tester);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'FavoritesPage long-press mounts compact SelectionBar (< 100px) and keeps track list visible',
      (tester) async {
        themePreset.value = flowLightPresetId;
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.light(useMaterial3: true),
            home: const FavoritesPage(),
          ),
        );
        await _pumpSettled(tester);

        final target = find.text('Nightcall');
        expect(target, findsOneWidget);
        final gesture = await tester.startGesture(tester.getCenter(target));
        await tester.pump(const Duration(milliseconds: 650));
        await tester.pump(const Duration(milliseconds: 100));

        final bar = find.byType(SelectionBar);
        expect(bar, findsOneWidget);
        final rect = tester.getRect(bar);
        expect(rect.height, greaterThan(40.0));
        expect(
          rect.height,
          lessThan(100.0),
          reason: 'SelectionBar in FavoritesPage must stay compact (<100px), got $rect',
        );
        expect(find.text('Судно'), findsOneWidget);
        expect(find.text('Nightcall'), findsOneWidget);

        await gesture.up();
        await _pumpSettled(tester);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
