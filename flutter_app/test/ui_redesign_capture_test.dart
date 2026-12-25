// Deterministic full-window (1440x900) BEFORE / AFTER UI screenshot capture
// harness for the Poly Music Desktop UI redesign tasks.
//
// Usage:
//   BEFORE: flutter test --no-pub --update-goldens test/ui_redesign_capture_test.dart
//   AFTER:  flutter test --no-pub --update-goldens --dart-define=UI_STAGE=after test/ui_redesign_capture_test.dart
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode, ProcessingState;
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/audio.dart'
    show PolyAudioHandler, PolyPlayerView, RoomLink;
import 'package:poly_music/avatar.dart' show PolyStarburstMark;
import 'package:poly_music/desktop/desktop_account_view.dart';
import 'package:poly_music/desktop/desktop_motion.dart'
    show DesktopCollapsibleSidePane;
import 'package:poly_music/desktop/desktop_player_bar.dart';
import 'package:poly_music/desktop/desktop_profile_view.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/desktop_window_chrome.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/web_core.dart';

const String _stage = String.fromEnvironment('UI_STAGE', defaultValue: 'before');
const Size _captureSize = Size(1440, 900);

const List<Track> _sampleTracks = <Track>[
  Track(
    source: 'soundcloud',
    id: 'ui-cap-1',
    title: 'Midnight Signal',
    artist: 'Poly Synth',
    artwork: null,
    durationSec: 195.0,
    url: 'http://127.0.0.1:0/ui-cap-1',
  ),
  Track(
    source: 'yandex',
    id: 'ui-cap-2',
    title: 'Neon Horizon',
    artist: 'Kavinsky',
    artwork: null,
    durationSec: 234.0,
    url: 'http://127.0.0.1:0/ui-cap-2',
  ),
  Track(
    source: 'vk',
    id: 'ui-cap-3',
    title: 'Afterglow',
    artist: 'Chromatics',
    artwork: null,
    durationSec: 258.0,
    url: 'http://127.0.0.1:0/ui-cap-3',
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
          position: const Duration(seconds: 74),
          duration: const Duration(seconds: 195),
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
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(0.82);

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

class _CaptureFakeCore extends WebRustCore {
  final Map<String, String> settings = <String, String>{};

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
      id == _sampleTracks.first.id;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => [
        PlaylistInfo(
          id: 'pl_night_drive',
          name: 'Night Drive',
          tracks: _sampleTracks,
        ),
        PlaylistInfo(
          id: 'pl_late_synth',
          name: 'Late Synth',
          tracks: [_sampleTracks[1], _sampleTracks[2]],
        ),
      ];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => _sampleTracks;

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => _sampleTracks;

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 342, hours: 28.4);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Poly Synth', 64), ('Kavinsky', 42), ('Chromatics', 29)];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [
        'Kavinsky',
        'Synthwave',
      ];
}

Future<void> _loadRealFonts() async {
  Future<bool> load(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return false;
    final loader = FontLoader(family)
      ..addFont(Future<ByteData>.value(ByteData.sublistView(f.readAsBytesSync())));
    await loader.load();
    return true;
  }

  await load('Onest', 'assets/fonts/Onest.ttf');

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

Future<void> _pumpShell(
  WidgetTester tester, {
  required _FakeAudioHandler fakeAudio,
}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  appLang.value = 'ru';
  themePreset.value = flowDarkPresetId;
  themeAccent.value = '#00D2FF';
  appGradient.value = const AppGradient();
  progressBarCompanion.value = ProgressBarCompanion.waveform;
  animQuality.value = AnimationQuality.smooth;
  snowEnabled.value = false;
  desktopUiZoom.value = 1.0;

  WinPlatformService.instance.hiddenToTray.value = false;
  WinPlatformService.instance.windowMinimized.value = false;
  WinPlatformService.instance.windowFocused.value = true;

  Api.instance.account.value = Account(<String, dynamic>{
    'id': 42,
    'username': 'Polyhrom',
    'display_name': 'Polyhrom',
    'tester': true,
    'email': 'demo@example.com',
  });

  audio = fakeAudio;

  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = _captureSize;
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
        home: const DesktopWindowFrame(child: DesktopShell()),
      ),
    ),
  );
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 120));
  }
}

