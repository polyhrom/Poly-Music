// Deterministic Mobile (390x844 @ 2x DPR, Flow Matrix #000000, Russian locale)
// BEFORE / AFTER UI screenshot capture harness for Poly Music Mobile UX tasks.
//
// Usage:
//   BEFORE:
//     flutter test --no-pub test/mobile_ux_capture_test.dart \
//       --dart-define=CAPTURE_PHASE=before \
//       --dart-define=CAPTURE_DIR=C:/path/to/output
//   AFTER:
//     flutter test --no-pub test/mobile_ux_capture_test.dart \
//       --dart-define=CAPTURE_PHASE=after \
//       --dart-define=CAPTURE_DIR=C:/path/to/output
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode, ProcessingState;
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/audio.dart'
    show PolyAudioHandler, PolyPlayerView, RoomLink;
import 'package:poly_music/i18n.dart';
import 'package:poly_music/library_page.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/offline_manager.dart';
import 'package:poly_music/profile_page.dart';
import 'package:poly_music/profile_view.dart' show profileClock;
import 'package:poly_music/selection.dart' show SelectionBar;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/web_core.dart';

const String _phase =
    String.fromEnvironment('CAPTURE_PHASE', defaultValue: 'before');
const String _captureDir = String.fromEnvironment(
  'CAPTURE_DIR',
  defaultValue: 'test/goldens/mobile_ux',
);

const Size _logicalSize = Size(390, 844);
const double _dpr = 2.0;

const List<Track> _sampleTracks = <Track>[
  Track(
    source: 'soundcloud',
    id: 'mob-1',
    title: 'Судно (Борис Рыжий)',
    artist: 'Молчат Дома',
    artwork: null,
    durationSec: 141.0,
    url: 'http://127.0.0.1:0/mob-1',
  ),
  Track(
    source: 'yandex',
    id: 'mob-2',
    title: 'Nightcall',
    artist: 'Kavinsky',
    artwork: null,
    durationSec: 258.0,
    url: 'http://127.0.0.1:0/mob-2',
  ),
  Track(
    source: 'vk',
    id: 'mob-3',
    title: 'Спокойная ночь',
    artist: 'Кино',
    artwork: null,
    durationSec: 384.0,
    url: 'http://127.0.0.1:0/mob-3',
  ),
  Track(
    source: 'youtube',
    id: 'mob-4',
    title: 'Afterglow',
    artist: 'Chromatics',
    artwork: null,
    durationSec: 234.0,
    url: 'http://127.0.0.1:0/mob-4',
  ),
  Track(
    source: 'soundcloud',
    id: 'mob-5',
    title: 'На заре',
    artist: 'Альянс',
    artwork: null,
    durationSec: 342.0,
    url: 'http://127.0.0.1:0/mob-5',
  ),
];

class _FakePlayerView implements PolyPlayerView {
  _FakePlayerView({
    required this.playing,
    required this.position,
    required this.duration,
  });

  final StreamController<bool> _playingCtrl = StreamController<bool>.broadcast();
  final StreamController<Duration> _posCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durCtrl =
      StreamController<Duration?>.broadcast();
  final StreamController<LoopMode> _loopCtrl =
      StreamController<LoopMode>.broadcast();
  final StreamController<int?> _indexCtrl = StreamController<int?>.broadcast();

  @override
  bool playing;

  @override
  Duration position;

  @override
  Duration? duration;

  @override
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;

  @override
  Stream<Duration?> get durationStream => _durCtrl.stream;

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  Stream<LoopMode> get loopModeStream => _loopCtrl.stream;

  @override
  int? get currentIndex => 0;

  @override
  Stream<int?> get currentIndexStream => _indexCtrl.stream;

  @override
  double get speed => 1.0;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Duration get bufferedPosition => position;

  @override
  bool get hasNext => true;

  @override
  bool get hasPrevious => false;

