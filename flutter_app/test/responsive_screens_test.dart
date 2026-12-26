// Multi-resolution & continuous adaptive QA suite for Poly Music.
//
// Exercises key UI surfaces across a 17-viewport matrix spanning:
// - Galaxy Z Fold outer covers (280x653, 344x882)
// - Ultra-compact SE (320x568) & Infinix Display Zoom Large (320x711 +48dp 3-btn nav)
// - Compact 16:9 (360x640, 375x667)
// - Infinix Hot/Note XOS (360x800 @1.25x & @1.35x +48dp 3-btn nav)
// - Poco Display Zoom (360x800 @1.25x +34dp) & Poco X/F HyperOS (393x873 @1.25x)
// - Mid/Tall/Reference/Ultra portrait (384x854, 390x844, 412x915, 430x932, 480x1040 @1.50x)
// - Phone Landscape (800x360), Android Split-Screen (412x420), Unfolded Foldable (717x882)
//
// Asserts on every viewport & surface:
// 1. ZERO FlutterError / RenderFlex overflow / layout exceptions.
// 2. All visible Icon & IconButton widgets stay within viewport & parent bounds.
// 3. Multi-icon chrome bars (SelectionBar, MiniPlayer, NavigationBar, PlayerPage
//    transport/title rows, TrackGroup trailing buttons) maintain horizontal & vertical
//    alignment without colliding with text.
// 4. QrLoginPage / QrScanFrameOverlay CustomPaint(ScanFramePainter) maintains explicit
//    non-zero viewport size and centered cutout across portrait, landscape & split-screen.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/account_page.dart';
import 'package:poly_music/album_page.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/artist_page.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/auth_page.dart';
import 'package:poly_music/history.dart' show recordHistory;
import 'package:poly_music/library_page.dart';
import 'package:poly_music/main.dart';
import 'package:poly_music/player_extras.dart';
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/profile_page.dart' show ProfilePage, resetOwnProfileMemoryCache;
import 'package:poly_music/profile_view.dart';
import 'package:poly_music/qr_login_page.dart';
import 'package:poly_music/responsive.dart';
import 'package:poly_music/search_extras.dart';
import 'package:poly_music/selection.dart';
import 'package:poly_music/settings_page.dart';
import 'package:poly_music/smart_wave.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/stats_tiles.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/wave_sheet.dart';
import 'package:poly_music/web_core.dart';

class ViewportSpec {
  const ViewportSpec({
    required this.name,
    required this.width,
    required this.height,
    this.dpr = 2.0,
    this.textScale = 1.0,
    this.topPad = 24.0,
    this.bottomPad = 24.0,
  });

  final String name;
  final double width;
  final double height;
  final double dpr;
  final double textScale;
  final double topPad;
  final double bottomPad;
}

/// Complete 17-viewport matrix (superset of the 6 real phone presets & 15-viewport continuous matrix).
const List<ViewportSpec> kViewports = [
  ViewportSpec(
    name: 'Fold Cover 280x653',
    width: 280,
    height: 653,
    dpr: 2.625,
    textScale: 1.15,
    topPad: 28,
    bottomPad: 16,
  ),
  ViewportSpec(
    name: 'Ultra-Compact SE 320x568',
    width: 320,
    height: 568,
    dpr: 2.0,
    textScale: 1.15,
    topPad: 20,
    bottomPad: 0,
  ),
  ViewportSpec(
    name: 'Infinix Display Zoom Large 320x711',
    width: 320,
    height: 711,
    dpr: 2.25,
    textScale: 1.20,
    topPad: 28,
    bottomPad: 48,
  ),
  ViewportSpec(
    name: 'Fold 6 Cover 344x882',
    width: 344,
    height: 882,
    dpr: 2.625,
    textScale: 1.15,
    topPad: 32,
    bottomPad: 24,
  ),
  ViewportSpec(
    name: 'Compact 16:9 360x640',
    width: 360,
    height: 640,
    dpr: 2.0,
    textScale: 1.20,
    topPad: 24,
    bottomPad: 48,
  ),
  ViewportSpec(
    name: 'Infinix Hot/Note XOS 360x800 @1.25x',
    width: 360,
    height: 800,
    dpr: 2.0,
    textScale: 1.25,
    topPad: 28,
    bottomPad: 48,
  ),
  ViewportSpec(
    name: 'Infinix XOS Extreme 360x800 @1.35x +48dp',
    width: 360,
    height: 800,
    dpr: 2.0,
    textScale: 1.35,
    topPad: 28,
    bottomPad: 48,
  ),
  ViewportSpec(
    name: 'Poco Display Zoom 360x800 @1.25x +34dp',
    width: 360,
    height: 800,
    dpr: 3.0,
    textScale: 1.25,
    topPad: 28,
    bottomPad: 34,
  ),
  ViewportSpec(
    name: 'Classic 16:9 375x667',
    width: 375,
    height: 667,
    dpr: 2.0,
    textScale: 1.15,
    topPad: 20,
    bottomPad: 0,
  ),
  ViewportSpec(
    name: 'Tall 384x854',
    width: 384,
    height: 854,
    dpr: 2.5,
    textScale: 1.20,
    topPad: 28,
    bottomPad: 48,
  ),
  ViewportSpec(
    name: 'Modern 390x844',
    width: 390,
    height: 844,
    dpr: 3.0,
    textScale: 1.15,
    topPad: 47,
    bottomPad: 34,
  ),
  ViewportSpec(
    name: 'Poco X/F HyperOS 393x873 @1.25x',
    width: 393,
    height: 873,
    dpr: 2.75,
    textScale: 1.25,
    topPad: 32,
    bottomPad: 24,
  ),
  ViewportSpec(
    name: 'Pixel Reference 412x915',
    width: 412,
    height: 915,
    dpr: 2.625,
    textScale: 1.0,
    topPad: 28,
    bottomPad: 24,
  ),
  ViewportSpec(
    name: 'Pro Max 430x932',
    width: 430,
    height: 932,
    dpr: 3.0,
    textScale: 1.15,
    topPad: 54,
    bottomPad: 34,
  ),
  ViewportSpec(
    name: 'Ultra Wide Portrait 480x1040 @1.50x',
    width: 480,
    height: 1040,
    dpr: 2.5,
    textScale: 1.50,
    topPad: 28,
    bottomPad: 24,
  ),
  ViewportSpec(
    name: 'Phone Landscape 800x360',
    width: 800,
    height: 360,
    dpr: 2.0,
    textScale: 1.20,
    topPad: 24,
    bottomPad: 16,
  ),
  ViewportSpec(
    name: 'Phone Landscape 667x375',
    width: 667,
    height: 375,
    dpr: 2.0,
    textScale: 1.15,
    topPad: 20,
    bottomPad: 0,
  ),
  ViewportSpec(
    name: 'Android Split-Screen 412x420',
    width: 412,
    height: 420,
    dpr: 2.625,
    textScale: 1.15,
    topPad: 24,
    bottomPad: 24,
  ),
  ViewportSpec(
    name: 'Unfolded Foldable 717x882',
    width: 717,
    height: 882,
    dpr: 2.625,
    textScale: 1.10,
    topPad: 28,
    bottomPad: 24,
  ),
];

const List<Track> _demoTracks = [
  Track(
    source: 'soundcloud',
    id: 'sc-1',
    title: 'Судно (Борис Рыжий) — очень длинное название ремикса для проверки переносов',
    artist: 'Молчат Дома & Приглашённый Исполнитель с Длинным Именем',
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
    title: 'На заре (Акустическая ночная запись в Санкт-Петербурге 2026)',
    artist: 'Альянс',
    artwork: null,
    durationSec: 342,
    url: 'http://127.0.0.1:0/bc-3',
  ),
  Track(
    source: 'local',
    id: 'loc-4',
    title: 'Короткий бит',
    artist: '',
    artwork: null,
    durationSec: 74,
    url: 'http://127.0.0.1:0/loc-4',
  ),
];

class _FakeAudioPlayer implements AudioPlayer, PolyPlayerView {
  final StreamController<Duration> _pos = StreamController<Duration>.broadcast();
  final StreamController<bool> _playing = StreamController<bool>.broadcast();

