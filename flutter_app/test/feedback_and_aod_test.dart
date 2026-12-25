// Stage 2 v1.4.60+86 (2086) QA widget & unit test suite:
// 1. FeedbackSettingsCard responsive layout & RU/EN localization at 320x640, 390x844, 680x900.
// 2. showFeedbackSheet: unauthenticated sign-in gate, bug/idea mode switching,
//    tech-data switch + expandable diagnostic preview, and @Poly_Music_UPD_bot button.
// 3. AodConfig JSON round-trip + RU/EN i18n + AodScreen / preview / AodStudioPage
//    across all 4 modes (logo, track, combo, profile) and all 6 logo styles
//    (classic, neon, pulse, prism, vinyl, icon) at 360x800 with zero RenderFlex overflow.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:just_audio/just_audio.dart';
import 'package:package_info_plus/package_info_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:poly_music/aod_studio.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_icon.dart' show iconColor, iconStyle;
import 'package:poly_music/audio.dart';
import 'package:poly_music/auth_page.dart';
import 'package:poly_music/feedback_sheet.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/lyric_hit.dart' show LyricsData;
import 'package:poly_music/main.dart' show audio, startupReport;
import 'package:poly_music/poly_settings_controls.dart' show PolySettingsSwitch;
import 'package:poly_music/responsive.dart';
import 'package:poly_music/smart_wave.dart' show WaveStreakState, waveShowStreak, waveStreak;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/wave_sheet.dart' show StreakFireIcon, WaveStreakBadge;
import 'package:poly_music/web_core.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

const List<Track> _qaTracks = [
  Track(
    source: 'soundcloud',
    id: 'sc-qa-1',
    title: 'Судно (Борис Рыжий) — очень длинный ремикс для проверки OLED и карточек',
    artist: 'Молчат Дома & Приглашённый Исполнитель с Длинным Именем',
    artwork: null,
    durationSec: 215,
    url: 'http://127.0.0.1:0/sc-qa-1',
  ),
  Track(
    source: 'youtube',
    id: 'yt-qa-2',
    title: 'Heaven or Las Vegas',
    artist: 'Cocteau Twins',
    artwork: null,
    durationSec: 298,
    url: 'http://127.0.0.1:0/yt-qa-2',
  ),
];

class _QaFakeAudioPlayer implements AudioPlayer, PolyPlayerView {
  final StreamController<Duration> _pos = StreamController<Duration>.broadcast();
  final StreamController<bool> _playingCtrl = StreamController<bool>.broadcast();
  bool mockPlaying = false;

  @override
  Stream<Duration> get positionStream async* {
    yield const Duration(seconds: 48);
    yield* _pos.stream;
  }

  @override
  Stream<bool> get playingStream async* {
    yield mockPlaying;
    yield* _playingCtrl.stream;
  }

  @override
  Duration? get duration => const Duration(seconds: 215);

  @override
  Duration get position => const Duration(seconds: 48);

  @override
  Duration get bufferedPosition => const Duration(seconds: 120);

  @override
  bool get playing => mockPlaying;

  @override
  ProcessingState get processingState => ProcessingState.ready;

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

  void setPlayingState(bool next) {
    mockPlaying = next;
    _playingCtrl.add(next);
  }

  @override
  Future<void> play() async => setPlayingState(true);

  @override
  Future<void> pause() async => setPlayingState(false);

  @override
  Future<void> stop() async => setPlayingState(false);

  @override
  Future<void> seek(Duration? position, {int? index}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _QaFakeAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _QaFakeAudioHandler() {
    resetToDemoTracks();
  }

  final _QaFakeAudioPlayer _fakePlayer = _QaFakeAudioPlayer();

  @override
  PolyPlayerView get player => _fakePlayer;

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
  final List<String> recentPlayerLogs = <String>[
    '12:00:00 queue_load len=2 idx=0 first=soundcloud:sc-qa-1 wave=1',
  ];

  @override
  String diagnosticSummary() {
    final cur = current;
    final state = '${_fakePlayer.playing ? 'playing' : 'paused'}/ready';
    return [
      'state=$state pos=00:48/03:35 speed=1.00x',
      'wave=${isWave ? 'on' : 'off'} shuffle=${shuffleOn.value ? 'on' : 'off'} repeat=off',
      'queue=${tracks.length}+0 idx=${tracks.isEmpty ? -1 : 0} global=0'
          '${cur != null ? ' cur=${cur.source}:${cur.id}' : ''}',
      if (recentPlayerLogs.isNotEmpty) ...[
        'logs(${recentPlayerLogs.length}/${recentPlayerLogs.length}):',
        ...recentPlayerLogs,
      ],
    ].join('\n');
  }

  void setPlaying(bool playing) {
    _fakePlayer.setPlayingState(playing);
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          if (playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {MediaAction.seek},
        processingState: AudioProcessingState.ready,
        playing: playing,
        updatePosition: const Duration(seconds: 48),
        queueIndex: tracks.isEmpty ? null : 0,
      ),
    );
  }

  void resetToDemoTracks({bool playing = false}) {
    tracks = List<Track>.of(_qaTracks);
    final items = tracks.map(toItem).toList();
    queue.add(items);
    mediaItem.add(items.first);
    setPlaying(playing);
  }

  void clearTracks() {
    tracks = <Track>[];
    queue.add(const <MediaItem>[]);
    mediaItem.add(null);
    setPlaying(false);
  }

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
  void setSleepTimer(Duration? d) =>
      sleepAt = d == null ? null : DateTime.now().add(d);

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
    tracks = List<Track>.of(list);
    if (shuffle != null) shuffleOn.value = shuffle;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _QaFakeRustCore extends WebRustCore {
  final Map<String, String> settingsStore = {'import_offered': '1'};

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async =>
      settingsStore[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    settingsStore[key] = value;
  }

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      source == 'soundcloud' && id == 'sc-qa-1';

  @override
  Future<List<Track>> crateApiCoreTrending() async => _qaTracks;

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => _qaTracks;

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => _qaTracks;

  @override
  Future<SongLyrics?> crateApiLibraryLyrics({
    required String title,
    required String artist,
    required double durationSec,
  }) async =>
      const SongLyrics(
        plain: 'Эмалированное судно\nОкошко, тумбочка, кровать\nЖить тяжело и неуютно',
        synced: [
          LyricLine(timeSec: 12.0, text: 'Эмалированное судно'),
          LyricLine(timeSec: 45.0, text: 'Окошко, тумбочка, кровать'),
          LyricLine(timeSec: 54.0, text: 'Жить тяжело и неуютно'),
        ],
        instrumental: false,
      );

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 1420, hours: 128.4, topArtist: 'Молчат Дома');
}

class _FakeUrlLauncherPlatform extends UrlLauncherPlatform
    with MockPlatformInterfaceMixin {
  _FakeUrlLauncherPlatform(this.launchedUrls);

  final List<String> launchedUrls;

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> supportsMode(PreferredLaunchMode mode) async => true;

  @override
  Future<bool> supportsCloseForMode(PreferredLaunchMode mode) async => false;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launchedUrls.add(url);
    return true;
  }

  @override
  Future<bool> launch(
    String url, {
    required bool useSafariVC,
    required bool useWebView,
    required bool enableJavaScript,
    required bool enableDomStorage,
    required bool universalLinksOnly,
    required Map<String, String> headers,
    String? webOnlyWindowName,
  }) async {
    launchedUrls.add(url);
    return true;
  }

  @override
  Future<void> closeWebView() async {}
}

