import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/album_page.dart'
    show
        AlbumData,
        clearTrackAlbumCache,
        debugAlbumFetcher,
        fetchTrackAlbum;
import 'package:poly_music/anim_settings.dart' show AnimationQuality, animQuality;
import 'package:poly_music/api.dart';
import 'package:poly_music/artist_page.dart' show ArtistPage;
import 'package:poly_music/audio.dart';
import 'package:poly_music/client_album_resolver.dart'
    show
        ArtistAlbumSummary,
        clearClientAlbumResolverState,
        debugArtistAlbumsFetcher,
        debugCatalogAlbumSummaryResolver,
        debugClientAlbumSearch,
        debugClientAlbumTrackBuilder,
        debugCustomAlbumResolver,
        debugDisableClientAlbumDiskCache;
import 'package:poly_music/client_catalog_utils.dart' show tokenSafeSim;
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopAlbumView, DesktopArtistView;
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/web_core.dart';

class _FakeCore extends WebRustCore {
  final Map<String, String> settings = {};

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
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [];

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
  Future<List<String>> crateApiCoreSuggest({required String prefix}) async =>
      const [];

  @override
  Future<List<String>> crateApiWinAudioWinAudioListDevices() async => const [];

  @override
  Future<void> crateApiWinAudioWinAudioSetDevice({String? name}) async {}