  void dispose() {
    _playingCtrl.close();
    _posCtrl.close();
    _durCtrl.close();
    _loopCtrl.close();
    _indexCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeAudioHandler extends BaseAudioHandler implements PolyAudioHandler {
  _FakeAudioHandler(this._tracks)
      : player = _FakePlayerView(
          playing: false,
          position: const Duration(seconds: 68),
          duration: const Duration(seconds: 141),
        ) {
    final items = <MediaItem>[
      for (final t in _tracks)
        MediaItem(
          id: t.url,
          title: t.title,
          artist: t.artist,
          duration: Duration(seconds: t.durationSec.round()),
        ),
    ];
    queue.add(items);
    if (items.isNotEmpty) {
      mediaItem.add(items.first);
    }
    playbackState.add(
      PlaybackState(
        playing: false,
        processingState: AudioProcessingState.ready,
        queueIndex: 0,
      ),
    );
  }

  final List<Track> _tracks;

  @override
  final _FakePlayerView player;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(0.85);

  @override
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);

  @override
  Track? get current => _tracks.isEmpty ? null : _tracks.first;

  @override
  List<Track> get tracks => _tracks;

  @override
  bool get isWave => false;

  @override
  RoomLink? get room => null;

  @override
  DateTime? get sleepAt => null;

  @override
  int? get sleepAfterTracks => null;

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
  }) async {}

  void dispose() {
    player.dispose();
    mediaItem.close();
    queue.close();
    playbackState.close();
    shuffleOn.dispose();
    masterVolume.dispose();
    muted.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _MobileCaptureCore extends WebRustCore {
  final Map<String, String> settings = <String, String>{};
  List<PlaylistInfo> storedPlaylists = <PlaylistInfo>[
    PlaylistInfo(
      id: 'pl_night_drive',
      name: 'Ночной драйв',
      tracks: _sampleTracks,
    ),
    PlaylistInfo(
      id: 'pl_postpunk',
      name: 'Пост-панк и холод',
      tracks: [_sampleTracks[0], _sampleTracks[2], _sampleTracks[4]],
    ),
    PlaylistInfo(
      id: 'pl_synth',
      name: 'Синтвейв 80-х',
      tracks: [_sampleTracks[1], _sampleTracks[3]],
    ),
  ];

  void seedDefaults() {
    settings.clear();
    final now = DateTime.now();
    String dayKey(DateTime d) =>
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final daySeconds = <String, double>{
      dayKey(now.subtract(const Duration(days: 6))): 5400,
      dayKey(now.subtract(const Duration(days: 5))): 7200,
      dayKey(now.subtract(const Duration(days: 4))): 3600,
      dayKey(now.subtract(const Duration(days: 3))): 9800,
      dayKey(now.subtract(const Duration(days: 2))): 6400,
      dayKey(now.subtract(const Duration(days: 1))): 11200,
      dayKey(now): 8100,
    };
    settings['profile_bio_v1'] = 'Ночной синтвейв, пост-панк и холодный эмбиент';
    settings['profile_showcase_v1'] =
        jsonEncode(['soundcloud:mob-1', 'yandex:mob-2', 'vk:mob-3']);
    settings['listen_buckets_v1'] = jsonEncode({
      'days': daySeconds,
      'parts': [2400.0, 4200.0, 7800.0, 12600.0],
    });
    settings['import_offered'] = '1';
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
  Future<List<Track>> crateApiLibraryFavorites() async => _sampleTracks;

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async => const [];

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      true;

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
  }

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [
        FollowedArtist(source: 'soundcloud', name: 'Молчат Дома'),
        FollowedArtist(source: 'yandex', name: 'Kavinsky'),
        FollowedArtist(source: 'vk', name: 'Кино'),
      ];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 342, hours: 28.4, topArtist: 'Молчат Дома');

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Молчат Дома', 64), ('Kavinsky', 42), ('Кино', 29)];

  @override
  Future<bool> crateApiCoreIsDownloaded({
    required String source,
    required String id,
  }) async =>
      false;
}

/// Minimal mock HTTP client so ProfilePage's background `/api/u/...` &
/// `/api/friends` calls succeed cleanly without rendering an offline banner.
class _MockProfileHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _MockProfileHttpClient();
}

class _MockProfileHttpClient implements HttpClient {
  @override
  Duration? connectionTimeout;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _MockHttpRequest(url);

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _MockHttpRequest(url);

  @override
  Future<HttpClientRequest> postUrl(Uri url) async => _MockHttpRequest(url);