void main() {
  late _CaptureFakeCore fakeCore;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _loadRealFonts();
    fakeCore = _CaptureFakeCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    TileOrder.instance.resetForTest();
  });

  tearDown(() {
    Api.instance.account.value = null;
    progressBarCompanion.value = ProgressBarCompanion.none;
    snowEnabled.value = true;
    animQuality.value = AnimationQuality.smooth;
    TileOrder.instance.resetForTest();
  });

  testWidgets('1. Full DesktopShell main view (sidebar, side panel, player bar)',
      (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    TestGesture? hoverGesture;
    try {
      await _pumpShell(tester, fakeAudio: fakeAudio);

      // If the rail-collapse button exists (BEFORE state), enter rail-hover peek
      // so the sidebar header displays Pin + » alongside all nav items.
      final collapseRailBtn = find.byTooltip('Свернуть в панель иконок');
      if (collapseRailBtn.evaluate().isNotEmpty) {
        animQuality.value = AnimationQuality.off;
        await tester.pump();
        await tester.tap(collapseRailBtn.first);
        await tester.pump();
        hoverGesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hoverGesture.addPointer(location: const Offset(24, 52));
        await tester.pump();
        await hoverGesture.moveTo(const Offset(28, 54));
        await tester.pump();
        animQuality.value = AnimationQuality.smooth;
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      if (_stage == 'after') {
        expect(
          find.byKey(const ValueKey('desktop_sidebar_collapse_toggle')),
          findsOneWidget,
        );
        expect(find.byTooltip('Очередь и текст'), findsNothing);
        expect(find.byTooltip('Текст песни'), findsNothing);
        expect(find.byTooltip('Слушать вместе'), findsNothing);
        expect(find.byTooltip('Очередь'), findsOneWidget);
        expect(find.text('Профиль'), findsNothing);
        expect(find.text('Обратная связь'), findsNothing);
        expect(find.text('Слушать вместе'), findsOneWidget);
        expect(find.text('Любимое'), findsOneWidget);

        // Verify generous horizontal spacing between Далее · Текст · Похожие tabs.
        final daleeRect = tester.getRect(find.text('Далее').first);
        final tekstRect = tester.getRect(find.text('Текст'));
        final pohozhieRect = tester.getRect(find.text('Похожие'));
        expect(tekstRect.left - daleeRect.right, greaterThanOrEqualTo(32.0));
        expect(pohozhieRect.left - tekstRect.right, greaterThanOrEqualTo(32.0));
      }

      await expectLater(
        find.byKey(const ValueKey('capture_root')),
        matchesGoldenFile('goldens/ui_redesign/${_stage}_1_shell_main.png'),
      );
    } finally {
      if (hoverGesture != null) {
        await hoverGesture.removePointer();
      }
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('2. Bottom player bar more (...) menu open', (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    try {
      await _pumpShell(tester, fakeAudio: fakeAudio);

      final moreBtn = find.descendant(
        of: find.byType(DesktopPlayerBar),
        matching: find.byIcon(Icons.more_horiz_rounded),
      );
      expect(moreBtn, findsOneWidget);
      await tester.tap(moreBtn);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }

      if (_stage == 'after') {
        expect(find.text('Другой источник'), findsOneWidget);
        expect(find.text('Стиль прогресс-бара'), findsNothing);
      }

      await expectLater(
        find.byKey(const ValueKey('capture_root')),
        matchesGoldenFile('goldens/ui_redesign/${_stage}_2_player_bar_menu.png'),
      );
    } finally {
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('3. Profile view header + bottom-left account card behavior',
      (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    try {
      await _pumpShell(tester, fakeAudio: fakeAudio);

      // Navigate to Profile (via sidebar 'Профиль' in BEFORE, or bottom-left me card in AFTER).
      final profileNav = find.text('Профиль');
      if (profileNav.evaluate().isNotEmpty) {
        await tester.tap(profileNav.first);
      } else {
        await tester.tap(find.byKey(const ValueKey('desktop_me_card')));
      }
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      expect(find.byType(DesktopProfileView), findsOneWidget);

      if (_stage == 'after') {
        final profileMore = find.byTooltip('Действия профиля');
        expect(profileMore, findsOneWidget);
        await tester.tap(profileMore);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }
        expect(find.text('Изменить профиль'), findsOneWidget);
        expect(find.text('Поделиться'), findsOneWidget);
        expect(find.text('Аккаунт и устройства'), findsOneWidget);
        expect(find.text('Синхронизировать'), findsOneWidget);
        expect(find.text('Войти по QR'), findsOneWidget);
        expect(find.text('Выйти'), findsOneWidget);
      }

      await expectLater(
        find.byKey(const ValueKey('capture_root')),
        matchesGoldenFile('goldens/ui_redesign/${_stage}_3_profile_page.png'),
      );

      // Verify what bottom-left account card currently opens (in BEFORE it opens DesktopAccountView).
      if (_stage == 'before') {
        await tester.tap(find.text('@Polyhrom').last);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(find.byType(DesktopAccountView), findsOneWidget);
      }
    } finally {
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('4. Settings view showing current Feedback placement',
      (tester) async {
    final fakeAudio = _FakeAudioHandler(_sampleTracks);
    try {
      await _pumpShell(tester, fakeAudio: fakeAudio);

      await tester.tap(find.text('Настройки').first);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      expect(find.byType(DesktopSettingsView), findsOneWidget);

      if (_stage == 'before') {
        final privacyTab = find.text('Приватность');
        if (privacyTab.evaluate().isNotEmpty) {
          await tester.tap(privacyTab.first);
          for (var i = 0; i < 5; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
        }
      } else {
        // Verify zero Feedback in Tab 3 (Приватность).
        await tester.tap(find.text('Приватность').first);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(find.text('Обратная связь'), findsNothing);
        expect(find.text('Нашли баг или есть идея?'), findsNothing);

        // Switch to Tab 4 (Данные и система) and scroll cleanly to ОБРАТНАЯ СВЯЗЬ.
        await tester.tap(find.text('Данные и система').first);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        final fbHeading = find.text('Нашли баг или есть идея?');
        expect(fbHeading, findsOneWidget);
        await tester.ensureVisible(fbHeading);
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }
        // In 2-column expanded layout, ОБРАТНАЯ СВЯЗЬ sits in the LEFT column
        // aligned with Импорт медиатеки and strictly left of right-column rows.
        final fbX = tester.getTopLeft(fbHeading).dx;
        final importX = tester.getTopLeft(find.text('Импорт медиатеки')).dx;
        final discordX = tester.getTopLeft(find.text('Статус в Discord')).dx;
        expect((fbX - importX).abs(), lessThan(40.0));
        expect(fbX, lessThan(discordX - 100.0));
      }

      await expectLater(
        find.byKey(const ValueKey('capture_root')),
        matchesGoldenFile('goldens/ui_redesign/${_stage}_4_settings_feedback.png'),
      );
    } finally {
      fakeAudio.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  if (_stage == 'after') {
    testWidgets('5. Playlists expanded full-column + inline edit (reorder & pin)',
        (tester) async {
      final fakeAudio = _FakeAudioHandler(_sampleTracks);
      TestGesture? hoverGesture;
      try {
        await _pumpShell(tester, fakeAudio: fakeAudio);

        final header = find.byKey(const ValueKey('desktop_playlists_header'));
        expect(header, findsOneWidget);
        hoverGesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hoverGesture.addPointer(location: tester.getCenter(header));
        await tester.pump();
        await hoverGesture.moveTo(tester.getCenter(header) + const Offset(2, 0));
        await tester.pump(const Duration(milliseconds: 100));

        final headerMenu =
            find.byKey(const ValueKey('desktop_playlists_header_menu'));
        expect(headerMenu, findsOneWidget);
        await tester.tap(headerMenu);
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }
        await tester.tap(find.text('Развернуть').last);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          find.byKey(const ValueKey('desktop_playlists_collapse_btn')),
          findsOneWidget,
        );

        // Open menu in expanded bar and enter Изменить (reorder + pin) mode.
        await tester.tap(headerMenu);
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }
        await tester.tap(find.text('Изменить').last);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          find.byKey(const ValueKey('desktop_playlists_done_btn')),
          findsOneWidget,
        );

        // Pin the first playlist item so both pinned and unpinned states show clearly.
        final pinBtn = find.byTooltip('Закрепить');
        if (pinBtn.evaluate().isNotEmpty) {
          await tester.tap(pinBtn.first);
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(milliseconds: 80));
          }
        }
        // Move cursor away so no stray hover highlight sits on a button.
        await hoverGesture.moveTo(const Offset(720, 450));
        await tester.pump(const Duration(milliseconds: 100));

        await expectLater(
          find.byKey(const ValueKey('capture_root')),
          matchesGoldenFile(
            'goldens/ui_redesign/${_stage}_5_playlists_edit_and_expand.png',
          ),
        );
      } finally {
        if (hoverGesture != null) {
          await hoverGesture.removePointer();
        }
        fakeAudio.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets(
        '6. Left sidebar collapsed into miniature rail (no > arrow, click Eye-Star logo to expand)',
        (tester) async {
      final fakeAudio = _FakeAudioHandler(_sampleTracks);
      TestGesture? hoverGesture;
      try {
        await _pumpShell(tester, fakeAudio: fakeAudio);

        final toggle =
            find.byKey(const ValueKey('desktop_sidebar_collapse_toggle'));
        expect(toggle, findsOneWidget);
        await tester.tap(toggle);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }

        // Hover over collapsed rail to prove zero hover-peek auto-expansion!
        hoverGesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hoverGesture.addPointer(location: const Offset(36, 260));
        await tester.pump();
        await hoverGesture.moveTo(const Offset(38, 265));
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        // Zero '>' chevron in collapsed rail; Eye-Star logo itself is the expand button.
        expect(
          find.descendant(
            of: find.byType(DesktopCollapsibleSidePane).first,
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsNothing,
        );
        final logoExpand =
            find.byKey(const ValueKey('desktop_sidebar_logo_expand'));
        expect(logoExpand, findsOneWidget);
        expect(
          find.descendant(
            of: logoExpand,
            matching: find.byType(PolyStarburstMark),
          ),
          findsOneWidget,
        );
        expect(find.byTooltip('Развернуть панель'), findsOneWidget);
        // Move pointer away and let InkWell hover fade complete for a clean screenshot.
        await hoverGesture.moveTo(const Offset(720, 450));
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }

        await expectLater(
          find.byKey(const ValueKey('capture_root')),
          matchesGoldenFile(
            'goldens/ui_redesign/${_stage}_6_sidebar_collapsed_rail.png',
          ),
        );

        // Clicking the Eye-Star logo expands the sidebar back cleanly.
        await tester.tap(logoExpand);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(find.text('Poly Music'), findsOneWidget);
        expect(
          find.descendant(
            of: toggle,
            matching: find.byIcon(Icons.chevron_left_rounded),
          ),
          findsOneWidget,
        );
      } finally {
        if (hoverGesture != null) {
          await hoverGesture.removePointer();
        }
        fakeAudio.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
