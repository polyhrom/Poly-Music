import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/auth_page.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/win_just_audio.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart';

class _FakeLinuxCore extends WebRustCore {
  final Map<String, String> settings = {};
  List<String> audioDevices = const ['pipewire', 'pulse', 'default'];
  String? lastSetDevice;

  static const Track _sampleTrack = Track(
    source: 'soundcloud',
    id: 'linux-smoke-1',
    title: 'Debian Pulse',
    artist: 'Poly Synth',
    artwork: null,
    durationSec: 210.0,
    url: 'http://127.0.0.1:0/linux-smoke-1',
  );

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
  Future<List<Track>> crateApiLibraryFavorites() async => const [_sampleTrack];

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async => const [];

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      source == _sampleTrack.source && id == _sampleTrack.id;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [
        PlaylistInfo(
          id: 'pl_linux_1',
          name: 'PipeWire Mix',
          tracks: [_sampleTrack],
        ),
      ];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => const [_sampleTrack];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 5, hours: 0.7);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Poly Synth', 5)];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];

  @override
  Future<List<String>> crateApiWinAudioWinAudioListDevices() async =>
      audioDevices;

  @override
  Future<void> crateApiWinAudioWinAudioSetDevice({String? name}) async {
    lastSetDevice = name;
  }
}

class _FakePlayerView implements PolyPlayerView {
  bool mockPlaying = false;
  final _playingCtrl = StreamController<bool>.broadcast();

  @override
  bool get playing => mockPlaying;

  @override
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Duration get position => Duration.zero;

  @override
  Stream<Duration> get positionStream => const Stream.empty();

  @override
  Duration? get duration => const Duration(seconds: 180);

  @override
  Stream<Duration?> get durationStream => const Stream.empty();

  @override
  int? get currentIndex => 0;

  @override
  Stream<int?> get currentIndexStream => const Stream.empty();

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  Stream<LoopMode> get loopModeStream => const Stream.empty();

  @override
  double get speed => 1.0;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  bool get hasNext => true;

  @override
  bool get hasPrevious => true;

  Future<void> dispose() => _playingCtrl.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingMediaAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  final _player = _FakePlayerView();
  final List<String> actions = [];

  @override
  PolyPlayerView get player => _player;

  @override
  Future<void> play() async {
    _player.mockPlaying = true;
    actions.add('play');
  }

  @override
  Future<void> pause() async {
    _player.mockPlaying = false;
    actions.add('pause');
  }

  @override
  Future<void> skipToNext() async {
    actions.add('next');
  }

  @override
  Future<void> skipToPrevious() async {
    actions.add('previous');
  }

  @override
  Future<void> stop() async {
    _player.mockPlaying = false;
    actions.add('stop');
  }

  Future<void> dispose() => _player.dispose();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingLinuxAudioBridge implements WinAudioBridge {
  final List<String> loadedPaths = [];

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) async {
    loadedPaths.add(urlOrPath);
    return 180.0;
  }

  @override
  Future<void> play(int deck) async {}

  @override
  Future<void> pause(int deck) async {}

  @override
  Future<void> stop(int deck) async {}

  @override
  Future<void> seek(int deck, double positionSec) async {}

  @override
  Future<void> setVolume(int deck, double volume) async {}

  @override
  Future<void> setSpeed(int deck, double speed) async {}

  @override
  Future<void> setEq(
    int deck,
    double bassDb,
    double midDb,
    double trebleDb,
  ) async {}

  @override
  Future<WinAudioDeckSnapshot> poll(int deck) async =>
      const WinAudioDeckSnapshot(
        playing: false,
        completed: false,
        loading: false,
        positionSec: 0.0,
        durationSec: 180.0,
      );
}