  @override
  Future<HttpClientRequest> putUrl(Uri url) async => _MockHttpRequest(url);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _MockHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = <String, List<String>>{};

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _map.putIfAbsent(name.toLowerCase(), () => <String>[]).add('$value');
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = <String>['$value'];
  }

  @override
  String? value(String name) => _map[name.toLowerCase()]?.firstOrNull;

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _map.forEach(action);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _MockHttpRequest implements HttpClientRequest {
  _MockHttpRequest(this.uri);

  @override
  final Uri uri;

  @override
  final HttpHeaders headers = _MockHttpHeaders();

  @override
  Encoding encoding = utf8;

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  bool persistentConnection = true;

  @override
  int contentLength = -1;

  @override
  void add(List<int> data) {}

  @override
  void write(Object? object) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await stream.drain<void>();
  }

  @override
  Future<HttpClientResponse> close() async {
    final path = uri.path;
    if (path.contains('/api/friends')) {
      return _MockHttpResponse(
        jsonEncode({
          'friends': [
            {'id': 101, 'username': 'mira', 'display_name': 'Мира', 'online': true},
            {'id': 102, 'username': 'alex', 'display_name': 'Алекс', 'online': false},
            {'id': 103, 'username': 'kira', 'display_name': 'Кира', 'online': true},
          ],
          'incoming': [
            {'id': 104, 'username': 'denis', 'display_name': 'Денис'},
            {'id': 105, 'username': 'nina', 'display_name': 'Нина'},
          ],
          'outgoing': const [],
        }),
      );
    }
    if (path.contains('/api/u/')) {
      return _MockHttpResponse(
        jsonEncode({
          'id': 42,
          'username': 'polyhrom',
          'display_name': 'Polyhrom',
          'tester': true,
          'friends_count': 12,
          'followers_count': 48,
          'following_count': 5,
          'comments': const [],
          'comments_total': 0,
        }),
      );
    }
    return _MockHttpResponse('{}');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _MockHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _MockHttpResponse(String body) : _bytes = utf8.encode(body);

  final List<int> _bytes;

  @override
  int get statusCode => 200;

  @override
  String get reasonPhrase => 'OK';

  @override
  int get contentLength => _bytes.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  bool get persistentConnection => false;

  @override
  bool get isRedirect => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  final HttpHeaders headers = _MockHttpHeaders()
    ..set('content-type', 'application/json; charset=utf-8');

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.value(_bytes).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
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

  // Load Onest for explicit 'Onest' AND test default/fallback families
  // ('Ahem', 'FlutterTest', 'Roboto', 'sans-serif') so ButtonStyle.textStyle and
  // CustomPainter TextPainters never fall back to Ahem tofu.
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

Future<void> _pumpMobileScreen(
  WidgetTester tester, {
  required Widget home,
  required _FakeAudioHandler fakeAudio,
}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  appLang.value = 'ru';
  themePreset.value = flowDarkPresetId;
  themeAccent.value = '#00D2FF';
  appGradient.value = const AppGradient();
  animQuality.value = AnimationQuality.smooth;
  profileClock = () => DateTime(2026, 12, 25, 18, 0);

  Api.instance.account.value = Account(<String, dynamic>{
    'id': 42,
    'username': 'polyhrom',
    'display_name': 'Polyhrom',
    'tester': true,
    'email': 'demo@example.com',
    'created_at': '2025-03-14T12:00:00Z',
  });

  audio = fakeAudio;

  tester.view.devicePixelRatio = _dpr;
  tester.view.physicalSize =
      Size(_logicalSize.width * _dpr, _logicalSize.height * _dpr);
  addTearDown(tester.view.reset);

  final theme = resolveAppTheme(
    presetId: flowDarkPresetId,
    accentId: themeAccent.value,
  );

  await tester.pumpWidget(
    RepaintBoundary(
      key: const ValueKey('capture_root'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        darkTheme: theme,
        themeMode: ThemeMode.dark,
        home: home,
      ),
    ),
  );
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 12)),
    );
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _saveCapture(WidgetTester tester, String filename) async {
  final dir = Directory(_captureDir);
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  final outFile = File('${dir.path}/$filename');
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('capture_root')),
  );
  final bytes = await tester.runAsync<Uint8List?>(() async {
    final image = await boundary.toImage(pixelRatio: _dpr);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return byteData?.buffer.asUint8List();
  });
  expect(bytes, isNotNull, reason: 'Failed to encode $filename');
  outFile.writeAsBytesSync(bytes!);
}

