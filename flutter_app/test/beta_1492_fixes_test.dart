import 'dart:ui' show PointerDeviceKind;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/album_page.dart'
    show AlbumData, AlbumPage, clearTrackAlbumCache, debugAlbumFetcher;
import 'package:poly_music/anim_settings.dart' show AnimationQuality, animQuality;
import 'package:poly_music/api.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopAlbumView;
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/import_page.dart'
    show parseServerImportList, shouldTryServerImportFallback;
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/maintenance.dart'
    show MaintenanceBanner, MaintenanceController;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart';

class _FakeCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<String> deletedPlaylistIds = [];
  List<PlaylistInfo> mockPlaylists = [];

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
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => mockPlaylists;

  @override
  Future<void> crateApiLibraryDeletePlaylist({required String id}) async {
    deletedPlaylistIds.add(id);
    mockPlaylists = mockPlaylists.where((p) => p.id != id).toList();
  }

  @override
  Future<List<Track>> crateApiLibraryFavorites() async => const [];

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async => const [];

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      false;

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => const [];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 0, hours: 0.0);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];

  @override
  Future<List<String>> crateApiWinAudioWinAudioListDevices() async => const [];

  @override
  Future<void> crateApiWinAudioWinAudioSetDevice({String? name}) async {}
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
    if (call.method == 'isWindowMaximized') return false;
    return null;
  });
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
}