class _FakePathProviderPlatform extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProviderPlatform(this.basePath);

  final String basePath;

  @override
  Future<String?> getTemporaryPath() async => basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;

  @override
  Future<String?> getLibraryPath() async => basePath;

  @override
  Future<String?> getApplicationDocumentsPath() async => basePath;

  @override
  Future<String?> getApplicationCachePath() async => basePath;

  @override
  Future<String?> getDownloadsPath() async => basePath;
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
  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  await load(
    'MaterialIcons',
    '$home/dev/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
  );
}

Future<void> _setSignedIn(WidgetTester tester, bool signedIn) async {
  await tester.runAsync(() async {
    await JsonCache.instance.clear();
    // Pre-initialize JsonCache._dir inside real async (tester.runAsync) so no widget
    // (such as AuthPage.initState -> authMethods) ever initializes _dir inside FakeAsync.
    await JsonCache.instance.read('__test_warmup__');
    if (!signedIn) {
      FlutterSecureStorage.setMockInitialValues(const <String, String>{});
      await Api.instance.restore();
      Api.instance.account.value = null;
      return;
    }
    FlutterSecureStorage.setMockInitialValues(<String, String>{
      'poly_session_v1': 'qa-session-token-v60',
      'poly_session_v1.user': jsonEncode(<String, dynamic>{
        'id': 86,
        'username': 'poly_qa_tester',
        'display_name': 'Poly QA Tester',
        'tester': true,
      }),
    });
    await Api.instance.restore();
    // Let unawaited background refreshMe() finish its JsonCache dir/file check + HTTP 400
    // inside real async so JsonCache._dir is never created inside FakeAsync.
    await Future<void>.delayed(const Duration(milliseconds: 35));
  });
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> _pumpSettleSafe(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 120));
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> _ensureVisibleSafe(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await _pumpSettleSafe(tester);
}

void _configureViewport(
  WidgetTester tester,
  Size logicalSize, {
  double dpr = 2.0,
  double textScale = 1.0,
}) {
  tester.view.devicePixelRatio = dpr;
  tester.view.physicalSize = Size(
    logicalSize.width * dpr,
    logicalSize.height * dpr,
  );
  tester.view.viewPadding = FakeViewPadding(top: 24 * dpr, bottom: 16 * dpr);
  tester.view.padding = FakeViewPadding(top: 24 * dpr, bottom: 16 * dpr);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
}

void _resetViewport(WidgetTester tester) {
  tester.view.resetPhysicalSize();
  tester.view.resetDevicePixelRatio();
  tester.view.resetViewPadding();
  tester.view.resetPadding();
  tester.platformDispatcher.clearTextScaleFactorTestValue();
}

Widget _buildTestApp({
  required Widget home,
  double textScale = 1.0,
}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    navigatorKey: appNavigatorKey,
    theme: polyTheme(),
    builder: (context, child) {
      final mq = MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      );
      return MediaQuery(
        data: mq,
        child: ClampedTextScale.app(child: child ?? const SizedBox.shrink()),
      );
    },
    home: home,
  );
}