void main() {
  late _MobileCaptureCore fakeCore;
  HttpOverrides? prevHttpOverrides;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    prevHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = _MockProfileHttpOverrides();
    await _loadRealFonts();
    fakeCore = _MobileCaptureCore();
    RustLib.initMock(api: fakeCore);
  });

  tearDownAll(() {
    HttpOverrides.global = prevHttpOverrides;
  });

  setUp(() {
    fakeCore.seedDefaults();
    resetOwnProfileMemoryCache();
    resetLibraryMemoryCaches();
    TileOrder.instance.resetForTest();
    OfflineManager.instance.resetForAccountSwitch();
  });

  tearDown(() {
    Api.instance.account.value = null;
    resetOwnProfileMemoryCache();
    resetLibraryMemoryCaches();
    TileOrder.instance.resetForTest();
  });

  testWidgets('1. Mobile Profile (Flow Matrix 390x844)', (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    try {
      await _pumpMobileScreen(
        tester,
        fakeAudio: fakeAudio,
        home: const Scaffold(
          backgroundColor: Color(0xFF000000),
          body: SafeArea(bottom: false, child: ProfilePage()),
        ),
      );
      expect(tester.takeException(), isNull);
      await _saveCapture(tester, '${_phase}_1_mobile_profile.png');
    } finally {
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('2. Mobile Library (Flow Matrix 390x844)', (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    try {
      await _pumpMobileScreen(
        tester,
        fakeAudio: fakeAudio,
        home: const Scaffold(
          backgroundColor: Color(0xFF000000),
          body: SafeArea(bottom: false, child: LibraryPage()),
        ),
      );
      expect(tester.takeException(), isNull);
      await _saveCapture(tester, '${_phase}_2_mobile_library.png');
    } finally {
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('3. Mobile Playlist open view (Flow Matrix 390x844)',
      (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    try {
      await _pumpMobileScreen(
        tester,
        fakeAudio: fakeAudio,
        home: const PlaylistPage(id: 'pl_night_drive'),
      );
      expect(tester.takeException(), isNull);
      await _saveCapture(tester, '${_phase}_3_mobile_playlist.png');
    } finally {
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('4. Mobile Playlist ⋮ menu open (Flow Matrix 390x844)',
      (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    try {
      await _pumpMobileScreen(
        tester,
        fakeAudio: fakeAudio,
        home: const PlaylistPage(id: 'pl_night_drive'),
      );
      final moreBtn = find.byKey(const ValueKey('playlist_more_btn'));
      expect(moreBtn, findsOneWidget);
      await tester.tap(moreBtn);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(tester.takeException(), isNull);
      await _saveCapture(tester, '${_phase}_4_playlist_menu.png');
    } finally {
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('5. Mobile Playlist track long-press selection capture',
      (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    TestGesture? gesture;
    try {
      await _pumpMobileScreen(
        tester,
        fakeAudio: fakeAudio,
        home: const PlaylistPage(id: 'pl_night_drive'),
      );

      final trackFinder = find.text('Nightcall');
      expect(trackFinder, findsOneWidget);
      final center = tester.getCenter(trackFinder);
      gesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.pump(const Duration(milliseconds: 100));

      final barFinder = find.byType(SelectionBar);
      expect(barFinder, findsOneWidget);
      final barRect = tester.getRect(barFinder);
      debugPrint('CAPTURE($_phase) SelectionBar rect=$barRect');
      if (_phase == 'after') {
        expect(
          barRect.height,
          lessThan(100.0),
          reason: 'SelectionBar must remain a compact bottom bar, never full-screen',
        );
        expect(find.text('Nightcall'), findsOneWidget);
      }

      await _saveCapture(tester, '${_phase}_5_playlist_longpress.png');
      await gesture.up();
      gesture = null;
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
    } finally {
      if (gesture != null) await gesture.up();
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