  @override
  Future<Artist> crateApiCoreArtist({
    required String source,
    required String name,
    String? seedId,
  }) async =>
      Artist(
        name: name,
        avatar: null,
        followers: '97000',
        tracks: const [
          Track(
            source: 'soundcloud',
            id: 'sc_liza',
            title: 'Лиза',
            artist: 'FACE',
            artwork: null,
            durationSec: 165,
            url: 'https://soundcloud.com/face/liza',
          ),
        ],
      );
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
  Duration? get duration => const Duration(minutes: 3);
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
  TestWidgetsFlutterBinding.ensureInitialized();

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
    debugDisableClientAlbumDiskCache = true;
    clearTrackAlbumCache();
    clearClientAlbumResolverState();
    debugAlbumFetcher = null;
    debugCustomAlbumResolver = null;
    debugArtistAlbumsFetcher = null;
    debugCatalogAlbumSummaryResolver = null;
    debugClientAlbumSearch = null;
    debugClientAlbumTrackBuilder = null;
    Api.instance.account.value = null;
    desktopUiZoom.value = 1.0;
  });

  tearDown(() {
    animQuality.value = prevAnim;
    debugAlbumFetcher = null;
    debugCustomAlbumResolver = null;
    debugArtistAlbumsFetcher = null;
    debugCatalogAlbumSummaryResolver = null;
    debugClientAlbumSearch = null;
    debugClientAlbumTrackBuilder = null;
    clearTrackAlbumCache();
    clearClientAlbumResolverState();
    desktopUiZoom.value = 1.0;
  });

  test('tokenSafeSim rejects FACE vs No Face Pluto and HATE LOVE vs Love To Hate',
      () {
    expect(tokenSafeSim('FACE', 'No Face Pluto'), lessThan(0.55));
    expect(tokenSafeSim('HATE LOVE', 'Love To Hate'), lessThan(0.62));
    expect(
      tokenSafeSim('HATE LOVE', 'HATE LOVE (Deluxe)'),
      greaterThanOrEqualTo(0.90),
    );
    expect(tokenSafeSim('Linkin Park', 'Linkin Park'), equals(1.0));
  });

  test('Custom curated album API takes priority over automated resolver',
      () async {
    const seed = Track(
      source: 'soundcloud',
      id: 'sc_face_liza',
      title: 'Лиза',
      artist: 'FACE',
      artwork: 'https://cdn-images.dzcdn.net/images/cover/face/500x500.jpg',
      durationSec: 165,
      url: 'https://soundcloud.com/face/liza',
    );

    debugCustomAlbumResolver = (Track s) async => {
          'id': 'custom_face_hatelove',
          'source': 'custom',
          'title': 'HATE LOVE',
          'artist': 'FACE',
          'year': 2017,
          'kind': 'album',
          'artwork': 'https://cdn-images.dzcdn.net/images/cover/face/500x500.jpg',
          'seed_index': 0,
          'tracks': [
            {
              'title': 'Лиза',
              'artist': 'FACE',
              'duration_sec': 165.0,
              'source': 'soundcloud',
              'id': 'sc_face_liza',
            },
            {
              'title': 'Антидепрессант',
              'artist': 'FACE',
              'duration_sec': 120.0,
              'source': 'soundcloud',
              'id': 'sc_face_anti',
            },
          ],
        };

    debugClientAlbumTrackBuilder = ({
      required String source,
      required String id,
      required String title,
      required String artist,
      String? artwork,
    }) async =>
        Track(
          source: source,
          id: id,
          title: title,
          artist: artist,
          artwork: artwork,
          durationSec: 150,
          url: 'https://soundcloud.com/$id',
        );

    final resolved = await fetchTrackAlbum(seed, forceRefresh: true);
    expect(resolved, isNotNull);
    expect(resolved!.title, 'HATE LOVE');
    expect(resolved.artist, 'FACE');
    expect(resolved.source, 'custom');
    expect(resolved.tracks.length, 2);
    expect(resolved.tracks[0].title, 'Лиза');
    expect(resolved.tracks[1].title, 'Антидепрессант');
  });

  testWidgets('DesktopShell search bar expands full-width beyond old 560px cap',
      (tester) async {
    _installDesktopChannelMock();
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const DesktopShell(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 350));

      final searchPill = find.byKey(const ValueKey('top_search_visible'));
      expect(searchPill, findsOneWidget);
      final size = tester.getSize(searchPill);
      expect(size.width, greaterThan(640));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
      'DesktopArtistView renders Albums shelf and opens DesktopAlbumView directly',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nav = DesktopNavController();
    addTearDown(nav.dispose);

    debugArtistAlbumsFetcher = (String artistName) async => const [
          ArtistAlbumSummary(
            id: 'custom_face_hatelove',
            source: 'custom',
            catalogId: 'custom_face_hatelove',
            title: 'HATE LOVE',
            artist: 'FACE',
            year: 2017,
            kind: 'album',
            custom: true,
          ),
          ArtistAlbumSummary(
            id: 'deezer:999',
            source: 'deezer',
            catalogId: '999',
            title: 'NO LOVE',
            artist: 'FACE',
            year: 2017,
            kind: 'album',
          ),
        ];

    debugCatalogAlbumSummaryResolver = (
      ArtistAlbumSummary summary, {
      bool forceRefresh = false,
    }) async =>
        AlbumData(
          id: summary.id,
          source: summary.source,
          title: summary.title,
          artist: summary.artist,
          year: summary.year,
          kind: summary.kind,
          tracks: const [
            Track(
              source: 'soundcloud',
              id: 't1',
              title: 'Лиза',
              artist: 'FACE',
              artwork: null,
              durationSec: 165,
              url: 'https://soundcloud.com/face/liza',
            ),
            Track(
              source: 'soundcloud',
              id: 't2',
              title: 'Антидепрессант',
              artist: 'FACE',
              artwork: null,
              durationSec: 120,
              url: 'https://soundcloud.com/face/anti',
            ),
          ],
        );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: nav,
            builder: (context, _) => nav.tab == DesktopNavTab.album
                ? DesktopAlbumView(
                    nav: nav,
                    seedTrack: nav.activeAlbumSeed!,
                    catalogAlbum: nav.activeCatalogAlbum,
                  )
                : DesktopArtistView(
                    nav: nav,
                    artistName: 'FACE',
                    source: 'soundcloud',
                  ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Альбомы'), findsOneWidget);
    expect(find.text('HATE LOVE'), findsOneWidget);
    expect(find.text('NO LOVE'), findsOneWidget);

    await tester.tap(find.text('HATE LOVE'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    expect(nav.tab, DesktopNavTab.album);
    expect(nav.activeCatalogAlbum?.id, 'custom_face_hatelove');
    expect(find.text('HATE LOVE'), findsOneWidget);
    expect(find.text('Лиза'), findsOneWidget);
    expect(find.text('Антидепрессант'), findsOneWidget);
  });

  testWidgets('Mobile ArtistPage renders Albums shelf and opens AlbumPage',
      (tester) async {
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    debugArtistAlbumsFetcher = (String artistName) async => const [
          ArtistAlbumSummary(
            id: 'custom_face_hatelove',
            source: 'custom',
            catalogId: 'custom_face_hatelove',
            title: 'HATE LOVE',
            artist: 'FACE',
            year: 2017,
            kind: 'album',
            custom: true,
          ),
        ];

    debugCatalogAlbumSummaryResolver = (
      ArtistAlbumSummary summary, {
      bool forceRefresh = false,
    }) async =>
        AlbumData(
          id: summary.id,
          source: summary.source,
          title: summary.title,
          artist: summary.artist,
          year: summary.year,
          kind: summary.kind,
          tracks: const [
            Track(
              source: 'soundcloud',
              id: 't1',
              title: 'Лиза',
              artist: 'FACE',
              artwork: null,
              durationSec: 165,
              url: 'https://soundcloud.com/face/liza',
            ),
          ],
        );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: const ArtistPage(
          name: 'FACE',
          source: 'soundcloud',
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Альбомы'), findsOneWidget);
    expect(find.text('HATE LOVE'), findsOneWidget);

    await tester.tap(find.text('HATE LOVE'));
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('HATE LOVE'), findsOneWidget);
    expect(find.text('Лиза'), findsOneWidget);
  });
}