Future<void> _withErrorCapture(
  String contextLabel,
  Future<void> Function() body,
) async {
  final captured = <FlutterErrorDetails>[];
  final prevOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    if (details.library == 'image resource service') return;
    captured.add(details);
  };
  try {
    await body();
  } finally {
    FlutterError.onError = prevOnError;
  }
  expect(
    captured,
    isEmpty,
    reason:
        'Expected zero FlutterError / RenderFlex overflow in [$contextLabel], '
        'got:\n${captured.map((e) => e.exceptionAsString()).join('\n---\n')}',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _QaFakeAudioHandler fakeAudio;
  late _QaFakeRustCore fakeRust;
  final launchedUrls = <String>[];

  final tempDirPath = Directory.systemTemp.path;

  setUpAll(() async {
    fakeRust = _QaFakeRustCore();
    RustLib.initMock(api: fakeRust);
    await _loadFonts();
    fakeAudio = _QaFakeAudioHandler();
    audio = fakeAudio;

    UrlLauncherPlatform.instance = _FakeUrlLauncherPlatform(launchedUrls);
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDirPath);

    PackageInfo.setMockInitialValues(
      appName: 'Poly Music',
      packageName: 'com.polyhrom.poly_music',
      version: '1.4.60',
      buildNumber: '86',
      buildSignature: '',
    );
  });

  setUp(() {
    launchedUrls.clear();
    UrlLauncherPlatform.instance = _FakeUrlLauncherPlatform(launchedUrls);
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDirPath);
    appLang.value = 'ru';
    themeAccent.value = 'violet';
    iconStyle.value = 'dark';
    iconColor.value = 'violet';
    startupReport = '';
    fakeAudio.resetToDemoTracks(playing: false);
    AodService.instance.config.value = const AodConfig();
    AodService.instance.cachedStats.value =
        const Stats(plays: 1420, hours: 128.4, topArtist: 'Молчат Дома');
    AodService.instance.activeLyrics.value = (
      const LyricsData(
        plain: 'Эмалированное судно\nОкошко, тумбочка, кровать\nЖить тяжело и неуютно',
        synced: [
          LyricLine(timeSec: 12.0, text: 'Эмалированное судно'),
          LyricLine(timeSec: 45.0, text: 'Окошко, тумбочка, кровать'),
          LyricLine(timeSec: 54.0, text: 'Жить тяжело и неуютно'),
        ],
        instrumental: false,
      ),
      0.0,
      0.0,
    );
    waveStreak.value = const WaveStreakState(streak: 14, best: 21);
  });

  tearDownAll(() {
    appLang.value = 'ru';
  });

  // ───────────────────────────────────────────────────────────────────────────
  // 1. FeedbackSettingsCard Responsive & RU/EN Suite
  // ───────────────────────────────────────────────────────────────────────────
  group('FeedbackSettingsCard responsive & i18n audit', () {
    const viewports = <(String, Size)>[
      ('narrow 320x640', Size(320, 640)),
      ('mobile 390x844', Size(390, 844)),
      ('tablet 680x900', Size(680, 900)),
    ];

    for (final (vpName, vpSize) in viewports) {
      for (final lang in const ['ru', 'en']) {
        for (final signedIn in const [false, true]) {
          testWidgets(
            'renders with zero overflow at $vpName [lang=$lang, signedIn=$signedIn]',
            (tester) async {
              addTearDown(() => _resetViewport(tester));
              _configureViewport(tester, vpSize);
              appLang.value = lang;
              await _setSignedIn(tester, signedIn);

              await _withErrorCapture(
                'FeedbackSettingsCard $vpName lang=$lang signedIn=$signedIn',
                () async {
                  await tester.pumpWidget(
                    _buildTestApp(
                      home: Scaffold(
                        body: ListView(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          children: const [FeedbackSettingsCard()],
                        ),
                      ),
                    ),
                  );
                  await _pumpSettleSafe(tester);

                  final expectedTitle = lang == 'en'
                      ? 'Found a bug or have an idea?'
                      : 'Нашли баг или есть идея?';
                  final expectedBug =
                      lang == 'en' ? 'Report a bug' : 'Сообщить о баге';
                  final expectedIdea =
                      lang == 'en' ? 'Suggest an idea' : 'Предложить идею';
                  final expectedTickets =
                      lang == 'en' ? 'My tickets' : 'Мои обращения';

                  expect(find.text(expectedTitle), findsOneWidget);
                  expect(find.text(expectedBug), findsOneWidget);
                  expect(find.text(expectedIdea), findsOneWidget);
                  if (signedIn) {
                    expect(find.text(expectedTickets), findsOneWidget);
                  } else {
                    expect(find.text(expectedTickets), findsNothing);
                  }

                  final cardRect = tester.getRect(find.byType(FeedbackSettingsCard));
                  expect(cardRect.width, greaterThan(0));
                  expect(cardRect.height, greaterThan(0));
                  expect(cardRect.left, greaterThanOrEqualTo(0));
                  expect(cardRect.right, lessThanOrEqualTo(vpSize.width + 0.5));
                },
              );
            },
          );
        }
      }
    }
  });

  // ───────────────────────────────────────────────────────────────────────────
  // 2. showFeedbackSheet Interactive Widget Suite
  // ───────────────────────────────────────────────────────────────────────────
  group('showFeedbackSheet flows & diagnostics', () {
    testWidgets(
      'unauthenticated sign-in gate hides TextField and pushes AuthPage on tap',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(390, 844));
        await _setSignedIn(tester, false);
        appLang.value = 'ru';

        await _withErrorCapture('showFeedbackSheet unauth gate', () async {
          await tester.pumpWidget(
            _buildTestApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: ElevatedButton(
                      onPressed: () => showFeedbackSheet(context),
                      child: const Text('Open Feedback'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Feedback'));
          await _pumpSettleSafe(tester);

          expect(find.text('Обратная связь'), findsOneWidget);
          expect(
            find.text('Войдите для отправки прямо из приложения'),
            findsOneWidget,
          );
          expect(find.text('Войти в аккаунт'), findsOneWidget);
          expect(find.byType(TextField), findsNothing);
          expect(find.text('Мои обращения'), findsNothing);

          await tester.tap(find.text('Войти в аккаунт'));
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)),
          );
          await _pumpSettleSafe(tester);

          expect(find.byType(AuthPage), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
        });
      },
    );

    testWidgets(
      'signed-in bug/idea PillSwitch updates hint, submit button, and <4 chars validation',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(390, 844));
        await _setSignedIn(tester, true);
        appLang.value = 'ru';

        await _withErrorCapture('showFeedbackSheet bug/idea switch', () async {
          await tester.pumpWidget(
            _buildTestApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: ElevatedButton(
                      onPressed: () =>
                          showFeedbackSheet(context, initialKind: 'bug'),
                      child: const Text('Open Feedback'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Feedback'));
          await _pumpSettleSafe(tester);

          // Signed-in PillSwitch shows Bug, Idea, and My tickets.
          expect(find.text('Баг'), findsOneWidget);
          expect(find.text('Идея'), findsOneWidget);
          expect(find.text('Мои обращения'), findsOneWidget);
          expect(find.byType(TextField), findsOneWidget);
          expect(find.text('Отправить баг-репорт'), findsOneWidget);
          expect(
            find.textContaining('Опишите, что пошло не так'),
            findsOneWidget,
          );

          // Validation gate for < 4 characters.
          await tester.enterText(find.byType(TextField), 'Ой');
          await tester.pump();
          await _ensureVisibleSafe(tester, find.text('Отправить баг-репорт'));
          await tester.tap(find.text('Отправить баг-репорт'));
          await _pumpSettleSafe(tester);
          expect(find.text('Введите хотя бы 4 символа'), findsOneWidget);

          // Switch to Idea tab and verify prompt & submit CTA switch cleanly.
          await tester.tap(find.text('Идея'));
          await _pumpSettleSafe(tester);

          expect(find.text('Отправить идею'), findsOneWidget);
          expect(
            find.textContaining('Расскажите, какую функцию или улучшение'),
            findsOneWidget,
          );

          // Switch language live to English and verify reactive labels.
          appLang.value = 'en';
          await _pumpSettleSafe(tester);
          expect(find.text('Feedback & Ideas'), findsOneWidget);
          expect(find.text('Submit idea'), findsOneWidget);
          expect(find.text('My tickets'), findsOneWidget);
        });
      },
    );

    testWidgets(
      'tech-data switch toggles expandable diagnostic preview & @Poly_Music_UPD_bot button works',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(390, 844));
        await _setSignedIn(tester, false);
        appLang.value = 'ru';

        await _withErrorCapture('showFeedbackSheet tech preview & TG bot', () async {
          await tester.pumpWidget(
            _buildTestApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: ElevatedButton(
                      onPressed: () => showFeedbackSheet(context),
                      child: const Text('Open Feedback'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Feedback'));
          await _pumpSettleSafe(tester);

          final switchTile = find.byType(PolySettingsSwitch);
          expect(switchTile, findsOneWidget);
          expect(tester.widget<PolySettingsSwitch>(switchTile).value, isTrue);
          expect(find.text('Показать, что будет отправлено'), findsOneWidget);

          // Expand tech preview box and verify version, track, and player diagnostics.
          await tester.tap(find.text('Показать, что будет отправлено'));
          await _pumpSettleSafe(tester);

          expect(find.text('Скрыть предпросмотр данных'), findsOneWidget);
          expect(find.textContaining('1.4.60+86'), findsOneWidget);
          expect(find.textContaining('390x844'), findsOneWidget);
          expect(find.textContaining('Молчат Дома'), findsOneWidget);
          expect(find.textContaining('state=paused/ready'), findsOneWidget);
          expect(find.textContaining('queue_load len=2'), findsOneWidget);

          // Toggle PolySettingsSwitch off -> preview toggle and box disappear.
          await tester.tap(switchTile);
          await _pumpSettleSafe(tester);
          expect(tester.widget<PolySettingsSwitch>(switchTile).value, isFalse);
          expect(find.text('Скрыть предпросмотр данных'), findsNothing);
          expect(find.text('Показать, что будет отправлено'), findsNothing);

          // Toggle PolySettingsSwitch back on.
          await tester.tap(switchTile);
          await _pumpSettleSafe(tester);
          expect(tester.widget<PolySettingsSwitch>(switchTile).value, isTrue);

          // Verify dedicated @Poly_Music_UPD_bot footer & button in RU and EN.
          final tgRuLabel = find.text('@Poly_Music_UPD_bot в Telegram');
          await _ensureVisibleSafe(tester, tgRuLabel);
          expect(tgRuLabel, findsOneWidget);
          final tgRuBtn = find.text('Открыть');
          expect(tgRuBtn, findsOneWidget);
          await tester.tap(tgRuBtn);
          await _pumpSettleSafe(tester);
          expect(launchedUrls, contains('https://t.me/Poly_Music_UPD_bot'));

          appLang.value = 'en';
          await _pumpSettleSafe(tester);
          final tgEnLabel = find.text('@Poly_Music_UPD_bot on Telegram');
          await _ensureVisibleSafe(tester, tgEnLabel);
          expect(tgEnLabel, findsOneWidget);
          final tgEnBtn = find.text('Open');
          expect(tgEnBtn, findsOneWidget);
          await tester.tap(tgEnBtn);
          await _pumpSettleSafe(tester);
          expect(launchedUrls.length, greaterThanOrEqualTo(2));
        });
      },
    );
  });

  // ───────────────────────────────────────────────────────────────────────────
  // 3. AodConfig Unit Tests, RU/EN Coverage & AodScreen / Preview @ 360x800
  // ───────────────────────────────────────────────────────────────────────────
  group('AOD config, localization & 360x800 rendering audit', () {
    test('AodConfig JSON round-trip, brightness clamping & unknown-id fallbacks', () {
      for (final mode in AodMode.values) {
        for (final variant in AodLogoVariant.values) {
          for (final tint in AodTint.values) {
            final original = AodConfig(
              mode: mode,
              logoVariant: variant,
              tint: tint,
              showClock: mode.index.isEven,
              showLyrics: variant.index.isOdd,
              showControls: tint.index.isEven,
              vinylCoverInTrack: mode == AodMode.track,
              brightness: 0.16,
              autoScreenOff: mode == AodMode.combo,
              autoChargingOnly: tint == AodTint.amber,
              statusBadge: 'Ночной вайб',
            );
            final encoded = jsonEncode(original.toJson());
            final decoded = AodConfig.fromJson(
              Map<String, dynamic>.from(jsonDecode(encoded) as Map),
            );
            expect(decoded.mode, mode);
            expect(decoded.logoVariant, variant);
            expect(decoded.tint, tint);
            expect(decoded.showClock, original.showClock);
            expect(decoded.showLyrics, original.showLyrics);
            expect(decoded.showControls, original.showControls);
            expect(decoded.vinylCoverInTrack, original.vinylCoverInTrack);
            expect(decoded.brightness, closeTo(0.16, 1e-6));
            expect(decoded.autoScreenOff, original.autoScreenOff);
            expect(decoded.autoChargingOnly, original.autoChargingOnly);
            expect(decoded.statusBadge, 'Ночной вайб');
          }
        }
      }

      // Clamping & unknown-value fallbacks.
      final fallback = AodConfig.fromJson(const <String, dynamic>{
        'mode': 'non_existent_mode',
        'logoVariant': 'non_existent_variant',
        'tint': 'non_existent_tint',
        'smartPixels': 'non_existent_sp',
        'brightness': 0.95,
        'statusBadge': '  В наушниках  ',
      });
      expect(fallback.mode, AodMode.dotMatrix);
      expect(fallback.logoVariant, AodLogoVariant.classic);
      expect(AodLogoVariant.fromId('neon'), AodLogoVariant.classic);
      expect(AodLogoVariant.fromId('vinyl'), AodLogoVariant.classic);
      expect(AodLogoVariant.fromId('icon'), AodLogoVariant.classic);
      expect(fallback.tint, AodTint.theme);
      expect(fallback.smartPixels, AodSmartPixels.balanced50);
      expect(fallback.brightness, closeTo(0.25, 1e-6));
      expect(fallback.statusBadge, 'В наушниках');

      final lowClamp = fallback.copyWith(brightness: 0.001);
      expect(lowClamp.brightness, closeTo(0.05, 1e-6));
    });

    test('AodService.currentLyricPair & RU/EN tr(...) coverage for AOD labels', () {
      const lines = [
        LyricLine(timeSec: 10.0, text: 'Первая строка'),
        LyricLine(timeSec: 20.0, text: 'Вторая строка'),
        LyricLine(timeSec: 30.0, text: 'Финальная строка'),
      ];
      expect(AodService.currentLyricPair(const [], 15.0), ('', ''));
      expect(AodService.currentLyricPair(lines, 2.0), ('', 'Первая строка'));
      expect(
        AodService.currentLyricPair(lines, 10.0),
        ('Первая строка', 'Вторая строка'),
      );
      expect(
        AodService.currentLyricPair(lines, 24.5),
        ('Вторая строка', 'Финальная строка'),
      );
      expect(
        AodService.currentLyricPair(lines, 42.0),
        ('Финальная строка', ''),
      );

      // Verify RU and EN translations are non-empty and translated for all AOD enums & keys.
      appLang.value = 'ru';
      final ruModes = [for (final m in AodMode.values) aodModeLabel(m)];
      final ruVariants = [for (final v in AodLogoVariant.values) aodLogoVariantLabel(v)];
      final ruTints = [for (final t in AodTint.values) aodTintLabel(t)];

      appLang.value = 'en';
      for (var i = 0; i < AodMode.values.length; i++) {
        final en = aodModeLabel(AodMode.values[i]);
        expect(en, isNotEmpty);
        expect(en, isNot(equals(ruModes[i])));
      }
      for (var i = 0; i < AodLogoVariant.values.length; i++) {
        final en = aodLogoVariantLabel(AodLogoVariant.values[i]);
        expect(en, isNotEmpty);
        expect(en, isNot(equals(ruVariants[i])));
      }
      for (var i = 0; i < AodTint.values.length; i++) {
        final en = aodTintLabel(AodTint.values[i]);
        expect(en, isNotEmpty);
        expect(en, isNot(equals(ruTints[i])));
      }
      for (final key in const [
        'Always-On экран (AOD)',
        'Запустить AOD',
        'Режим экрана',
        'Вариация логотипа Poly',
        'На своей волне',
        'Нажми Play для запуска',
        'Нажми на экран — выход',
        'Кнопки управления',
      ]) {
        final en = tr(key);
        expect(en, isNotEmpty);
        expect(en, isNot(equals(key)), reason: 'Missing EN translation for "$key"');
      }
    });

    testWidgets(
      'AodScreen & compact preview render all 4 modes at 360x800 (RU/EN, active & idle) with zero overflow',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(360, 800), textScale: 1.15);
        await _setSignedIn(tester, true);

        await _withErrorCapture('AodScreen + Preview 4 modes @ 360x800', () async {
          for (final lang in const ['ru', 'en']) {
            appLang.value = lang;
            for (final hasTrack in const [true, false]) {
              if (hasTrack) {
                fakeAudio.resetToDemoTracks(playing: true);
              } else {
                fakeAudio.clearTracks();
              }
              for (final mode in AodMode.values) {
                final vinylOptions = mode == AodMode.track
                    ? const [false, true]
                    : const [false];
                for (final vinylCover in vinylOptions) {
                  final cfg = AodConfig(
                    mode: mode,
                    logoVariant: AodLogoVariant.classic,
                    tint: AodTint.violet,
                    showClock: true,
                    showLyrics: true,
                    showControls: true,
                    vinylCoverInTrack: vinylCover,
                  );
                  AodService.instance.config.value = cfg;

                  // Full-screen true-black OLED AodScreen at 360x800.
                  await tester.pumpWidget(
                    _buildTestApp(home: const AodScreen(), textScale: 1.15),
                  );
                  await tester.pump();
                  await tester.pump(const Duration(milliseconds: 50));
                  expect(find.byType(AodScreen), findsOneWidget);
                  expect(find.byType(AodCanvasView), findsOneWidget);

                  // Compact Studio preview canvas at 360x800.
                  await tester.pumpWidget(
                    _buildTestApp(
                      home: Scaffold(
                        body: Center(
                          child: AodCanvasView(
                            config: cfg,
                            compactPreview: true,
                          ),
                        ),
                      ),
                      textScale: 1.15,
                    ),
                  );
                  await tester.pump();
                  await tester.pump(const Duration(milliseconds: 50));
                  expect(find.byType(AodCanvasView), findsOneWidget);
                }
              }
            }
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 9));
          await tester.pump(const Duration(milliseconds: 250));
        });
      },
    );

    testWidgets(
      'AodScreen, preview & AodStudioPage render all 3 logo styles at 360x800 with zero overflow',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(360, 800), textScale: 1.15);
        await _setSignedIn(tester, true);
        appLang.value = 'ru';

        await _withErrorCapture('AodScreen 3 logo styles + AodStudioPage @ 360x800', () async {
          for (final playing in const [false, true]) {
            fakeAudio.resetToDemoTracks(playing: playing);
            for (final mode in const [AodMode.logo]) {
              for (final variant in AodLogoVariant.values) {
                final cfg = AodConfig(
                  mode: mode,
                  logoVariant: variant,
                  tint: AodTint.values[variant.index % AodTint.values.length],
                  showClock: true,
                  showLyrics: true,
                  showControls: true,
                );
                AodService.instance.config.value = cfg;

                await tester.pumpWidget(
                  _buildTestApp(home: const AodScreen(), textScale: 1.15),
                );
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 50));
                expect(find.byType(PolyAodLogo), findsOneWidget);
              }
            }
          }

          // Also exercise AodStudioPage across all 4 modes at 360x800.
          for (final mode in AodMode.values) {
            AodService.instance.config.value = AodConfig(
              mode: mode,
              logoVariant: AodLogoVariant.prism,
            );
            await tester.pumpWidget(
              _buildTestApp(
                home: AodStudioPage(initialMode: mode),
                textScale: 1.15,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 200));
            expect(find.byType(AodStudioPage), findsOneWidget);
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 9));
          await tester.pump(const Duration(milliseconds: 250));
        });
      },
    );

    test(
      'dotMatrix, zoetropeVinyl & crDroid Smart Pixels exact JSON ids, math & RU/EN i18n',
      () {
        expect(AodMode.dotMatrix.id, 'dotMatrix');
        expect(AodMode.zoetropeVinyl.id, 'zoetropeVinyl');
        expect(AodMode.fromId('dotMatrix'), AodMode.dotMatrix);
        expect(AodMode.fromId('zoetropeVinyl'), AodMode.zoetropeVinyl);

        final dmJson = const AodConfig(
          mode: AodMode.dotMatrix,
          smartPixels: AodSmartPixels.max75,
          showClock: false,
        ).toJson();
        expect(dmJson['mode'], 'dotMatrix');
        expect(dmJson['smartPixels'], 'max75');
        expect(AodConfig.fromJson(dmJson).mode, AodMode.dotMatrix);
        expect(AodConfig.fromJson(dmJson).smartPixels, AodSmartPixels.max75);
        expect(AodConfig.fromJson(dmJson).showClock, isFalse);

        final zvJson = const AodConfig(
          mode: AodMode.zoetropeVinyl,
          tint: AodTint.emerald,
          smartPixels: AodSmartPixels.light25,
        ).toJson();
        expect(zvJson['mode'], 'zoetropeVinyl');
        expect(AodConfig.fromJson(zvJson).mode, AodMode.zoetropeVinyl);
        expect(AodConfig.fromJson(zvJson).tint, AodTint.emerald);
        expect(AodConfig.fromJson(zvJson).smartPixels, AodSmartPixels.light25);

        // Verify crDroid Smart Pixels 4-phase neighbor rotation across every pixel in a 2x2 block:
        // over phases 0..3, each pixel is masked off 0/4 (off), 1/4 (light25), 2/4 (balanced50), 3/4 (max75).
        for (var y = 0; y < 4; y++) {
          for (var x = 0; x < 4; x++) {
            int countOff(AodSmartPixels sp) => [
                  for (var ph = 0; ph < 4; ph++)
                    if (shouldMaskSmartPixel(sp, ph, x, y)) 1,
                ].length;
            expect(countOff(AodSmartPixels.off), 0);
            expect(countOff(AodSmartPixels.light25), 1);
            expect(countOff(AodSmartPixels.balanced50), 2);
            expect(countOff(AodSmartPixels.max75), 3);
          }
        }

        appLang.value = 'ru';
        expect(aodModeLabel(AodMode.dotMatrix), 'Глаз Poly');
        expect(aodModeLabel(AodMode.zoetropeVinyl), 'Пластинка');
        expect(tr('Умные пиксели'), 'Умные пиксели');

        appLang.value = 'en';
        expect(aodModeLabel(AodMode.dotMatrix), 'Poly Eye');
        expect(aodModeLabel(AodMode.zoetropeVinyl), 'Vinyl Disc');
        expect(tr('Умные пиксели'), 'Smart Pixels');
      },
    );

    testWidgets(
      'AodStudioPage selects minimalist mode cards, Smart Pixels chips, and renders transparent sticker preview',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(360, 800), textScale: 1.15);
        await _setSignedIn(tester, true);
        appLang.value = 'ru';
        fakeAudio.resetToDemoTracks(playing: true);

        await _withErrorCapture('AodStudioPage dotMatrix, zoetropeVinyl & Smart Pixels', () async {
          await tester.pumpWidget(
            _buildTestApp(
              home: const AodStudioPage(initialMode: AodMode.combo),
              textScale: 1.15,
            ),
          );
          await _pumpSettleSafe(tester);

          final dmCard = find.text('Глаз Poly');
          await _ensureVisibleSafe(tester, dmCard);
          await tester.tap(dmCard);
          await _pumpSettleSafe(tester);
          expect(AodService.instance.config.value.mode, AodMode.dotMatrix);

          expect(find.text('Пластинка'), findsNothing);
          expect(find.text('Профиль'), findsNothing);
          final plCard = find.text('Плеер');
          await _ensureVisibleSafe(tester, plCard);
          await tester.tap(plCard);
          await _pumpSettleSafe(tester);
          expect(AodService.instance.config.value.mode, AodMode.track);

          final sp75 = find.text('75%');
          await _ensureVisibleSafe(tester, sp75);
          await tester.tap(sp75);
          await _pumpSettleSafe(tester);
          expect(AodService.instance.config.value.smartPixels, AodSmartPixels.max75);

          // Switch to EN live and verify mode card labels update.
          appLang.value = 'en';
          await _pumpSettleSafe(tester);
          await tester.drag(find.byType(ListView).first, const Offset(0, 3000));
          await _pumpSettleSafe(tester);
          await _ensureVisibleSafe(tester, find.text('Poly Eye'));
          expect(find.text('Poly Eye'), findsWidgets);
          expect(find.text('Player'), findsWidgets);

          // Render transparentBg sticker preview for both redesigned presets.
          for (final preset in const [AodMode.dotMatrix, AodMode.zoetropeVinyl]) {
            await tester.pumpWidget(
              _buildTestApp(
                home: Scaffold(
                  body: Center(
                    child: AodCanvasView(
                      config: AodConfig(mode: preset, tint: AodTint.cyan),
                      compactPreview: true,
                      transparentBg: true,
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            expect(find.byType(AodCanvasView), findsOneWidget);
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 9));
          await tester.pump(const Duration(milliseconds: 250));
        });
      },
    );

    testWidgets(
      'AodScreen renders dotMatrix & zoetropeVinyl with Smart Pixels in playing and paused states and unmounts cleanly',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(360, 800), textScale: 1.15);
        await _setSignedIn(tester, true);

        await _withErrorCapture('AodScreen dotMatrix & zoetropeVinyl playing/paused', () async {
          for (final lang in const ['ru', 'en']) {
            appLang.value = lang;

            for (final isPlaying in const [true, false]) {
              fakeAudio.resetToDemoTracks(playing: isPlaying);
              AodService.instance.config.value = const AodConfig(
                mode: AodMode.dotMatrix,
                tint: AodTint.violet,
                smartPixels: AodSmartPixels.balanced50,
              );
              await tester.pumpWidget(_buildTestApp(home: const AodScreen(), textScale: 1.15));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 50));
              expect(find.byType(AodScreen), findsOneWidget);
              expect(find.byType(SmartPixelsOverlay), findsOneWidget);
              expect(find.textContaining('Судно (Борис Рыжий)'), findsOneWidget);
            }

            fakeAudio.resetToDemoTracks(playing: true);
            AodService.instance.config.value = const AodConfig(
              mode: AodMode.zoetropeVinyl,
              tint: AodTint.violet,
              smartPixels: AodSmartPixels.light25,
              showClock: true,
              showLyrics: true,
              showControls: true,
            );
            await tester.pumpWidget(_buildTestApp(home: const AodScreen(), textScale: 1.15));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            expect(find.textContaining('Судно (Борис Рыжий)'), findsOneWidget);

            fakeAudio.setPlaying(false);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            expect(find.byType(AodScreen), findsOneWidget);
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 9));
          await tester.pump(const Duration(milliseconds: 250));
        });
      },
    );

    testWidgets(
      'AodScreen exits on single tap, keeps transport interactive, Studio hides badge/widgets/PNG/display and keeps 3 logo styles',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(360, 800), textScale: 1.0);
        await _setSignedIn(tester, true);
        appLang.value = 'ru';
        fakeAudio.resetToDemoTracks(playing: true);

        await _withErrorCapture('AOD single-tap exit & streamlined Studio + Eye-Flame', () async {
          AodService.instance.config.value = const AodConfig(
            mode: AodMode.combo,
            logoVariant: AodLogoVariant.classic,
            smartPixels: AodSmartPixels.off,
            showControls: true,
          );
          await tester.pumpWidget(
            _buildTestApp(
              home: Builder(
                builder: (ctx) => Center(
                  child: FilledButton(
                    onPressed: () => AodService.instance.openAodScreen(ctx),
                    child: const Text('OPEN_AOD'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('OPEN_AOD'));
          await _pumpSettleSafe(tester);
          expect(find.byType(AodScreen), findsOneWidget);

          // Tapping pause inside AOD must NOT exit AodScreen.
          final pauseBtn = find.byIcon(Icons.pause_rounded);
          expect(pauseBtn, findsOneWidget);
          await tester.tap(pauseBtn);
          await tester.pump(const Duration(milliseconds: 120));
          expect(find.byType(AodScreen), findsOneWidget);

          // Single tap on empty AOD canvas area immediately exits AodScreen.
          await tester.tapAt(const Offset(180, 720));
          await _pumpSettleSafe(tester);
          expect(find.byType(AodScreen), findsNothing);

          // Check AodStudioPage keeps 3 logo variants & removes badge/widgets/PNG/display buttons.
          AodService.instance.config.value = const AodConfig(mode: AodMode.logo);
          await tester.pumpWidget(const SizedBox.shrink());
          await _pumpSettleSafe(tester);
          await tester.pumpWidget(_buildTestApp(home: const AodStudioPage(initialMode: AodMode.logo)));
          await _pumpSettleSafe(tester);

          expect(find.text('Эхо'), findsOneWidget);
          expect(find.text('Ритм'), findsOneWidget);
          expect(find.text('Тон'), findsOneWidget);
          expect(find.text('Контур'), findsNothing);
          expect(find.text('Диск'), findsNothing);
          expect(find.text('Иконка'), findsNothing);
          expect(find.text('Подпись-бейдж на AOD'), findsNothing);
          expect(find.text('Статус на карточке профиля'), findsNothing);
          expect(find.text('Виджет AOD (экран блокировки и стол)'), findsNothing);
          expect(find.text('Системный AOD, Виджет и Заставка'), findsNothing);
          expect(find.text('Сохранить PNG в Галерею'), findsNothing);
          expect(find.text('Настройки экрана'), findsNothing);

          // Verify Poly Eye-Flame icon & streak pill build cleanly.
          waveShowStreak.value = true;
          waveStreak.value = const WaveStreakState(streak: 14);
          await tester.pumpWidget(
            _buildTestApp(
              home: const Scaffold(
                body: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      StreakFireIcon(size: 24),
                      StreakFireIcon(size: 16, color: Colors.white),
                      WaveStreakBadge(compact: true),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byType(StreakFireIcon), findsNWidgets(3));
          expect(find.text('14'), findsOneWidget);
          waveShowStreak.value = false;
          waveStreak.value = const WaveStreakState();

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 9));
          await tester.pump(const Duration(milliseconds: 250));
        });
      },
    );

    testWidgets(
      'exports high-DPI preview PNGs when RENDER_AOD_PREVIEWS_DIR is set',
      (tester) async {
        final outDir = Platform.environment['RENDER_AOD_PREVIEWS_DIR'];
        if (outDir == null || outDir.trim().isEmpty) return;

        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(390, 844), dpr: 3.0, textScale: 1.0);
        appLang.value = 'ru';
        themeAccent.value = 'violet';
        waveStreak.value = const WaveStreakState(streak: 12);

        await tester.runAsync(() async {
          await Directory(outDir).create(recursive: true);
          FlutterSecureStorage.setMockInitialValues(<String, String>{
            'poly_session_v1': 'preview-token',
            'poly_session_v1.user': jsonEncode(<String, dynamic>{
              'id': 1,
              'username': 'polyhrom',
              'display_name': 'Polyhrom',
              'tester': true,
            }),
          });
          await Api.instance.restore();
        });

        // Synthesize a rich atmospheric album cover so vinyl & player modes show realistic art.
        final rec = ui.PictureRecorder();
        final c = Canvas(rec);
        const covRect = Rect.fromLTWH(0, 0, 512, 512);
        c.drawRect(
          covRect,
          Paint()
            ..shader = const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF1E1533), Color(0xFF5A2346), Color(0xFFB84463), Color(0xFF120E1E)],
              stops: [0.0, 0.42, 0.76, 1.0],
            ).createShader(covRect),
        );
        c.drawCircle(
          const Offset(360, 148),
          140,
          Paint()
            ..shader = RadialGradient(
              colors: [
                const Color(0xFFFFB2C4).withValues(alpha: 0.52),
                const Color(0xFFCBBEFF).withValues(alpha: 0.0),
              ],
            ).createShader(Rect.fromCircle(center: const Offset(360, 148), radius: 140)),
        );
        c.drawCircle(
          const Offset(164, 372),
          168,
          Paint()
            ..shader = RadialGradient(
              colors: [
                const Color(0xFF8B6CFF).withValues(alpha: 0.44),
                const Color(0xFF141318).withValues(alpha: 0.0),
              ],
            ).createShader(Rect.fromCircle(center: const Offset(164, 372), radius: 168)),
        );
        final coverPic = rec.endRecording();
        AodService.instance.cachedStats.value = const Stats(
          plays: 1840,
          hours: 68.0,
        );
        AodService.instance.activeLyrics.value = (
          const LyricsData(
            plain: "Everybody wanna be me 'til I pull up\nI'ma die slow, sweetie",
            synced: [
              LyricLine(timeSec: 40.0, text: "Everybody wanna be me 'til I pull up"),
              LyricLine(timeSec: 54.0, text: "I'ma die slow, sweetie, I ain't never had a meanin'"),
            ],
            provider: 'lrclib',
          ),
          0.0,
          0.0,
        );

        fakeAudio.tracks = const [
          Track(
            source: 'soundcloud',
            id: 'preview-1',
            title: 'lil kennedy',
            artist: 'Lil Peep',
            artwork: null,
            durationSec: 192,
            url: 'http://127.0.0.1:0/preview-1',
          ),
        ];
        fakeAudio.mediaItem.add(
          const MediaItem(
            id: 'soundcloud:preview-1',
            title: 'lil kennedy',
            artist: 'Lil Peep',
            duration: Duration(seconds: 192),
          ),
        );
        fakeAudio.setPlaying(true);
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await tester.pump();
        AodService.instance.setTestCoverImage(
          coverPic.toImageSync(512, 512),
          accent: const Color(0xFF8B6CFF),
        );

        Future<void> capturePhoneFrame(String fileName, Widget child) async {
          final capKey = GlobalKey();
          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: polyTheme(),
              home: Scaffold(
                backgroundColor: const Color(0xFF111015),
                body: Center(
                  child: RepaintBoundary(
                    key: capKey,
                    child: Container(
                      width: 360,
                      height: 760,
                      decoration: BoxDecoration(
                        color: Colors.black,
                        borderRadius: BorderRadius.circular(40),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.13),
                          width: 1.5,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: child,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 80));

          await tester.runAsync(() async {
            final boundary = capKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            final img = await boundary.toImage(pixelRatio: 2.5);
            final bd = await img.toByteData(format: ui.ImageByteFormat.png);
            img.dispose();
            await File('$outDir/$fileName').writeAsBytes(bd!.buffer.asUint8List(), flush: true);
          });
        }

        // 1..6: All 6 Minimalist AOD Screen Modes (pure #000000 inside sleek phone bezel)
        final modeShots = <(String, AodConfig)>[
          (
            'aod_01_glaz_poly.png',
            const AodConfig(mode: AodMode.dotMatrix, tint: AodTint.violet, smartPixels: AodSmartPixels.off),
          ),
          (
            'aod_02_pleer.png',
            const AodConfig(
              mode: AodMode.track,
              tint: AodTint.cover,
              smartPixels: AodSmartPixels.off,
              showClock: true,
              showLyrics: false,
              showControls: true,
            ),
          ),
          (
            'aod_03_znak_poly.png',
            const AodConfig(
              mode: AodMode.logo,
              logoVariant: AodLogoVariant.classic,
              tint: AodTint.violet,
              smartPixels: AodSmartPixels.off,
              showClock: true,
              showControls: false,
            ),
          ),
          (
            'aod_04_chasy_i_trek.png',
            const AodConfig(
              mode: AodMode.combo,
              tint: AodTint.violet,
              smartPixels: AodSmartPixels.off,
              showClock: true,
              showLyrics: false,
              showControls: false,
            ),
          ),
        ];

        for (final (file, cfg) in modeShots) {
          await capturePhoneFrame(
            file,
            ColoredBox(
              color: Colors.black,
              child: Center(child: AodCanvasView(config: cfg, interactiveControls: false)),
            ),
          );
        }

        // 7: crDroid Smart Pixels magnified macro showcase (25% / 50% / 75% + 30s neighbor shift)
        Widget buildMacroTile(String title, String sub, AodSmartPixels mode, int phase) {
          return Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFF14131A),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontFamily: 'Onest',
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  sub,
                  style: TextStyle(
                    fontFamily: 'Onest',
                    fontSize: 10.5,
                    color: Colors.white.withValues(alpha: 0.48),
                  ),
                ),
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox(
                    height: 82,
                    width: double.infinity,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Container(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              colors: [Color(0xFFCBBEFF), Color(0xFF8B6CFF)],
                            ),
                          ),
                          alignment: Alignment.center,
                          child: const Text(
                            '23:15',
                            style: TextStyle(
                              fontFamily: 'Onest',
                              fontSize: 32,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        SmartPixelsOverlay(
                          mode: mode,
                          phaseStep: phase,
                          pixelScaleOverride: 4.0, // 4x zoom so pixel checkerboard is visible in screenshot
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        await capturePhoneFrame(
          'aod_05_smart_pixels.png',
          ColoredBox(
            color: const Color(0xFF0B0A0F),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 28, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Умные пиксели',
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontSize: 19,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Макро-увеличение 4× · фаза соседних пикселей меняется каждые 30 сек',
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontSize: 11.5,
                      color: Colors.white.withValues(alpha: 0.52),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Expanded(
                    child: GridView.count(
                      crossAxisCount: 2,
                      mainAxisSpacing: 10,
                      crossAxisSpacing: 10,
                      childAspectRatio: 0.80,
                      physics: const NeverScrollableScrollPhysics(),
                      children: [
                        buildMacroTile('25% выкл', '1 из 4 субпикселей спит', AodSmartPixels.light25, 0),
                        buildMacroTile('50% (по умолч.)', 'Шахматка 1×1', AodSmartPixels.balanced50, 0),
                        buildMacroTile('50% · через 30с', 'Сдвиг на соседние пиксели', AodSmartPixels.balanced50, 1),
                        buildMacroTile('75% выкл', 'Ультра-экономия OLED', AodSmartPixels.max75, 0),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        // 6: Updated AodStudioPage in Settings
        AodService.instance.config.value = const AodConfig(
          mode: AodMode.dotMatrix,
          tint: AodTint.violet,
          smartPixels: AodSmartPixels.balanced50,
        );
        await capturePhoneFrame('aod_06_studio_settings.png', const AodStudioPage());

        // 7: New Poly Eye-Flame streak icon macro + real-world pill & dark setting row
        waveShowStreak.value = true;
        waveStreak.value = const WaveStreakState(streak: 12);
        await capturePhoneFrame(
          'aod_07_eye_flame.png',
          ColoredBox(
            color: const Color(0xFF0E0D14),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(22, 34, 22, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Огонёк с глазом Poly',
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Крупный вид и реальный масштаб рядом с «Моей волной»',
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.56),
                    ),
                  ),
                  const SizedBox(height: 28),
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(24),
                      decoration: BoxDecoration(
                        color: const Color(0xFF171521),
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const StreakFireIcon(size: 88),
                          const SizedBox(width: 24),
                          StreakFireIcon(size: 56, color: Colors.white.withValues(alpha: 0.72)),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 28),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                    decoration: BoxDecoration(
                      color: const Color(0xFF171521),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Моя волна',
                          style: TextStyle(
                            fontFamily: 'Onest',
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                        WaveStreakBadge(compact: true),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                    decoration: BoxDecoration(
                      color: const Color(0xFF171521),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: const Row(
                      children: [
                        StreakFireIcon(size: 20),
                        SizedBox(width: 12),
                        Text(
                          'Огонёк треков подряд',
                          style: TextStyle(
                            fontFamily: 'Onest',
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        waveShowStreak.value = false;
        waveStreak.value = const WaveStreakState(streak: 12);

        AodService.instance.setTestCoverImage(null);
        coverPic.dispose();
        fakeAudio.resetToDemoTracks(playing: false);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 9));
        await tester.pump(const Duration(milliseconds: 250));
      },
    );
  });

  // ───────────────────────────────────────────────────────────────────────────
  // 5. Feedback Ticket Inline Reply (#24-B) — Mobile dark & Desktop light
  // ───────────────────────────────────────────────────────────────────────────
  group('Feedback ticket inline reply (#24-B)', () {
    tearDown(() {
      Api.resetHttpClient();
    });

    testWidgets(
      'mobile Flow Matrix dark: validates <2 chars, sends POST /api/feedback/{id}/reply, and refreshes thread',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(390, 844));
        await _setSignedIn(tester, true);
        appLang.value = 'ru';

        final postedReplies = <(String path, String text)>[];
        final messages = <Map<String, dynamic>>[
          {
            'id': 1,
            'sender': 'user',
            'body': 'Можно добавить ответы в обращениях?',
            'created_at': 1760000000,
          },
          {
            'id': 2,
            'sender': 'admin',
            'body': 'Отличная идея, добавим в ближайшем патче!',
            'created_at': 1760000500,
          },
        ];

        Api.setHttpClientForTest(
          MockClient((req) async {
            if (req.method == 'GET' && req.url.path == '/api/feedback/my') {
              return http.Response(
                jsonEncode({
                  'tickets': [
                    {
                      'id': 24,
                      'kind': 'idea',
                      'status': 'open',
                      'text': 'Можно добавить ответы в обращениях?',
                      'created_at': 1760000000,
                      'updated_at': 1760000600,
                      'messages': List<Map<String, dynamic>>.from(messages),
                    },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            if (req.method == 'POST' && req.url.path == '/api/feedback/24/reply') {
              final body = jsonDecode(req.body) as Map<String, dynamic>;
              final replyText = (body['text'] as String?) ?? '';
              postedReplies.add((req.url.path, replyText));
              messages.add({
                'id': 3,
                'sender': 'user',
                'body': replyText,
                'created_at': 1760000900,
              });
              return http.Response(
                jsonEncode({'ok': true, 'ticket_id': 24, 'message_id': 3}),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response(jsonEncode({'ok': true}), 200);
          }),
        );

        await _withErrorCapture('ticket inline reply mobile dark', () async {
          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData.dark(useMaterial3: true).copyWith(
                scaffoldBackgroundColor: const Color(0xFF000000),
              ),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: ElevatedButton(
                      onPressed: () => showFeedbackSheet(
                        ctx,
                        initialKind: 'my',
                        initialTicketId: 24,
                      ),
                      child: const Text('Open Tickets'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Tickets'));
          await _pumpSettleSafe(tester);

          expect(find.text('#24'), findsOneWidget);
          expect(
            find.text('Отличная идея, добавим в ближайшем патче!'),
            findsOneWidget,
          );

          final replyField = find.descendant(
            of: find.byKey(const ValueKey('ticket_reply_24')),
            matching: find.byType(TextField),
          );
          expect(replyField, findsOneWidget);

          // < 2 chars shows validation error and makes no POST call
          await tester.enterText(replyField, '!');
          await tester.pump();
          await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
          await tester.pump();
          expect(find.text('Введите хотя бы 2 символа'), findsOneWidget);
          expect(postedReplies, isEmpty);

          // Valid reply posts to /api/feedback/24/reply and refreshes thread
          await tester.enterText(replyField, 'Спасибо, очень жду!');
          await tester.pump();
          await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
          await _pumpSettleSafe(tester);

          expect(postedReplies, [('/api/feedback/24/reply', 'Спасибо, очень жду!')]);
          expect(find.text('Спасибо, очень жду!'), findsOneWidget);
          expect(
            tester.widget<TextField>(replyField).controller?.text,
            isEmpty,
          );
        });
      },
    );

    testWidgets(
      'desktop Flow Paper light: preserves draft and shows error when reply API fails',
      (tester) async {
        addTearDown(() => _resetViewport(tester));
        _configureViewport(tester, const Size(1280, 800), dpr: 1.0);
        await _setSignedIn(tester, true);
        appLang.value = 'en';

        Api.setHttpClientForTest(
          MockClient((req) async {
            if (req.method == 'GET' && req.url.path == '/api/feedback/my') {
              return http.Response(
                jsonEncode({
                  'tickets': [
                    {
                      'id': 31,
                      'kind': 'bug',
                      'status': 'closed',
                      'text': 'Audio stutter on resume',
                      'created_at': 1760000000,
                      'updated_at': 1760000600,
                      'messages': [
                        {
                          'id': 10,
                          'sender': 'user',
                          'body': 'Audio stutter on resume',
                          'created_at': 1760000000,
                        },
                        {
                          'id': 11,
                          'sender': 'admin',
                          'body': 'Fixed in 1.5.53, please check!',
                          'created_at': 1760000500,
                        },
                      ],
                    },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            if (req.method == 'POST' && req.url.path == '/api/feedback/31/reply') {
              return http.Response(
                jsonEncode({'error': 'too_many_requests'}),
                429,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response(jsonEncode({'ok': true}), 200);
          }),
        );

        await _withErrorCapture('ticket inline reply desktop light error', () async {
          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData.light(useMaterial3: true).copyWith(
                scaffoldBackgroundColor: const Color(0xFFF4F3EE),
              ),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: ElevatedButton(
                      onPressed: () => showDesktopFeedbackDialog(
                        ctx,
                        initialKind: 'my',
                        initialTicketId: 31,
                      ),
                      child: const Text('Open Desktop Tickets'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Desktop Tickets'));
          await _pumpSettleSafe(tester);

          expect(find.byType(Dialog), findsOneWidget);
          expect(find.text('Fixed in 1.5.53, please check!'), findsOneWidget);

          final replyField = find.descendant(
            of: find.byKey(const ValueKey('ticket_reply_31')),
            matching: find.byType(TextField),
          );
          await tester.enterText(replyField, 'Still happens on Bluetooth');
          await tester.pump();
          await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
          await _pumpSettleSafe(tester);

          // Draft is preserved and inline error shown
          expect(
            tester.widget<TextField>(replyField).controller?.text,
            'Still happens on Bluetooth',
          );
          expect(
            find.textContaining('Too many'),
            findsOneWidget,
          );
        });
      },
    );
  });
}