void main() {
  late _FakeLinuxCore fakeCore;

  setUpAll(() {
    fakeCore = _FakeLinuxCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    fakeCore.audioDevices = const ['pipewire', 'pulse', 'default'];
    fakeCore.lastSetDevice = null;
  });

  tearDown(() async {
    Api.instance.account.value = null;
    desktopUiZoom.value = 1.0;
    await WinPlatformService.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
  });

  List<MethodCall> installChannelSpy() {
    final calls = <MethodCall>[];
    const channel = MethodChannel('poly/windows');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getWindowState') {
        return <String, Object>{
          'maximized': false,
          'minimized': false,
          'focused': true,
        };
      }
      if (call.method == 'isWindowMaximized') {
        return false;
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
    return calls;
  }

  group('Linux desktop UI & platform integration', () {
    testWidgets(
      'DesktopShell renders custom frameless chrome & titlebar on Linux without overflow or errors',
      (tester) async {
        final calls = installChannelSpy();
        Api.instance.account.value = Account({
          'id': 7,
          'username': 'tux_user',
          'display_name': 'Tux User',
        });

        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final errors = <FlutterErrorDetails>[];
        var errorMessages = const <String>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = errors.add;
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: const DesktopShell(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          expect(find.byType(DesktopShell), findsOneWidget);
          expect(find.text('Poly Music'), findsOneWidget);
          expect(find.byTooltip('Свернуть окно'), findsOneWidget);
          expect(find.byTooltip('На весь экран'), findsOneWidget);
          expect(find.byTooltip('Закрыть'), findsOneWidget);

          await tester.tap(find.byTooltip('Свернуть окно'));
          await tester.tap(find.byTooltip('На весь экран'));
          await tester.tap(find.byTooltip('Закрыть'));
          await tester.pump();

          expect(
            calls.map((c) => c.method),
            containsAllInOrder([
              'minimizeWindow',
              'toggleMaximizeWindow',
              'closeWindow',
            ]),
          );

          await tester.dragFrom(const Offset(300, 12), const Offset(40, 12));
          await tester.dragFrom(const Offset(2, 400), const Offset(30, 0));
          await tester.dragFrom(const Offset(1278, 818), const Offset(-30, -30));
          await tester.pump(const Duration(milliseconds: 500));

          expect(calls.any((c) => c.method == 'startWindowDrag'), isTrue);
          final resizeArgs = calls
              .where((c) => c.method == 'startWindowResize')
              .map((c) => c.arguments)
              .toList();
          expect(resizeArgs, containsAll([{'ht': 10}, {'ht': 17}]));

          errorMessages = errors.map((e) => e.exceptionAsString()).toList();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 500));
        } finally {
          debugDefaultTargetPlatformOverride = null;
          FlutterError.onError = prevOnError;
        }
        expect(errorMessages, isEmpty);
      },
    );

    for (final (platform, name) in [
      (TargetPlatform.macOS, 'macOS'),
      (TargetPlatform.windows, 'Windows'),
      (TargetPlatform.linux, 'Linux'),
    ]) {
      testWidgets('DesktopSettingsView shows $name client info', (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final nav = DesktopNavController()..settingsTab = 4;
        addTearDown(nav.dispose);

        debugDefaultTargetPlatformOverride = platform;
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(body: DesktopSettingsView(nav: nav)),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('Настольный клиент для $name'), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    testWidgets(
      'DesktopSettingsView renders ALSA/PipeWire device picker, Linux client info, and keybinds dialog with quitApp',
      (tester) async {
        final calls = installChannelSpy();

        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final nav = DesktopNavController();
        addTearDown(nav.dispose);

        final errors = <FlutterErrorDetails>[];
        var errorMessages = const <String>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = errors.add;
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(
                body: DesktopSettingsView(nav: nav),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          // Interface tab: Горячие клавиши opens dialog with Выйти из приложения -> quitApp.
          final hotkeysRow = find.text('Горячие клавиши');
          expect(hotkeysRow, findsOneWidget);
          await tester.ensureVisible(hotkeysRow);
          await tester.pump();
          await tester.tap(hotkeysRow);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(find.text('Выйти из приложения'), findsOneWidget);
          await tester.tap(find.text('Выйти из приложения'));
          await tester.pump();
          expect(calls.any((c) => c.method == 'quitApp'), isTrue);

          // Playback tab: Устройство вывода (ALSA / PipeWire), not WASAPI.
          final playbackTab = find.text('Звук');
          await tester.ensureVisible(playbackTab);
          await tester.pump();
          await tester.tap(playbackTab);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          final outputRow = find.text('Устройство вывода (ALSA / PipeWire)');
          expect(outputRow, findsOneWidget);
          expect(find.text('Устройство вывода (WASAPI)'), findsNothing);

          // Storage & About tab: Настольный клиент для Linux.
          final storageTab = find.text('Данные и система');
          await tester.ensureVisible(storageTab);
          await tester.pump();
          await tester.tap(storageTab);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          final aboutText = find.text('Настольный клиент для Linux');
          await tester.ensureVisible(aboutText);
          expect(aboutText, findsOneWidget);
          expect(find.text('Настольный клиент для Windows'), findsNothing);

          errorMessages = errors.map((e) => e.exceptionAsString()).toList();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        } finally {
          debugDefaultTargetPlatformOverride = null;
          FlutterError.onError = prevOnError;
        }
        expect(errorMessages, isEmpty);
      },
    );

    testWidgets(
      'AuthPage renders Войти по QR с телефона on Linux without overflow or errors',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final errors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = errors.add;
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: const AuthPage(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.text('Войти по QR с телефона'), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
        } finally {
          debugDefaultTargetPlatformOverride = null;
          FlutterError.onError = prevOnError;
        }

        expect(
          errors,
          isEmpty,
          reason: errors.map((e) => e.exceptionAsString()).join('\n'),
        );
      },
    );

    test(
      'WinPlatformService initializes on Linux and dispatches tray, window state, media actions, and polymusic:// deep links',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final calls = installChannelSpy();

        final handler = _RecordingMediaAudioHandler();
        addTearDown(handler.dispose);
        audio = handler;

        final svc = WinPlatformService.instance;
        await svc.init();

        expect(
          calls.map((c) => c.method),
          containsAll([
            'initTray',
            'setCloseToTray',
            'registerHotkeys',
            'getWindowState',
          ]),
        );

        // 1. onHiddenToTray
        await svc.debugHandleMethodCall(const MethodCall('onHiddenToTray'));
        expect(svc.hiddenToTray.value, isTrue);
        expect(svc.windowFocused.value, isFalse);
        expect(svc.isWindowVisible, isFalse);
        expect(svc.isWindowForeground, isFalse);

        // 2. onTrayShow
        await svc.debugHandleMethodCall(const MethodCall('onTrayShow'));
        expect(svc.hiddenToTray.value, isFalse);
        expect(svc.windowMinimized.value, isFalse);
        expect(svc.windowFocused.value, isTrue);
        expect(svc.isWindowVisible, isTrue);
        expect(svc.isWindowForeground, isTrue);

        // 3. onWindowStateChanged
        await svc.debugHandleMethodCall(
          const MethodCall('onWindowStateChanged', {
            'maximized': true,
            'minimized': false,
            'focused': false,
          }),
        );
        expect(svc.windowMaximized.value, isTrue);
        expect(svc.windowMinimized.value, isFalse);
        expect(svc.windowFocused.value, isFalse);
        expect(svc.isWindowForeground, isFalse);

        // 4. onMediaAction
        await svc.debugHandleMethodCall(
          const MethodCall('onMediaAction', 'playPause'),
        );
        await svc.debugHandleMethodCall(
          const MethodCall('onMediaAction', 'playPause'),
        );
        await svc.debugHandleMethodCall(
          const MethodCall('onMediaAction', 'next'),
        );
        await svc.debugHandleMethodCall(
          const MethodCall('onMediaAction', 'previous'),
        );
        await svc.debugHandleMethodCall(
          const MethodCall('onMediaAction', 'stop'),
        );
        expect(
          handler.actions,
          ['play', 'pause', 'next', 'previous', 'stop'],
        );

        // 5. onDeepLink (polymusic://...)
        final receivedLinks = <WinDeepLink>[];
        svc.onDeepLink = receivedLinks.add;

        final encodedTrackId = base64Url
            .encode(utf8.encode('https://soundcloud.com/artist/track'))
            .replaceAll('=', '');
        await svc.debugHandleMethodCall(
          MethodCall(
            'onDeepLink',
            'polymusic://t/soundcloud/$encodedTrackId?t=Midnight%20Signal&a=Poly%20Synth',
          ),
        );
        await svc.debugHandleMethodCall(
          const MethodCall('onDeepLink', 'polymusic://s/abc42'),
        );

        expect(receivedLinks, hasLength(2));
        expect(receivedLinks[0].kind, WinDeepLinkKind.track);
        expect(receivedLinks[0].source, 'soundcloud');
        expect(receivedLinks[0].id, 'https://soundcloud.com/artist/track');
        expect(receivedLinks[0].title, 'Midnight Signal');
        expect(receivedLinks[0].artist, 'Poly Synth');
        expect(receivedLinks[1].kind, WinDeepLinkKind.shortTrack);
        expect(receivedLinks[1].code, 'abc42');
      },
    );

    test(
      'WindowsRustJustAudioPlatform preserves POSIX file:// paths on Linux',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final prevPlatform = JustAudioPlatform.instance;
        addTearDown(() => JustAudioPlatform.instance = prevPlatform);

        final bridge = _RecordingLinuxAudioBridge();
        registerWindowsJustAudio(bridge: bridge);
        final platform =
            JustAudioPlatform.instance as WindowsRustJustAudioPlatform;
        final player = await platform.init(InitRequest(id: 'linux-player-0'));

        await player.load(
          LoadRequest(
            audioSourceMessage: ProgressiveAudioSourceMessage(
              id: 'src-linux',
              uri: 'file:///home/alice/My%20Music/track.flac',
            ),
          ),
        );
        expect(bridge.loadedPaths, ['/home/alice/My Music/track.flac']);
        await platform.disposePlayer(DisposePlayerRequest(id: 'linux-player-0'));
      },
    );

    test(
      'Linux hicolor SVG, multi-size PNG icons, and crisp in-app poly_app_icon exist',
      () {
        final root = Directory.current.path.endsWith('flutter_app')
            ? Directory.current.path
            : '${Directory.current.path}/flutter_app';
        final assetPng = File('$root/assets/icons/poly_app_icon.png');
        expect(assetPng.existsSync(), isTrue);
        expect(assetPng.lengthSync(), greaterThan(1000));

        final svg = File(
          '$root/linux_packaging/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg',
        );
        expect(svg.existsSync(), isTrue);
        expect(svg.readAsStringSync(), contains('<svg'));

        for (final sz in const [
          '16x16',
          '24x24',
          '32x32',
          '48x48',
          '64x64',
          '128x128',
          '256x256',
          '512x512',
        ]) {
          final png = File(
            '$root/linux_packaging/icons/hicolor/$sz/apps/com.polyhrom.poly_music.png',
          );
          expect(png.existsSync(), isTrue, reason: 'Missing $sz icon');
          expect(png.lengthSync(), greaterThan(0), reason: 'Empty $sz icon');
        }
      },
    );

    test(
      'Linux runner uses Skia OpenGL + dedicated UI thread policy and AppImage packer caches runtime-file',
      () {
        final root = Directory.current.path.endsWith('flutter_app')
            ? Directory.current.path
            : '${Directory.current.path}/flutter_app';
        final runner = File('$root/linux/runner/my_application.cc')
            .readAsStringSync();
        expect(runner, contains('fl_dart_project_set_enable_impeller(project, FALSE)'));
        expect(
          runner,
          contains('FL_UI_THREAD_POLICY_RUN_ON_SEPARATE_THREAD'),
        );

        final appImageScript = File('$root/tool/pack-linux-appimage.sh')
            .readAsStringSync();
        expect(appImageScript, contains('--runtime-file'));
        expect(appImageScript, contains('--appimage-offset'));
      },
    );
  });
}