  @override
  Stream<Duration> get positionStream async* {
    yield const Duration(seconds: 48);
    yield* _pos.stream;
  }

  @override
  Stream<bool> get playingStream async* {
    yield false;
    yield* _playing.stream;
  }

  @override
  Duration? get duration => const Duration(seconds: 215);

  @override
  Duration get position => const Duration(seconds: 48);

  @override
  Duration get bufferedPosition => const Duration(seconds: 120);

  @override
  bool get playing => false;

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

class _FakeAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _FakeAudioHandler() {
    tracks = List<Track>.of(_demoTracks);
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
        systemActions: const {MediaAction.seek},
        processingState: AudioProcessingState.ready,
        playing: false,
        updatePosition: const Duration(seconds: 48),
        queueIndex: 0,
      ),
    );
  }

  @override
  final PolyPlayerView player = _FakeAudioPlayer();

  @override
  RoomLink? room;

  @override
  int windowStart = 0;

  @override
  int get globalIndex => 0;

  @override
  List<Track> get queueFromWindow => tracks;

  @override
  List<Track> tracks = [];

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
  bool isWave = true;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<bool> fast = ValueNotifier<bool>(false);

  @override
  String? loopKey;

  @override
  bool loopOn(Track t) => loopKey == '${t.source}:${t.id}';

  @override
  Future<void> holdFast(bool on) async => fast.value = on;

  @override
  Future<void> toggleShuffle() async => shuffleOn.value = !shuffleOn.value;

  @override
  void setSleepTimer(Duration? d) => sleepAt = d == null ? null : DateTime.now().add(d);

  @override
  void setSleepAfterTracks(int? n) => sleepAfterTracks = n;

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
    if (shuffle != null) shuffleOn.value = shuffle;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRustCore extends WebRustCore {
  final Map<String, String> _fakeSettings = {'import_offered': '1'};

  _FakeRustCore();

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async => _fakeSettings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    _fakeSettings[key] = value;
  }

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [
        FollowedArtist(source: 'soundcloud', name: 'Molchat Doma', avatar: null),
      ];

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      _demoTracks.any((t) => t.source == source && t.id == id);

  @override
  Future<List<Track>> crateApiCoreTrending() async => _demoTracks;

  @override
  Future<List<Track>> crateApiCoreSearch({required String query}) async => _demoTracks;

  @override
  Future<List<Track>> crateApiCoreSearchIn({
    required String query,
    required String source,
  }) async =>
      _demoTracks;

  @override
  Future<List<String>> crateApiCoreSuggest({required String prefix}) async =>
      const ['молчат дома', 'cocteau twins', 'пост-панк'];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => _demoTracks;

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => _demoTracks;

  @override
  Future<List<Track>> crateApiCoreRelated({
    required String source,
    required String id,
  }) async =>
      _demoTracks;

  @override
  Future<Artist> crateApiCoreArtist({
    required String source,
    required String name,
    String? seedId,
  }) async =>
      Artist(
        name: name,
        avatar: null,
        followers: '148200',
        tracks: _demoTracks,
      );

  @override
  Future<SongLyrics?> crateApiLibraryLyrics({
    required String title,
    required String artist,
    required double durationSec,
  }) async =>
      const SongLyrics(
        plain: 'Эмалированное судно\nОкошко, тумбочка, кровать',
        synced: [
          LyricLine(timeSec: 0, text: 'Эмалированное судно'),
          LyricLine(timeSec: 5, text: 'Окошко, тумбочка, кровать'),
        ],
        instrumental: false,
      );

  @override
  Future<Snippet?> crateApiCoreSnippet({
    required String source,
    required String id,
    required double durationSec,
  }) async =>
      Snippet(
        bins: Float32List.fromList(List<double>.filled(100, 0.5)),
        startSec: 92,
        endSec: 122,
        label: '1:32',
      );

  @override
  Future<List<Track>> crateApiLibraryFavorites() async => _demoTracks;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => [
        PlaylistInfo(
          id: 'pl-1',
          name: 'Ночной пост-панк и холодная волна 2026',
          tracks: [_demoTracks[0], _demoTracks[2]],
        ),
        PlaylistInfo(
          id: 'pl-2',
          name: 'Дрим-поп',
          tracks: [_demoTracks[1]],
        ),
        PlaylistInfo(
          id: 'pl-3',
          name: 'В дорогу на рассвете',
          tracks: [_demoTracks[2]],
        ),
        PlaylistInfo(
          id: 'pl-4',
          name: 'Любимые ремиксы',
          tracks: [_demoTracks[0]],
        ),
      ];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 6230, hours: 412.5, topArtist: 'Molchat Doma');

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({required int limit}) async => const [
        ('Molchat Doma', 850),
        ('Cocteau Twins', 620),
        ('Альянс', 410),
      ];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [
        'молчат дома судно',
        'cocteau twins',
        'ночной плейлист для прогулок',
      ];
}

Future<void> _loadFonts() async {
  Future<void> load(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    final loader = FontLoader(family)
      ..addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
    await loader.load();
  }

  await load('Onest', 'assets/fonts/Onest.ttf');
  final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  await load(
    'MaterialIcons',
    '$home/dev/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
  );
}

/// Computes the visible global [Rect] of [el], intersecting with any ancestor clip
/// render objects (`ClipRect`, `ClipRRect`, `PhysicalShape`, `Viewport`) so marquee
/// `OverflowBox` children clipped to their `SizedBox` report their true painted bounds.
Rect? _visibleGlobalRect(Element el) {
  final ro = el.renderObject;
  if (ro is! RenderBox || !ro.hasSize || !ro.attached) return null;
  if (ro.size.width <= 0 || ro.size.height <= 0) return null;
  var rect = MatrixUtils.transformRect(ro.getTransformTo(null), Offset.zero & ro.size);
  el.visitAncestorElements((anc) {
    final aro = anc.renderObject;
    if (aro is RenderBox && aro.hasSize && aro.attached) {
      if (aro is RenderClipRect ||
          aro is RenderClipRRect ||
          aro is RenderClipPath ||
          aro is RenderPhysicalModel ||
          aro is RenderPhysicalShape) {
        final clipRect = MatrixUtils.transformRect(aro.getTransformTo(null), Offset.zero & aro.size);
        rect = rect.intersect(clipRect);
      }
    }
    return true;
  });
  if (rect.width <= 0 || rect.height <= 0) return null;
  return rect;
}