class _StubPlayerView implements PolyPlayerView {
  @override
  bool get playing => false;
  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();
  @override
  Duration get position => Duration.zero;
  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();
  @override
  Duration? get duration => Duration.zero;
  @override
  Stream<Duration?> get durationStream => const Stream<Duration?>.empty();
  @override
  int? get currentIndex => null;
  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();
  @override
  LoopMode get loopMode => LoopMode.off;
  @override
  Stream<LoopMode> get loopModeStream => const Stream<LoopMode>.empty();
  @override
  double get speed => 1.0;
  @override
  ProcessingState get processingState => ProcessingState.idle;
  @override
  Duration get bufferedPosition => Duration.zero;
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
  final _player = _StubPlayerView();
  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);
  @override
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(0.5);
  @override
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);
  @override
  List<Track> tracks = const [];
  @override
  bool isWave = false;
  @override
  DateTime? sleepAt;
  @override
  int? sleepAfterTracks;
  @override
  RoomLink? room;
  @override
  Track? get current => null;
  @override
  PolyPlayerView get player => _player;
  @override
  bool loopOn(Track t) => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _FakeCore fakeCore;
  late AnimationQuality prevAnim;

  setUpAll(() {
    fakeCore = _FakeCore();
    RustLib.initMock(api: fakeCore);
    audio = _StubAudioHandler();
  });

  setUp(() {
    prevAnim = animQuality.value;
    animQuality.value = AnimationQuality.off;
    fakeCore.settings.clear();
    fakeCore.deletedPlaylistIds.clear();
    fakeCore.mockPlaylists = [];
    debugAlbumFetcher = null;
    clearTrackAlbumCache();
    MaintenanceController.instance.resetForTest();
  });

  tearDown(() async {
    animQuality.value = prevAnim;
    debugAlbumFetcher = null;
    clearTrackAlbumCache();
    MaintenanceController.instance.resetForTest();
    Api.instance.account.value = null;
    desktopUiZoom.value = 1.0;
    await WinPlatformService.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'Sidebar playlist popup menu Delete still fires after mouse exits row',
    (tester) async {
      _installDesktopChannelMock();
      fakeCore.mockPlaylists = const [
        PlaylistInfo(id: 'pl-serega', name: 'СЕРЁГА', tracks: []),
      ];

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

        final rowFinder = find.text('СЕРЁГА');
        expect(rowFinder, findsOneWidget);

        // Hover over the playlist row in sidebar so '⋯' appears.
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(rowFinder));
        await tester.pump();

        final moreIcon = find.descendant(
          of: find.ancestor(of: rowFinder, matching: find.byType(Row)).first,
          matching: find.byIcon(Icons.more_horiz_rounded),
        );
        expect(moreIcon, findsOneWidget);
        await tester.tap(moreIcon);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final deleteItem = find.text('Удалить');
        expect(deleteItem, findsOneWidget);

        // Move pointer completely outside the sidebar row (into the popup menu / far right),
        // triggering MouseRegion.onExit on the sidebar row BEFORE clicking Delete.
        await mouse.moveTo(const Offset(900, 500));
        await tester.pump();

        // Click 'Удалить' in the popup menu -> confirm dialog MUST open!
        await tester.tap(deleteItem);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.text('Удалить плейлист?'), findsOneWidget);

        // Confirm deletion.
        await tester.tap(find.widgetWithText(FilledButton, 'Удалить'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(fakeCore.deletedPlaylistIds, ['pl-serega']);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 350));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'DesktopAlbumView always displays track covers even when all tracks share album art',
    (tester) async {
      const sameArt = 'https://example.com/album-cover.jpg';
      const tracks = [
        Track(
          source: 'youtube',
          id: 't1',
          title: 'наколки',
          artist: 'zhanulka',
          artwork: sameArt,
          durationSec: 123.0,
          url: 'http://127.0.0.1:0/t1',
        ),
        Track(
          source: 'youtube',
          id: 't2',
          title: 'не я',
          artist: 'zhanulka',
          artwork: null,
          durationSec: 107.0,
          url: 'http://127.0.0.1:0/t2',
        ),
      ];
      const album = AlbumData(
        id: 'alb-1',
        source: 'youtube',
        title: 'новый альбом про любовь',
        artist: 'zhanulka',
        artwork: sameArt,
        tracks: tracks,
      );
      debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async => album;

      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: Scaffold(
            body: DesktopAlbumView(
              nav: nav,
              seedTrack: tracks.first,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('наколки'), findsOneWidget);
      expect(find.text('не я'), findsOneWidget);
      // Both rows must render 42x42 cover slots (in widget tests artImage is bypassed to music_note placeholder).
      expect(find.byIcon(Icons.music_note_rounded), findsNWidgets(2));
    },
  );

  testWidgets(
    'Mobile AlbumPage displays track cover thumbnails even when tracks share album art',
    (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const sameArt = 'https://example.com/album-cover.jpg';
      const tracks = [
        Track(
          source: 'youtube',
          id: 'm1',
          title: 'наколки',
          artist: 'zhanulka',
          artwork: sameArt,
          durationSec: 123.0,
          url: 'http://127.0.0.1:0/m1',
        ),
        Track(
          source: 'youtube',
          id: 'm2',
          title: 'не я',
          artist: 'zhanulka',
          artwork: null,
          durationSec: 107.0,
          url: 'http://127.0.0.1:0/m2',
        ),
      ];
      const album = AlbumData(
        id: 'alb-2',
        title: 'новый альбом про любовь',
        artist: 'zhanulka',
        artwork: sameArt,
        source: 'youtube',
        tracks: tracks,
      );
      debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async => album;

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: AlbumPage(seedTrack: tracks.first),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('наколки'), findsOneWidget);
      expect(find.text('не я'), findsOneWidget);
      expect(find.byIcon(Icons.music_note_rounded), findsNWidgets(2));
    },
  );

  group('Spotify server import fallback helpers', () {
    test('shouldTryServerImportFallback filters syntax errors and enables Spotify retry', () {
      expect(
        shouldTryServerImportFallback(
          'https://open.spotify.com/playlist/0N1234567890',
          Exception('AnyhowException(Плейлист закрыт или не найден)'),
        ),
        isTrue,
      );
      expect(
        shouldTryServerImportFallback(
          'https://spotify.link/abc123',
          Exception('network'),
        ),
        isTrue,
      );
      expect(
        shouldTryServerImportFallback(
          'not a link',
          Exception('AnyhowException(Вставь ссылку на плейлист)'),
        ),
        isFalse,
      );
    });

    test('parseServerImportList builds ImportList and surfaces server errors', () {
      final list = parseServerImportList({
        'service': 'spotify',
        'name': 'My Playlist',
        'items': [
          {'title': 'Track A', 'artist': 'Artist A', 'duration_sec': 185.0},
          {
            'title': 'Track B',
            'artist': 'Artist B',
            'duration_sec': 200.0,
            'track': {
              'source': 'youtube',
              'id': 'yt-1',
              'title': 'Track B',
              'artist': 'Artist B',
              'artwork': 'https://img.example/b.jpg',
              'duration_sec': 200.0,
            },
          },
        ],
      });
      expect(list.service, 'spotify');
      expect(list.name, 'My Playlist');
      expect(list.items, hasLength(2));
      expect(list.items[0].track, isNull);
      expect(list.items[1].track?.id, 'yt-1');

      expect(
        () => parseServerImportList({'error': 'Плейлист закрыт или не найден'}),
        throwsException,
      );
    });
  });

  group('Maintenance banner and info dialog', () {
    testWidgets(
      'ignores blips & client network errors, activates on confirmed 2-probe outage or server flag, opens ? info dialog, dismisses and recovers',
      (tester) async {
        final ctrl = MaintenanceController.instance;
        var now = DateTime(2026, 12, 22, 12, 0, 0);
        ctrl.debugNow = () => now;

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const Scaffold(
              body: Column(
                children: [
                  MaintenanceBanner(desktop: true),
                  Expanded(child: SizedBox.shrink()),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Тех. работы'), findsNothing);

        // 1. Single HTTP 502/504 blip or client network errors MUST NOT flash banner.
        ctrl.recordServerHttpError(502);
        ctrl.recordServerHttpError(504);
        for (var i = 0; i < 5; i++) {
          ctrl.recordServerNetworkError();
        }
        await tester.pump();
        expect(find.text('Тех. работы'), findsNothing);

        // 2. Confirmed sustained outage: 2 consecutive /api/app/status origin-down probes >= 8s apart.
        ctrl.debugStatusProbe = () async => throw ApiException('http_502', const {}, 502);
        await ctrl.checkNow();
        await tester.pump();
        expect(find.text('Тех. работы'), findsNothing);

        now = now.add(const Duration(seconds: 9));
        ctrl.debugStatusProbe = () async => throw ApiException('http_521', const {}, 521);
        await ctrl.checkNow();
        await tester.pump();
        expect(find.text('Тех. работы'), findsOneWidget);

        // 3. Tap '?' button -> opens dialog explaining what works & what is unavailable.
        await tester.tap(find.byKey(const ValueKey('maintenance_info_btn')));
        await tester.pumpAndSettle();

        expect(find.text('Технические работы'), findsOneWidget);
        expect(find.text('Что работает'), findsOneWidget);
        expect(find.text('Временно недоступно'), findsOneWidget);

        await tester.tap(find.text('Понятно'));
        await tester.pumpAndSettle();

        // 4. Dismiss hides banner for current outage.
        await tester.tap(find.byKey(const ValueKey('maintenance_dismiss_btn')));
        await tester.pump();
        expect(find.text('Тех. работы'), findsNothing);

        // 5. Server recovers -> clears state.
        ctrl.recordServerSuccess(payload: const {
          'ok': true,
          'maintenance': {'active': false, 'message': ''},
        });
        await tester.pump();
        expect(ctrl.state.isActive, isFalse);

        // 6. Server flag turns ON later -> banner reappears immediately with custom message!
        ctrl.recordServerSuccess(payload: const {
          'ok': true,
          'maintenance': {
            'active': true,
            'message': 'Обновляем домашний сервер',
          },
        });
        await tester.pump();
        expect(find.text('Тех. работы'), findsOneWidget);
        expect(find.textContaining('Обновляем домашний сервер'), findsOneWidget);

        // 7. Repeated network errors (offline/VPN toggle) NEVER show maintenance banner.
        ctrl.resetForTest();
        await tester.pump();
        for (var i = 0; i < 10; i++) {
          ctrl.recordServerNetworkError();
        }
        await tester.pump();
        expect(find.text('Тех. работы'), findsNothing);
      },
    );
  });
}