bool _hasHorizontalScrollAncestor(Element el) {
  var found = false;
  el.visitAncestorElements((ancestor) {
    final w = ancestor.widget;
    if (w is Scrollable &&
        (w.axisDirection == AxisDirection.right || w.axisDirection == AxisDirection.left)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

/// Pumps [child] inside a realistic `ClampedTextScale.app` + `MediaQuery` shell matching [vp],
/// capturing any `FlutterError` (including `RenderFlex overflowed`) and verifying icon bounds
/// and sibling icon-vs-text non-collision.
Future<void> _pumpSurface(
  WidgetTester tester,
  ViewportSpec vp,
  String surfaceName,
  Widget child, {
  bool wrapInScaffold = true,
  Future<void> Function(WidgetTester tester)? afterPump,
}) async {
  final capturedErrors = <FlutterErrorDetails>[];
  final prevOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    // Ignore network image load errors if any slipped in; fail on everything else (overflows, layout, assertions).
    if (details.library == 'image resource service') return;
    capturedErrors.add(details);
  };

  try {
    tester.view.devicePixelRatio = vp.dpr;
    tester.view.physicalSize = Size(vp.width * vp.dpr, vp.height * vp.dpr);
    tester.view.viewPadding = FakeViewPadding(
      top: vp.topPad * vp.dpr,
      bottom: vp.bottomPad * vp.dpr,
    );
    tester.view.padding = FakeViewPadding(
      top: vp.topPad * vp.dpr,
      bottom: vp.bottomPad * vp.dpr,
    );
    tester.platformDispatcher.textScaleFactorTestValue = vp.textScale;

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: polyTheme(),
        builder: (context, appChild) => ClampedTextScale.app(
          child: appChild ?? const SizedBox.shrink(),
        ),
        home: wrapInScaffold ? Scaffold(body: child) : child,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    if (afterPump != null) {
      await afterPump(tester);
    }

    final thrown = tester.takeException();
    expect(
      thrown,
      isNull,
      reason: '[$surfaceName @ ${vp.name}] Unhandled exception: $thrown',
    );
    expect(
      capturedErrors,
      isEmpty,
      reason: '[$surfaceName @ ${vp.name}] FlutterError(s):\n'
          '${capturedErrors.map((e) => e.exceptionAsString()).join('\n---\n')}',
    );

    _verifyIconBoundsAndRowCollisions(tester, vp, surfaceName);
  } finally {
    FlutterError.onError = prevOnError;
    await tester.pumpWidget(const SizedBox.shrink());
    // Drain any 2s Marquee pause timer after unmounting.
    await tester.pump(const Duration(seconds: 3));
    tester.platformDispatcher.clearTextScaleFactorTestValue();
    tester.view.reset();
  }
}

void _verifyIconBoundsAndRowCollisions(
  WidgetTester tester,
  ViewportSpec vp,
  String surfaceName,
) {
  // 1. Every on-screen Icon that is not inside a horizontal carousel must stay horizontally
  //    inside [0, vp.width] and fit inside its enclosing IconButton (when applicable).
  for (final el in find.byType(Icon).evaluate()) {
    final rect = _visibleGlobalRect(el);
    if (rect == null) continue;
    if (rect.bottom <= 0 || rect.top >= vp.height) continue;

    if (!_hasHorizontalScrollAncestor(el)) {
      expect(
        rect.left,
        greaterThanOrEqualTo(-1.0),
        reason: '[$surfaceName @ ${vp.name}] Icon ${el.widget} clipped on left: $rect',
      );
      expect(
        rect.right,
        lessThanOrEqualTo(vp.width + 1.0),
        reason: '[$surfaceName @ ${vp.name}] Icon ${el.widget} overflowed right (${vp.width}dp): $rect',
      );
    }

    // Check containment inside ancestor IconButton if present
    Element? iconBtnEl;
    el.visitAncestorElements((anc) {
      if (anc.widget is IconButton) {
        iconBtnEl = anc;
        return false;
      }
      return true;
    });
    if (iconBtnEl != null) {
      final btnBox = iconBtnEl!.renderObject;
      if (btnBox is RenderBox && btnBox.hasSize) {
        final btnRect = btnBox.localToGlobal(Offset.zero) & btnBox.size;
        expect(
          rect.left,
          greaterThanOrEqualTo(btnRect.left - 1.5),
          reason: '[$surfaceName @ ${vp.name}] Icon protrudes left of IconButton: icon=$rect btn=$btnRect',
        );
        expect(
          rect.right,
          lessThanOrEqualTo(btnRect.right + 1.5),
          reason: '[$surfaceName @ ${vp.name}] Icon protrudes right of IconButton: icon=$rect btn=$btnRect',
        );
      }
    }
  }

  // 2. Sibling non-collision inside every visible Row: an Icon subtree in one Row slot
  //    must never overlap a visible (clip-intersected) Text subtree in a sibling Row slot.
  for (final rowEl in find.byType(Row).evaluate()) {
    final rowRect = _visibleGlobalRect(rowEl);
    if (rowRect == null) continue;
    if (rowRect.bottom <= 0 || rowRect.top >= vp.height) continue;
    if (rowRect.right <= 0 || rowRect.left >= vp.width) continue;

    final children = <Element>[];
    rowEl.visitChildElements(children.add);
    if (children.length < 2) continue;

    final slotIcons = <List<Rect>>[];
    final slotTexts = <List<Rect>>[];

    for (final slot in children) {
      final icons = <Rect>[];
      final texts = <Rect>[];
      void collect(Element e) {
        if (e.widget is Icon) {
          final r = _visibleGlobalRect(e);
          if (r != null) icons.add(r);
        } else if (e.widget is RichText) {
          final r = _visibleGlobalRect(e);
          if (r != null) texts.add(r);
        }
        e.visitChildElements(collect);
      }

      collect(slot);
      slotIcons.add(icons);
      slotTexts.add(texts);
    }

    for (var i = 0; i < children.length; i++) {
      for (var j = 0; j < children.length; j++) {
        if (i == j) continue;
        for (final ic in slotIcons[i]) {
          if (ic.width < 2 || ic.height < 2) continue;
          final shrunkIcon = ic.deflate(1.0);
          for (final tx in slotTexts[j]) {
            if (tx.width < 2 || tx.height < 2) continue;
            final shrunkText = tx.deflate(1.0);
            expect(
              shrunkIcon.overlaps(shrunkText),
              isFalse,
              reason: '[$surfaceName @ ${vp.name}] Icon $ic collides with sibling Row text $tx',
            );
          }
        }
      }
    }
  }
}

void main() {
  profileClock = () => DateTime(2026, 10, 11, 20, 0);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final secureMem = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
        final key = args['key'] as String?;
        switch (call.method) {
          case 'read':
            return key == null ? null : secureMem[key];
          case 'write':
            final val = args['value'] as String?;
            if (key != null) {
              if (val == null) {
                secureMem.remove(key);
              } else {
                secureMem[key] = val;
              }
            }
            return null;
          case 'delete':
            if (key != null) secureMem.remove(key);
            return null;
          case 'deleteAll':
            secureMem.clear();
            return null;
          case 'readAll':
            return Map<String, String>.from(secureMem);
          case 'containsKey':
            return key != null && secureMem.containsKey(key);
          default:
            return null;
        }
      },
    );
    for (final ch in const [
      'com.llfbandit.app_links/messages',
      'com.llfbandit.app_links/events',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(ch), (call) async => null);
    }
    await _loadFonts();
    try {
      RustLib.initMock(api: _FakeRustCore());
    } catch (_) {
      // Already initialized in same isolate.
    }
    audio = _FakeAudioHandler();
    await Api.instance.cached('/api/friends');
    await recordHistory(_demoTracks[0]);
    await recordHistory(_demoTracks[1]);
    waveStreak.value = const WaveStreakState(
      streak: 42,
      best: 87,
      tier: 2,
      nextAt: 50,
    );
    waveShowStreak.value = true;
  });

  group('ScreenLayout & ClampedTextScale adaptive invariants', () {
    testWidgets('tiers, landscape/split detection, grid columns & textScaler clamping', (tester) async {
      for (final vp in kViewports) {
        late ScreenLayout capturedOuter;
        late double appScaled14;
        late double chromeScaled14;

        await _pumpSurface(
          tester,
          vp,
          'ScreenLayoutProbe',
          Builder(
            builder: (ctx) {
              capturedOuter = ScreenLayout.of(ctx);
              appScaled14 = MediaQuery.textScalerOf(ctx).scale(14.0) / 14.0;
              return ClampedTextScale.chrome(
                child: Builder(
                  builder: (chromeCtx) {
                    chromeScaled14 = MediaQuery.textScalerOf(chromeCtx).scale(14.0) / 14.0;
                    return const SizedBox.expand();
                  },
                ),
              );
            },
          ),
        );

        expect(capturedOuter.width, closeTo(vp.width, 0.01));
        expect(capturedOuter.height, closeTo(vp.height, 0.01));
        if (vp.width < 310) {
          expect(capturedOuter.isFoldCover, isTrue);
          expect(capturedOuter.tier, ScreenWidthTier.ultraCompact);
          expect(appScaled14, lessThanOrEqualTo(1.041));
        } else if (vp.width < 345) {
          expect(capturedOuter.tier, ScreenWidthTier.ultraCompact);
          expect(appScaled14, lessThanOrEqualTo(1.121));
        } else if (vp.width < 380) {
          expect(capturedOuter.tier, ScreenWidthTier.compact);
          expect(appScaled14, lessThanOrEqualTo(1.181));
        } else if (vp.width < 405) {
          expect(capturedOuter.tier, ScreenWidthTier.medium);
          expect(appScaled14, lessThanOrEqualTo(1.181));
        } else {
          expect(capturedOuter.tier, ScreenWidthTier.expanded);
          expect(appScaled14, lessThanOrEqualTo(1.181));
        }
        expect(chromeScaled14, lessThanOrEqualTo(1.081));
        if (vp.width >= 600) {
          expect(capturedOuter.isWide, isTrue);
          expect(capturedOuter.gridColumns(), greaterThanOrEqualTo(3));
        }
      }
    });
  });

  group('19-viewport sweep: ProfileView & StatsSection (all tile sizes)', () {
    final demo = Profile.demo(images: false);
    final visitor = asSeenBy(demo, const ProfilePrivacy(), isFriend: false);

    for (final vp in kViewports) {
      testWidgets('ProfileView (own, editing, visitor) + StatsSection @ ${vp.name}', (tester) async {
        await _pumpSurface(
          tester,
          vp,
          'ProfileView(own)',
          ProfileView(
            profile: demo,
            own: true,
            editing: false,
            likesCount: 326,
            onOpenSettings: () {},
          ),
          afterPump: (t) async {
            if (vp.height < 460) {
              // П2 · Шапка в ряд in landscape includes round tonal Settings button directly in header.
              expect(find.byIcon(Icons.settings_rounded), findsOneWidget);
            }
          },
        );

        Api.instance.account.value = Account(const {
          'id': 42,
          'username': 'poly_tester',
          'display_name': 'Poly Tester',
        });
        await _pumpSurface(
          tester,
          vp,
          'ProfilePage(own-settings-only-here)',
          const ProfilePage(),
          afterPump: (t) async {
            for (var i = 0; i < 4; i++) {
              await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
              await t.pump();
            }
            await t.pump(const Duration(milliseconds: 80));
            expect(
              find.byIcon(Icons.settings_rounded),
              findsOneWidget,
              reason: '[${vp.name}] ProfilePage must render exactly 1 Settings ⚙ button across portrait & П2 landscape!',
            );
            expect(
              find.textContaining('Заявки'),
              findsNothing,
              reason: '[${vp.name}] ProfilePage must NOT render any Заявки в друзья pill (moved inside Подписчики)!',
            );
            expect(
              find.byIcon(Icons.more_horiz_rounded),
              findsOneWidget,
              reason: '[${vp.name}] ProfilePage must render sleek ⋯ button next to Settings in own view mode!',
            );
            expect(
              find.byIcon(Icons.edit_rounded),
              findsNothing,
              reason: '[${vp.name}] ProfilePage must NOT render standalone Edit button in own view mode!',
            );
            expect(
              find.byIcon(Icons.share_rounded),
              findsNothing,
              reason: '[${vp.name}] ProfilePage must NOT render standalone Share button in own view mode!',
            );
            await t.tap(find.byKey(const ValueKey('profile_more_btn')));
            await t.pump();
            await t.pump(const Duration(milliseconds: 300));
            expect(
              find.text('Поделиться'),
              findsOneWidget,
              reason: '[${vp.name}] Profile ⋯ menu must expose Поделиться!',
            );
            expect(
              find.text('Редактировать'),
              findsOneWidget,
              reason: '[${vp.name}] Profile ⋯ menu must expose Редактировать!',
            );
            Navigator.of(t.element(find.byType(ProfilePage))).pop();
            await t.pump();
            await t.pump(const Duration(milliseconds: 300));
          },
        );
        Api.instance.account.value = null;

        await _pumpSurface(
          tester,
          vp,
          'ProfileView(editing)',
          ProfileView(profile: demo, own: true, editing: true, likesCount: 326),
        );

        await _pumpSurface(
          tester,
          vp,
          'ProfileView(visitor)',
          ProfileView(profile: visitor, own: false, editing: false, likesCount: 326),
        );

        StatsLayout allOf(TileSize s) =>
            StatsLayout(StatsLayout.ids, {for (final id in StatsLayout.ids) id: s});

        await _pumpSurface(
          tester,
          vp,
          'StatsSection(s/w/l)',
          ListView(
            padding: const EdgeInsets.all(12),
            children: [
              for (final s in TileSize.values) ...[
                StatsSection(stats: demo.stats!, layout: allOf(s), playlists: 12, likes: 326),
                const SizedBox(height: 12),
              ],
            ],
          ),
        );
      });
    }
  });

  group('19-viewport sweep: SelectionBar & TrackGroup icon alignment', () {
    for (final vp in kViewports) {
      testWidgets('SelectionBar (7 actions) & TrackGroup rows @ ${vp.name}', (tester) async {
        final sel = TrackSelection(allTracks: () => List<Track>.filled(128, _demoTracks.first));
        sel.selectAll();

        await _pumpSurface(
          tester,
          vp,
          'SelectionBar+TrackGroup',
          Column(
            children: [
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  children: const [
                    TrackGroup(tracks: _demoTracks),
                  ],
                ),
              ),
              SelectionBar(
                selection: sel,
                onRemove: (_) async {},
              ),
            ],
          ),
          afterPump: (t) async {
            // Assert all 7 IconButtons in SelectionBar share vertical center & never overlap.
            final barFinder = find.byType(SelectionBar);
            final btnEls = find
                .descendant(of: barFinder, matching: find.byType(IconButton))
                .evaluate()
                .toList();
            expect(btnEls.length, 7, reason: '[${vp.name}] Expected 7 IconButtons in SelectionBar');

            final rects = [
              for (final e in btnEls)
                (e.renderObject! as RenderBox).localToGlobal(Offset.zero) &
                    (e.renderObject! as RenderBox).size,
            ];
            final cy0 = rects.first.center.dy;
            for (var i = 0; i < rects.length; i++) {
              expect(
                (rects[i].center.dy - cy0).abs(),
                lessThanOrEqualTo(1.0),
                reason: '[${vp.name}] SelectionBar button $i vertically misaligned: ${rects[i]} vs $cy0',
              );
              expect(rects[i].left, greaterThanOrEqualTo(0.0));
              expect(rects[i].right, lessThanOrEqualTo(vp.width + 0.5));
              if (i > 0) {
                expect(
                  rects[i - 1].right,
                  lessThanOrEqualTo(rects[i].left + 0.5),
                  reason: '[${vp.name}] SelectionBar buttons ${i - 1} and $i overlap: ${rects[i - 1]} vs ${rects[i]}',
                );
              }
            }

            // Assert all visible TrackGroup trailing `more_vert_rounded` icons align on identical X!
            final moreIcons = find
                .descendant(
                  of: find.byType(TrackGroup),
                  matching: find.byIcon(Icons.more_vert_rounded),
                )
                .evaluate()
                .map((e) => e.renderObject! as RenderBox)
                .where((b) => b.hasSize && b.localToGlobal(Offset.zero).dy < vp.height)
                .map((b) => b.localToGlobal(Offset.zero) & b.size)
                .toList();
            expect(moreIcons, isNotEmpty);
            final refCenterX = moreIcons.first.center.dx;
            for (final r in moreIcons) {
              expect(
                (r.center.dx - refCenterX).abs(),
                lessThanOrEqualTo(0.75),
                reason: '[${vp.name}] TrackGroup trailing ⋮ staggered horizontally: $r vs x=$refCenterX',
              );
            }
          },
        );
      });
    }
  });

  group('19-viewport sweep: Shell (Portrait + Landscape Split-Cockpit), MiniPlayer & PlayerPage', () {
    for (final vp in kViewports) {
      testWidgets('Shell (Portrait / Landscape Split-Cockpit) & PlayerPage @ ${vp.name}', (tester) async {
        await _pumpSurface(
          tester,
          vp,
          'Shell',
          const Shell(),
          wrapInScaffold: false,
          afterPump: (t) async {
            // Home «Моя волна» header must NEVER show Settings ⚙, "Штиль", or "Настроить волну" in ANY orientation!
            expect(find.byIcon(Icons.settings_rounded), findsNothing);
            expect(find.textContaining('Штиль'), findsNothing);
            expect(find.textContaining('Настроить волну'), findsNothing);
            expect(find.byIcon(Icons.tune_rounded), findsNothing);

            final isCockpit = ScreenLayout.isCockpitSize(Size(vp.width, vp.height));
            if (isCockpit) {
              // Landscape Split-Cockpit (e.g. 800x360, 667x375):
              // 1. Bottom NavigationBar and bottom MiniPlayer are hidden.
              expect(find.byType(NavigationBar), findsNothing);
              expect(find.byType(MiniPlayer), findsNothing);

              // 2. Cover-First Left Player Dock (width: (vp.width * 0.31).clamp(200, 236))
              final expectedDockW = (vp.width * 0.31).clamp(200.0, 236.0);
              final prevRect = t.getRect(find.byIcon(Icons.skip_previous_rounded).first);
              final playRect = t.getRect(find.byIcon(Icons.play_arrow_rounded).first);
              final nextRect = t.getRect(find.byIcon(Icons.skip_next_rounded).first);
              expect(prevRect.left, greaterThanOrEqualTo(0.0));
              expect(nextRect.right, lessThanOrEqualTo(expectedDockW + 1.5));
              expect((prevRect.center.dy - playRect.center.dy).abs(), lessThanOrEqualTo(1.5));
              expect((nextRect.center.dy - playRect.center.dy).abs(), lessThanOrEqualTo(1.5));

              // Synced lyrics button ('Текст' tooltip) flips cleanly when track has lyrics
              if (find.byTooltip('Текст').evaluate().isNotEmpty) {
                await t.tap(find.byTooltip('Текст').first);
                await t.pump();
                await t.pump(const Duration(milliseconds: 50));
              }

              // 3. Floating Vertically Centered Right Capsule Dock (4 icon-only destinations, compact pill, zero labels)
              final railTooltips = ['Главная', 'Поиск', 'Медиатека', 'Профиль'];
              final railRects = <Rect>[];
              for (final label in railTooltips) {
                final tipFinder = find.byTooltip(label);
                expect(tipFinder, findsOneWidget, reason: '[${vp.name}] Missing right-rail Tooltip($label)');
                railRects.add(t.getRect(tipFinder));
                // No visible text label painted on right rail for tab names unless inside Center Pane
              }
              expect(find.text('Главная'), findsNothing);
              final railX = railRects.first.center.dx;
              expect(railX, greaterThanOrEqualTo(vp.width - 44.5));
              for (final rr in railRects) {
                expect((rr.center.dx - railX).abs(), lessThanOrEqualTo(0.5));
              }
              final safeH = vp.height - vp.topPad - vp.bottomPad;
              final safeMidY = vp.topPad + safeH / 2.0;
              final railMidY = (railRects.first.top + railRects.last.bottom) / 2.0;
              expect(
                (railMidY - safeMidY).abs(),
                lessThanOrEqualTo(2.0),
                reason: '[${vp.name}] Right rail 4 icons not vertically centered: railMidY=$railMidY vs safeMidY=$safeMidY',
              );
              expect(
                railRects.last.bottom - railRects.first.top,
                lessThanOrEqualTo(safeH * 0.72),
                reason: '[${vp.name}] Right capsule dock must stay compact around 4 icons, not span full screen height',
              );

              // 4. Switch right-rail tabs -> Search (clean, no MoodGrid, no Roulette) -> М2 Library -> П2 Profile (with Settings ⚙)
              await t.tap(find.byTooltip('Поиск'));
              await t.pump();
              await t.pump(const Duration(milliseconds: 80));
              expect(find.byType(MoodGrid), findsNothing);
              expect(find.byIcon(Icons.casino_rounded), findsNothing);
              expect(find.text('Рулетка'), findsNothing);
              expect(find.byIcon(Icons.settings_rounded), findsNothing);
              expect(find.text('Недавние'), findsOneWidget);

              await t.tap(find.byTooltip('Медиатека'));
              await t.pump();
              await t.pump(const Duration(milliseconds: 80));
              expect(find.text('Медиатека'), findsOneWidget);
              expect(find.byIcon(Icons.history_rounded), findsOneWidget);
              expect(find.byIcon(Icons.settings_rounded), findsNothing);

              await t.tap(find.byTooltip('Профиль'));
              await t.pump();
              for (var i = 0; i < 4; i++) {
                await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
                await t.pump();
              }
              await t.pump(const Duration(milliseconds: 80));
              expect(
                find.byIcon(Icons.settings_rounded),
                findsOneWidget,
                reason: '[${vp.name}] Cockpit Profile tab (П2) must show exactly 1 Settings ⚙ button!',
              );
            } else {
              // Portrait / Split-Screen / Unfolded Foldable: bottom NavigationBar + MiniPlayer
              final navIcons = find
                  .descendant(of: find.byType(NavigationBar), matching: find.byType(Icon))
                  .evaluate()
                  .map((e) => e.renderObject! as RenderBox)
                  .where((b) => b.hasSize && b.size.width > 0)
                  .map((b) => b.localToGlobal(Offset.zero) & b.size)
                  .toList();
              expect(navIcons.length, greaterThanOrEqualTo(4));
              if (vp.height >= 380) {
                final navY = navIcons.first.center.dy;
                for (final r in navIcons) {
                  expect(
                    (r.center.dy - navY).abs(),
                    lessThanOrEqualTo(1.5),
                    reason: '[${vp.name}] NavigationBar icon vertically shifted: $r vs y=$navY',
                  );
                }
              } else {
                final unselectedY = navIcons.last.center.dy;
                for (final r in navIcons.skip(1)) {
                  expect(
                    (r.center.dy - unselectedY).abs(),
                    lessThanOrEqualTo(1.5),
                    reason: '[${vp.name}] Unselected NavigationBar icons misaligned: $r vs y=$unselectedY',
                  );
                }
              }

              // MiniPlayer play & skip-next icons must share vertical center.
              final miniPlay = find.descendant(
                of: find.byType(MiniPlayer),
                matching: find.byIcon(Icons.play_arrow_rounded),
              );
              final miniNext = find.descendant(
                of: find.byType(MiniPlayer),
                matching: find.byIcon(Icons.skip_next_rounded),
              );
              expect(miniPlay, findsOneWidget);
              expect(miniNext, findsOneWidget);
              final playRect = t.getRect(miniPlay);
              final nextRect = t.getRect(miniNext);
              expect(
                (playRect.center.dy - nextRect.center.dy).abs(),
                lessThanOrEqualTo(1.5),
                reason: '[${vp.name}] MiniPlayer play & next icons misaligned: $playRect vs $nextRect',
              );
            }
          },
        );

        await _pumpSurface(
          tester,
          vp,
          'PlayerPage',
          const PlayerPage(),
          wrapInScaffold: false,
          afterPump: (t) async {
            // Transport controls: shuffle, skip_previous, play_arrow, skip_next, download must align vertically
            // and keep Play dead-center between skip_previous and skip_next.
            final prevFinder = find.byIcon(Icons.skip_previous_rounded);
            final playFinder = find.byIcon(Icons.play_arrow_rounded);
            final nextFinder = find.byIcon(Icons.skip_next_rounded);
            final shuffleFinder = find.byIcon(Icons.shuffle_rounded);
            expect(find.byIcon(Icons.timer_outlined), findsNothing);
            if (prevFinder.evaluate().isNotEmpty &&
                playFinder.evaluate().isNotEmpty &&
                nextFinder.evaluate().isNotEmpty) {
              final prevR = t.getRect(prevFinder.first);
              final playR = t.getRect(playFinder.first);
              final nextR = t.getRect(nextFinder.first);
              expect((prevR.center.dy - playR.center.dy).abs(), lessThanOrEqualTo(1.5));
              expect((nextR.center.dy - playR.center.dy).abs(), lessThanOrEqualTo(1.5));
              expect(prevR.right, lessThanOrEqualTo(playR.left + 8.0));
              expect(playR.right, lessThanOrEqualTo(nextR.left + 8.0));
              // Symmetry check: midpoint of skip_previous & skip_next matches play button center!
              final midX = (prevR.center.dx + nextR.center.dx) / 2;
              expect(
                (playR.center.dx - midX).abs(),
                lessThanOrEqualTo(2.0),
                reason: '[${vp.name}] PlayerPage Play button off-center: play=${playR.center.dx}, mid=$midX',
              );
              // Utility pill row below transport: repeat, lyrics, shuffle aligned horizontally.
              expect(shuffleFinder, findsOneWidget);
              final repeatFinder = find.byIcon(Icons.repeat_rounded);
              if (repeatFinder.evaluate().isNotEmpty) {
                final shufR = t.getRect(shuffleFinder.first);
                final repR = t.getRect(repeatFinder.first);
                expect((shufR.center.dy - repR.center.dy).abs(), lessThanOrEqualTo(1.5));
                expect(shufR.center.dy, greaterThan(playR.center.dy));
              }
            }
          },
        );
      });
    }
  });

  group('19-viewport sweep: WaveStreakBadge, 4-card MoodGrid/MoodPage & QrScanFrameOverlay / QrLoginPage', () {
    test('Core 4-card moods catalog matches Website v2 + wave mood IDs', () {
      expect(moods.length, 4);
      expect(
        moods.map((m) => m.id).toList(),
        equals(['night', 'energetic', 'chill', 'sad']),
      );
      expect(
        moods.map((m) => m.waveMoodId).toList(),
        equals([null, 2, 3, 1]),
      );
    });

    testWidgets('MoodGrid 4-column wide tablet/desktop layout @ 960x640', (tester) async {
      const wideVp = ViewportSpec(
        name: 'Wide Tablet Landscape 960x640',
        width: 960,
        height: 640,
        dpr: 2.0,
        textScale: 1.25,
      );
      await _pumpSurface(
        tester,
        wideVp,
        'MoodGrid(4-col-960x640)',
        ListView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          children: const [MoodGrid()],
        ),
        afterPump: (t) async {
          final grid = t.widget<GridView>(
            find.descendant(of: find.byType(MoodGrid), matching: find.byType(GridView)),
          );
          final delegate = grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
          expect(delegate.crossAxisCount, 4);
          for (final m in moods) {
            expect(find.text(m.ru), findsOneWidget);
          }
        },
      );
    });

    for (final vp in kViewports) {
      testWidgets('WaveStreakBadge, 4-card MoodGrid/MoodPage & QR scan frame @ ${vp.name}', (tester) async {
        // 1. WaveStreakBadge (full + compact) + StreakFireIcon + waveShowStreak / streak==0 visibility rules
        waveShowStreak.value = true;
        waveStreak.value = const WaveStreakState(streak: 42, best: 87, tier: 2, nextAt: 50);

        await _pumpSurface(
          tester,
          vp,
          'WaveStreakBadge',
          const Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: WaveStreakBadge(compact: false)),
                SizedBox(width: 8),
                Flexible(child: WaveStreakBadge(compact: true)),
              ],
            ),
          ),
          afterPump: (t) async {
            expect(find.byType(StreakFireIcon), findsNWidgets(2));
            expect(find.text('42'), findsNWidgets(2));
            expect(find.textContaining('Штиль'), findsNothing);
            for (final fireEl in find.byType(StreakFireIcon).evaluate()) {
              final box = fireEl.renderObject! as RenderBox;
              expect(box.size.width, greaterThanOrEqualTo(14.0));
              expect(box.size.width, closeTo(box.size.height, 0.01));
            }

            // Toggle setting off -> badge collapses completely
            waveShowStreak.value = false;
            await t.pump();
            expect(find.byType(StreakFireIcon), findsNothing);
            expect(find.text('42'), findsNothing);

            // Setting on, but streak == 0 -> badge collapses completely (no "Штиль"!)
            waveShowStreak.value = true;
            waveStreak.value = const WaveStreakState(streak: 0, best: 87);
            await t.pump();
            expect(find.byType(StreakFireIcon), findsNothing);
            expect(find.textContaining('Штиль'), findsNothing);

            // Restore active streak
            waveStreak.value = const WaveStreakState(streak: 42, best: 87, tier: 2, nextAt: 50);
            await t.pump();
            expect(find.byType(StreakFireIcon), findsNWidgets(2));
          },
        );

        // 2. Standalone 4-card MoodGrid & MoodPage (waveMoodId: 1 «Грустное»)
        await _pumpSurface(
          tester,
          vp,
          'MoodGrid(4-v2-cards)',
          ListView(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            children: const [MoodGrid()],
          ),
          afterPump: (t) async {
            final gridFinder = find.descendant(
              of: find.byType(MoodGrid),
              matching: find.byType(GridView),
            );
            expect(gridFinder, findsOneWidget);
            final grid = t.widget<GridView>(gridFinder);
            final delegate = grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
            final availW = vp.width - 24.0;
            final expectedCols = availW >= 820 ? 4 : 2;
            expect(delegate.crossAxisCount, expectedCols);
            expect(find.text('Ночной драйв'), findsOneWidget);
            expect(find.text('Бодрое'), findsOneWidget);
          },
        );

        await _pumpSurface(
          tester,
          vp,
          'MoodPage(sad-wave1)',
          MoodPage(mood: moods.last),
          wrapInScaffold: false,
        );

        // 2. QrScanFrameOverlay inside loose centered Stack (exact MobileScanner.overlayBuilder geometry!)
        final scanArea = Size(vp.width, (vp.height - vp.topPad - vp.bottomPad - 56).clamp(160.0, 2000.0));
        await _pumpSurface(
          tester,
          vp,
          'QrScanFrameOverlay',
          SizedBox.fromSize(
            size: scanArea,
            child: Stack(
              alignment: Alignment.center,
              children: [
                QrScanFrameOverlay(constraints: BoxConstraints.tight(scanArea)),
              ],
            ),
          ),
          afterPump: (t) async {
            final paintFinder = find.descendant(
              of: find.byType(QrScanFrameOverlay),
              matching: find.byType(CustomPaint),
            );
            expect(paintFinder, findsOneWidget);
            final paintWidget = t.widget<CustomPaint>(paintFinder);
            final box = t.renderObject<RenderBox>(paintFinder);
            expect(
              box.size,
              equals(scanArea),
              reason: '[${vp.name}] CustomPaint collapsed instead of matching scanner constraints!',
            );
            final painter = paintWidget.painter! as ScanFramePainter;
            expect(painter.cutout.width, greaterThanOrEqualTo(96.0));
            expect(painter.cutout.height, greaterThanOrEqualTo(96.0));
            expect(
              (painter.cutout.center.dx - scanArea.width / 2).abs(),
              lessThanOrEqualTo(0.5),
              reason: '[${vp.name}] QR scan cutout not horizontally centered: ${painter.cutout} in $scanArea',
            );
            expect(painter.cutout.left, greaterThanOrEqualTo(0.0));
            expect(painter.cutout.right, lessThanOrEqualTo(scanArea.width));
            expect(painter.cutout.top, greaterThanOrEqualTo(0.0));
            expect(painter.cutout.bottom, lessThanOrEqualTo(scanArea.height));
          },
        );

        // 3. Full QrLoginPage (scan view + manual code view)
        await _pumpSurface(
          tester,
          vp,
          'QrLoginPage',
          const QrLoginPage(),
          wrapInScaffold: false,
          afterPump: (t) async {
            final manualBtn = find.byIcon(Icons.keyboard_rounded);
            if (manualBtn.evaluate().isNotEmpty) {
              await t.tap(manualBtn.first);
              await t.pump();
              await t.pump(const Duration(milliseconds: 50));
            }
          },
        );
      });
    }
  });

  group('19-viewport sweep: LibraryPage, ArtistPage, AuthPage, SettingsPage & Privacy', () {
    for (final vp in kViewports) {
      testWidgets('Secondary pages & forms @ ${vp.name}', (tester) async {
        // LibraryPage (portrait + М2 landscape) + Scope 1 (playlist search by title & inner track) + Scope 2 (_AllTracks search)
        await _pumpSurface(
          tester,
          vp,
          'LibraryPage+SearchScopes1And2',
          const LibraryPage(),
          afterPump: (t) async {
            await t.pump();
            await t.pump(const Duration(milliseconds: 80));
            final searchToggle = find.byTooltip('Поиск по медиатеке');
            expect(searchToggle, findsOneWidget);
            await t.tap(searchToggle);
            await t.pump();
            await t.pump(const Duration(milliseconds: 60));

            // Scope 1: Playlist search matching inner track artist ('Cocteau' -> keeps 'Дрим-поп', hides 'В дорогу на рассвете')
            final field = find.byType(TextField).first;
            await t.enterText(field, 'Cocteau');
            await t.pump();
            await t.pump(const Duration(milliseconds: 80));
            if (find.text('Дрим-поп').evaluate().isEmpty) {
              // In portrait, _StatsRow sits above _PlaylistGrid in the ListView; scroll down to materialize grid.
              await t.scrollUntilVisible(
                find.text('Дрим-поп'),
                140,
                scrollable: find.byType(Scrollable).first,
              );
              await t.pump();
            }
            expect(find.text('Дрим-поп'), findsOneWidget);
            expect(find.text('В дорогу на рассвете'), findsNothing);

            // Scroll back to top if needed so 'Треки' PillSwitch is visible, then test Scope 2 (_AllTracks search)
            if (find.text('Треки').evaluate().isEmpty) {
              final scrollableState = t.state<ScrollableState>(find.byType(Scrollable).first);
              scrollableState.position.jumpTo(0);
              await t.pump();
            }
            await t.enterText(find.byType(TextField).first, 'Альянс');
            await t.pump();
            await t.tap(find.text('Треки'));
            await t.pump();
            await t.pump(const Duration(milliseconds: 80));
            expect(find.textContaining('Альянс'), findsWidgets);
            expect(find.textContaining('Cocteau Twins'), findsNothing);

            // Close inline M3 search bar via '×'
            await t.tap(find.byTooltip('Закрыть поиск'));
            await t.pump();
          },
        );

        // Scope 3a: PlaylistPage in-playlist track search
        await _pumpSurface(
          tester,
          vp,
          'PlaylistPage+InPlaylistSearch',
          const PlaylistPage(id: 'pl-1'),
          wrapInScaffold: false,
          afterPump: (t) async {
            await t.pump();
            await t.pump(const Duration(milliseconds: 60));
            final inPlSearch = find.byTooltip('Поиск в плейлисте');
            expect(inPlSearch, findsOneWidget);
            await t.tap(inPlSearch);
            await t.pump();
            await t.enterText(find.byType(TextField).first, 'Альянс');
            await t.pump();
            await t.pump(const Duration(milliseconds: 60));
            if (find.textContaining('Альянс').evaluate().isEmpty) {
              await t.scrollUntilVisible(
                find.textContaining('Альянс'),
                80,
                scrollable: find.byType(Scrollable).first,
              );
            }
            expect(find.textContaining('Альянс'), findsWidgets);
          },
        );

        // Scope 3b: FavoritesPage in-favorites track search
        await _pumpSurface(
          tester,
          vp,
          'FavoritesPage+InFavoritesSearch',
          const FavoritesPage(),
          wrapInScaffold: false,
          afterPump: (t) async {
            await t.pump();
            await t.pump(const Duration(milliseconds: 60));
            final inFavSearch = find.byTooltip('Поиск в плейлисте');
            expect(inFavSearch, findsOneWidget);
            await t.tap(inFavSearch);
            await t.pump();
            await t.enterText(find.byType(TextField).first, 'Cocteau');
            await t.pump();
            await t.pump(const Duration(milliseconds: 80));
            if (find.textContaining('Cocteau Twins').evaluate().isEmpty) {
              await t.scrollUntilVisible(
                find.textContaining('Cocteau Twins'),
                80,
                scrollable: find.byType(Scrollable).first,
              );
            }
            expect(find.textContaining('Cocteau Twins'), findsWidgets);
          },
        );

        await _pumpSurface(
          tester,
          vp,
          'ArtistPage',
          const ArtistPage(
            name: 'Молчат Дома',
            source: 'soundcloud',
            preloaded: Artist(
              name: 'Молчат Дома',
              avatar: null,
              followers: '3445351',
              tracks: _demoTracks,
            ),
          ),
          wrapInScaffold: false,
        );

        await _pumpSurface(
          tester,
          vp,
          'AuthPage',
          const AuthPage(),
          wrapInScaffold: false,
        );

        await _pumpSurface(
          tester,
          vp,
          'SettingsPage',
          const SettingsPage(),
          wrapInScaffold: false,
          afterPump: (t) async {
            final streakSwitchTitle = find.text('Огонёк треков подряд');
            await t.scrollUntilVisible(
              streakSwitchTitle,
              120,
              scrollable: find.byType(Scrollable).first,
            );
            await t.pump();
            expect(streakSwitchTitle, findsOneWidget);
            expect(find.byType(StreakFireIcon), findsOneWidget);
          },
        );

        await _pumpSurface(
          tester,
          vp,
          'WaveSettingsPage(M3-Expressive-no-ChoiceChips)',
          const WaveSettingsPage(),
          wrapInScaffold: false,
          afterPump: (t) async {
            expect(find.byType(ChoiceChip), findsNothing);
            expect(find.byIcon(Icons.check_rounded), findsWidgets);
          },
        );

        Api.instance.account.value = Account(const {
          'id': 42,
          'username': 'konstantinopolsky_wave',
          'display_name': 'Александр Константинопольский',
          'email': 'alex.konstantinopolsky@example.com',
          'telegram': {'username': 'alex_wave_music'},
          'google': {'email': 'alex.konstantinopolsky@gmail.com'},
          'has_password': true,
        });
        await _pumpSurface(
          tester,
          vp,
          'AccountPage',
          const AccountPage(),
          wrapInScaffold: false,
        );
        Api.instance.account.value = null;

        await _pumpSurface(
          tester,
          vp,
          'SearchPage(tile-free+no-roulette)',
          const SearchPage(),
          afterPump: (t) async {
            // Both portrait and landscape SearchPage omit MoodGrid & Roulette button and render Недавние!
            expect(find.byType(MoodGrid), findsNothing);
            expect(find.byIcon(Icons.casino_rounded), findsNothing);
            expect(find.text('Рулетка'), findsNothing);
            expect(find.text('Недавние'), findsOneWidget);
          },
        );

        await _pumpSurface(
          tester,
          vp,
          'TrackMenuSheet',
          Builder(
            builder: (ctx) => Center(
              child: FilledButton(
                onPressed: () => showTrackMenu(ctx, _demoTracks.first, onRemove: () {}),
                child: const Text('open_track_menu'),
              ),
            ),
          ),
          afterPump: (t) async {
            await t.tap(find.text('open_track_menu'));
            await t.pump();
            await t.pump(const Duration(milliseconds: 350));
          },
        );

        await _pumpSurface(
          tester,
          vp,
          'PeopleSheet',
          Builder(
            builder: (ctx) => Center(
              child: FilledButton(
                onPressed: () => showPeopleSheet(
                  ctx,
                  title: 'Друзья и подписчики',
                  people: Profile.demo(images: false).friends!,
                ),
                child: const Text('open_people'),
              ),
            ),
          ),
          afterPump: (t) async {
            await t.tap(find.text('open_people'));
            await t.pump();
            await t.pump(const Duration(milliseconds: 350));
          },
        );

        await _pumpSurface(
          tester,
          vp,
          'PrivacySettingsPage',
          PrivacySettingsPage(
            initial: const ProfilePrivacy(stats: Vis.friends, comments: Vis.nobody),
            onChanged: (_) {},
          ),
          wrapInScaffold: false,
        );

        await _pumpSurface(
          tester,
          vp,
          'PlayerExtras+Scrubber',
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PillSwitch(
                  items: const [
                    (Icons.queue_music_rounded, 'Далее'),
                    (Icons.lyrics_rounded, 'Текст'),
                    (Icons.radio_rounded, 'Похожие'),
                  ],
                  selected: 1,
                  onChanged: (_) {},
                ),
                const SizedBox(height: 12),
                WavyScrubber(hot: const (0.42, 0.56), hotLabel: '1:32', onHot: () {}),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    DownloadButton(track: _demoTracks.first, keepSlot: true),
                    const SizedBox(width: 12),
                    LikeButton(track: _demoTracks.first),
                  ],
                ),
              ],
            ),
          ),
        );
      });
    }
  });

  testWidgets('Landscape Split-Cockpit renders seamless left gradient + 1:1 cover + floating right pill', (tester) async {
    const vpSize = Size(850, 390);
    tester.view.physicalSize = vpSize * 2.0;
    tester.view.devicePixelRatio = 2.0;
    tester.view.padding = FakeViewPadding(top: 0, bottom: 24, left: 24, right: 16);
    tester.view.viewPadding = FakeViewPadding(top: 0, bottom: 24, left: 24, right: 16);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.view.resetPadding();
      tester.view.resetViewPadding();
      appGradient.value = const AppGradient();
    });

    appGradient.value = const AppGradient(mode: 'color', color: Color(0xFFE5484D));
    final capKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: capKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: glassTheme(polyTheme()),
          builder: (context, child) => GradientBackdrop(child: child!),
          home: const Shell(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Switch to Library ('Медиатека') to mirror user's exact phone landscape layout
    await tester.tap(find.byTooltip('Медиатека'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));

    expect(find.text('Медиатека'), findsOneWidget);

    final outPath = Platform.environment['COCKPIT_PREVIEW_OUT'];
    if (outPath != null && outPath.isNotEmpty) {
      await tester.runAsync(() async {
        final boundary = capKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final img = await boundary.toImage(pixelRatio: 2.0);
        final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
        if (bytes != null) {
          File(outPath).writeAsBytesSync(bytes.buffer.asUint8List());
        }
        img.dispose();
      });
    }
  });

  testWidgets('PlayerPage renders clean Best Moment scrubber, active Shuffle pill, and Sleep Timer in three-dots menu', (tester) async {
    const vpSize = Size(393, 852);
    tester.view.physicalSize = vpSize * 2.0;
    tester.view.devicePixelRatio = 2.0;
    tester.view.padding = FakeViewPadding(top: 48, bottom: 34, left: 0, right: 0);
    tester.view.viewPadding = FakeViewPadding(top: 48, bottom: 34, left: 0, right: 0);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.view.resetPadding();
      tester.view.resetViewPadding();
      audio.shuffleOn.value = false;
    });

    audio.shuffleOn.value = false;
    final capKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: capKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: glassTheme(polyTheme()),
          home: const PlayerPage(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));

    // Best moment pill is rendered cleanly without legacy lightning bolt.
    expect(find.byIcon(Icons.bolt_rounded), findsNothing);
    expect(find.byIcon(Icons.graphic_eq_rounded), findsOneWidget);
    expect(find.textContaining('Лучший момент'), findsOneWidget);

    // Toggle Shuffle ON and verify tonal button state.
    expect(audio.shuffleOn.value, isFalse);
    await tester.tap(find.byIcon(Icons.shuffle_rounded));
    await tester.pump(const Duration(milliseconds: 150));
    expect(audio.shuffleOn.value, isTrue);

    final outPath = Platform.environment['PLAYER_PREVIEW_OUT'];
    if (outPath != null && outPath.isNotEmpty) {
      await tester.runAsync(() async {
        final boundary = capKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final img = await boundary.toImage(pixelRatio: 2.0);
        final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
        if (bytes != null) {
          File(outPath).writeAsBytesSync(bytes.buffer.asUint8List());
        }
        img.dispose();
      });
    }

    // Open top-bar three-dots menu and verify Sleep Timer moved inside it.
    await tester.tap(find.byIcon(Icons.more_vert_rounded).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Таймер сна'), findsOneWidget);
    expect(find.byIcon(Icons.timer_outlined), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('ProfilePage renders local fallback + Settings on frame 0 and opens SettingsPage when server is unreachable', (tester) async {
    const vpSize = Size(393, 852);
    tester.view.physicalSize = vpSize * 2.0;
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      Api.instance.account.value = null;
      resetOwnProfileMemoryCache();
    });

    resetOwnProfileMemoryCache();
    Api.instance.account.value = Account(const {
      'id': 77,
      'username': 'offline_beta',
      'display_name': 'Offline Beta',
      'tester': true,
    });

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: polyTheme(),
        home: const Scaffold(body: ProfilePage()),
      ),
    );

    // Frame 0 (<100ms): no blocking spinner, fallback profile & Settings button already visible.
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Offline Beta'), findsOneWidget);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);

    for (var i = 0; i < 4; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 80));

    // Offline banner + retry button appear non-blockingly while local library playlists render.
    expect(find.text('Нет связи с сервером — показан локальный профиль'), findsOneWidget);
    expect(find.text('Повторить'), findsOneWidget);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);

    // Tapping Settings opens SettingsPage even while offline.
    await tester.tap(find.byIcon(Icons.settings_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(SettingsPage), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('PlayerPage has zero gradient in default off mode and enables adaptive backdrop in other themes', (tester) async {
    const vpSize = Size(390, 844);
    tester.view.physicalSize = vpSize * 2.0;
    tester.view.devicePixelRatio = 2.0;
    final prevGrad = appGradient.value;
    final prevItem = audio.mediaItem.valueOrNull;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      appGradient.value = prevGrad;
      audio.mediaItem.add(prevItem);
    });

    appGradient.value = const AppGradient();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: polyTheme(),
        home: const PlayerPage(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Default theme without gradient: clean solid surface, zero gradient backdrop.
    final sheetBg = tester.widget<ColoredBox>(find.byKey(const ValueKey('player_sheet_bg')));
    expect(sheetBg.color, polyTheme().colorScheme.surface.withValues(alpha: 1.0));
    expect(find.byKey(const ValueKey('player_adaptive_backdrop')), findsNothing);
    expect(find.byKey(const ValueKey('player_adaptive_backdrop_fallback')), findsNothing);

    // Other gradient theme without track artwork -> falls back cleanly to theme backdrop.
    appGradient.value = const AppGradient(mode: 'color', color: Color(0xFF2EC4B6));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('player_adaptive_backdrop_fallback')), findsOneWidget);

    // Playing track with cover artwork -> enables song-adaptive backdrop.
    audio.mediaItem.add(MediaItem(
      id: 'soundcloud:sc-cover',
      title: 'Adaptive Song',
      artist: 'Poly Artist',
      artUri: Uri.parse('https://i1.sndcdn.com/artworks-demo-t500x500.jpg'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('player_adaptive_backdrop')), findsOneWidget);

    // Turning gradient back off removes the backdrop immediately.
    appGradient.value = const AppGradient();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('player_adaptive_backdrop')), findsNothing);
    expect(find.byKey(const ValueKey('player_adaptive_backdrop_fallback')), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('MiniPlayer title tap expands PlayerPage (not AlbumPage), while expanded PlayerPage title tap opens AlbumPage', (tester) async {
    const vpSize = Size(390, 844);
    tester.view.physicalSize = vpSize * 2.0;
    tester.view.devicePixelRatio = 2.0;
    final prevTracks = audio.tracks;
    final prevItem = audio.mediaItem.valueOrNull;
    final prevFetcher = debugAlbumFetcher;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      audio.tracks = prevTracks;
      audio.mediaItem.add(prevItem);
      debugAlbumFetcher = prevFetcher;
      clearTrackAlbumCache();
    });

    final seedTrack = const Track(
      source: 'youtube',
      id: '4NRXx6U8ABQ',
      title: 'Blinding Lights',
      artist: 'The Weeknd',
      artwork: null,
      durationSec: 200.0,
      url: 'http://127.0.0.1:0/t/youtube/4NRXx6U8ABQ',
    );
    audio.tracks = [seedTrack];
    audio.mediaItem.add(MediaItem(
      id: '${seedTrack.source}:${seedTrack.id}',
      title: seedTrack.title,
      artist: seedTrack.artist,
      duration: Duration(seconds: seedTrack.durationSec.round()),
    ));

    var albumFetchCount = 0;
    debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
      albumFetchCount++;
      return AlbumData(
        id: 'test-alb-1',
        source: seed.source,
        title: 'Demo Studio Album',
        artist: seed.artist,
        year: 2024,
        tracks: [seed],
        seedIndex: 0,
      );
    };

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: polyTheme(),
        home: const Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: MiniPlayer(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // 1. Tapping the title inside MiniPlayer must expand PlayerPage, NOT open AlbumPage.
    final miniTitle = find.descendant(
      of: find.byType(MiniPlayer),
      matching: find.text(seedTrack.title),
    );
    expect(miniTitle, findsWidgets);
    await tester.tap(miniTitle.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));

    expect(find.byType(PlayerPage), findsOneWidget);
    expect(find.byType(AlbumPage), findsNothing);
    expect(albumFetchCount, 0);

    // 2. Tapping the title inside the expanded PlayerPage MUST open AlbumPage.
    final expandedTitle = find.descendant(
      of: find.byType(PlayerPage),
      matching: find.text(seedTrack.title),
    );
    expect(expandedTitle, findsWidgets);
    await tester.tap(expandedTitle.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));

    expect(find.byType(AlbumPage), findsOneWidget);
    expect(albumFetchCount, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });
}
