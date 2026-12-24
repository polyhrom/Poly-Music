import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart' as platform;
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/win_just_audio.dart'
    show WindowsRustJustAudioPlatform, WinAudioBridge, WinAudioDeckSnapshot, registerWindowsJustAudio;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart' show RustLib;
import 'package:poly_music/web_core.dart' show WebRustCore;

class _RecordingAudioPlatform extends WindowsRustJustAudioPlatform {
  _RecordingAudioPlatform() : super(dryRun: true);

  final requests = <platform.InitRequest>[];

  @override
  Future<platform.AudioPlayerPlatform> init(platform.InitRequest request) {
    requests.add(request);
    return super.init(request);
  }
}

class _RealLoopbackHttpOverrides extends HttpOverrides {}

class _FakeErrCore extends WebRustCore {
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
}

class _ErrorInjectingBridge implements WinAudioBridge {
  int loadCalls = 0;
  int pauseCalls = 0;
  bool failAllLoadsAfterFirst = false;
  String? failLoadError;
  String? nextPollError;
  final List<bool> _playing = [false, false];

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) async {
    loadCalls++;
    if (failLoadError != null) {
      throw StateError(failLoadError!);
    }
    if (failAllLoadsAfterFirst && urlOrPath.contains('vid_0')) {
      throw StateError('Source error');
    }
    _playing[deck] = false;
    return 180.0;
  }

  @override
  Future<void> play(int deck) async {
    _playing[deck] = true;
  }

  @override
  Future<void> pause(int deck) async {
    pauseCalls++;
    _playing[deck] = false;
  }

  @override
  Future<void> stop(int deck) async {
    _playing[deck] = false;
  }

  @override
  Future<void> seek(int deck, double positionSec) async {}

  @override
  Future<void> setVolume(int deck, double volume) async {}

  @override
  Future<void> setSpeed(int deck, double speed) async {}

  @override
  Future<void> setEq(int deck, double bassDb, double midDb, double trebleDb) async {}

  @override
  Future<WinAudioDeckSnapshot> poll(int deck) async {
    final err = nextPollError;
    nextPollError = null;
    if (err != null) {
      _playing[deck] = false;
    }
    return WinAudioDeckSnapshot(
      playing: _playing[deck],
      completed: false,
      loading: false,
      positionSec: 1.0,
      durationSec: 180.0,
      error: err,
    );
  }
}

Track _t(int n) => Track(
      source: 'youtube',
      id: 'vid_$n',
      title: 'Track $n',
      artist: 'Artist $n',
      artwork: null,
      durationSec: 180.0,
      url: 'http://127.0.0.1:45123/t/youtube/vid_$n',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlaybackErrorCoordinator benign error filtering', () {
    test('ignores cancellation, interruption, and teardown errors', () {
      final benignErrors = <Object>[
        PlayerInterruptedException('Loading interrupted'),
        PlayerException(0, 'Connection aborted', 0),
        PlatformException(code: 'abort', message: 'Loading interrupted'),
        Exception('Loading interrupted by user'),
        Exception('Connection aborted before headers'),
        Exception('Request cancelled'),
        Exception('Playback aborted'),
        Exception('Stream interrupted'),
        Exception('AudioPlayer already disposed'),
      ];
      for (final err in benignErrors) {
        expect(
          PlaybackErrorCoordinator.isBenignPlaybackError(err),
          isTrue,
          reason: 'Expected benign error for: $err',
        );
        expect(
          PolyAudioHandler.isBenignPlaybackError(err),
          isTrue,
        );
      }
    });

    test('treats genuine upstream/codec failures as non-benign', () {
      final genuineErrors = <Object>[
        PlayerException(404, 'HTTP 502 Bad Gateway', 0),
        PlayerException(2004, 'Source error', 1),
        Exception('UnrecognizedInputFormatException'),
        Exception('SocketTimeoutException while reading stream'),
      ];
      for (final err in genuineErrors) {
        expect(
          PlaybackErrorCoordinator.isBenignPlaybackError(err),
          isFalse,
          reason: 'Expected genuine error for: $err',
        );
      }
    });
  });

  group('PlaybackErrorCoordinator decision policy', () {
    test('ignores errors during queue load, track switch, stale index, or recovered playback', () {
      final coord = PlaybackErrorCoordinator();
      final realErr = PlayerException(502, 'HTTP 502 Bad Gateway', 1);

      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: true,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 1,
          errorIndex: 1,
          trackKey: 'youtube:abc',
          hasNext: true,
        ),
        PlaybackErrorAction.ignore,
      );

      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: true,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 1,
          errorIndex: 1,
          trackKey: 'youtube:abc',
          hasNext: true,
        ),
        PlaybackErrorAction.ignore,
      );

      // Stale error from previous track index 0 when queue is already on index 1.
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 1,
          errorIndex: 0,
          trackKey: 'youtube:abc',
          hasNext: true,
        ),
        PlaybackErrorAction.ignore,
      );

      // Stale error after playback already settled into playing & ready.
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: true,
          gen: 1,
          currentIndex: 1,
          errorIndex: 1,
          trackKey: 'youtube:abc',
          hasNext: true,
        ),
        PlaybackErrorAction.ignore,
      );
      expect(coord.consecutiveErrors, 0);
    });

    test('retries once on genuine error, skips up to 2 tracks, then pauses instead of 6-track cascade', () {
      final coord = PlaybackErrorCoordinator();
      final realErr = PlayerException(502, 'HTTP 502 Bad Gateway', null);

      // Track 0: 1st failure -> clean retry; 2nd failure -> skipNext (consecutive = 1)
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 0,
          trackKey: 'youtube:t0',
          hasNext: true,
        ),
        PlaybackErrorAction.retryCurrent,
      );
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 0,
          trackKey: 'youtube:t0',
          hasNext: true,
        ),
        PlaybackErrorAction.skipNext,
      );
      expect(coord.consecutiveErrors, 1);

      // Track 1: 1st failure -> retry; 2nd failure -> skipNext (consecutive = 2)
      coord.resetForTrackChange();
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 1,
          trackKey: 'youtube:t1',
          hasNext: true,
        ),
        PlaybackErrorAction.retryCurrent,
      );
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 1,
          trackKey: 'youtube:t1',
          hasNext: true,
        ),
        PlaybackErrorAction.skipNext,
      );
      expect(coord.consecutiveErrors, 2);

      // Track 2 (3rd consecutive broken track, e.g. offline): retry then PAUSE cleanly!
      coord.resetForTrackChange();
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 2,
          trackKey: 'youtube:t2',
          hasNext: true,
        ),
        PlaybackErrorAction.retryCurrent,
      );
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 2,
          trackKey: 'youtube:t2',
          hasNext: true,
        ),
        PlaybackErrorAction.pauseCascade,
      );
      expect(coord.consecutiveErrors, 0);
    });

    test('pauses cleanly when last track fails (hasNext == false) and resets on healthy playback', () {
      final coord = PlaybackErrorCoordinator();
      final realErr = Exception('HTTP 502 Bad Gateway');

      // Retry then pause (cannot skip when no next track).
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 2,
          currentIndex: 0,
          trackKey: 'soundcloud:solo',
          hasNext: false,
        ),
        PlaybackErrorAction.retryCurrent,
      );
      expect(
        coord.evaluate(
          error: realErr,
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 2,
          currentIndex: 0,
          trackKey: 'soundcloud:solo',
          hasNext: false,
        ),
        PlaybackErrorAction.pauseCascade,
      );

      // Healthy playback resets retry & consecutive counters.
      coord.resetForHealthyPlayback();
      expect(coord.consecutiveErrors, 0);
      expect(coord.retriedTrackToken, isNull);
    });

    test('throttles snackbars with >= 4s cooldown and suppresses on manual skip or queue reload', () {
      var now = DateTime(2026, 12, 22, 14, 0, 0);
      final coord = PlaybackErrorCoordinator(now: () => now);

      // Suppressed during manual skip or queue reload.
      expect(
        coord.consumeSnackBarSlot(isManualSkip: true, isLoadingQueue: false),
        isFalse,
      );
      expect(
        coord.consumeSnackBarSlot(isManualSkip: false, isLoadingQueue: true),
        isFalse,
      );

      // First genuine skip snackbar allowed.
      expect(
        coord.consumeSnackBarSlot(isManualSkip: false, isLoadingQueue: false),
        isTrue,
      );

      // Rapid repeats within 4s are throttled (no stacked toasts).
      now = now.add(const Duration(seconds: 2));
      expect(
        coord.consumeSnackBarSlot(isManualSkip: false, isLoadingQueue: false),
        isFalse,
      );
      now = now.add(const Duration(milliseconds: 1999));
      expect(
        coord.consumeSnackBarSlot(isManualSkip: false, isLoadingQueue: false),
        isFalse,
      );

      // Allowed again after >= 4s cooldown.
      now = now.add(const Duration(milliseconds: 1));
      expect(
        coord.consumeSnackBarSlot(isManualSkip: false, isLoadingQueue: false),
        isTrue,
      );
    });
  });

  group('Seek EOF guard', () {
    test('clampManualSeekPosition keeps seeks inside track end to prevent false EOF skip', () {
      expect(
        PolyAudioHandler.clampManualSeekPosition(
          const Duration(seconds: 180),
          const Duration(seconds: 180),
        ),
        const Duration(milliseconds: 178800),
      );
      expect(
        PolyAudioHandler.clampManualSeekPosition(
          const Duration(milliseconds: 179500),
          const Duration(seconds: 180),
        ),
        const Duration(milliseconds: 178800),
      );
      expect(
        PolyAudioHandler.clampManualSeekPosition(
          const Duration(seconds: -5),
          const Duration(seconds: 180),
        ),
        Duration.zero,
      );
    });
  });

  group('PolyAudioHandler live error stream suppression & retry', () {
    setUpAll(() {
      RustLib.initMock(api: _FakeErrCore());
    });

    test('macOS starts playback without registering Android effects', () async {
      final original = platform.JustAudioPlatform.instance;
      final backend = _RecordingAudioPlatform();
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      platform.JustAudioPlatform.instance = backend;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        platform.JustAudioPlatform.instance = original;
      });
      final handler = PolyAudioHandler();
      addTearDown(handler.stop);

      await handler.playList([_t(0)], 0);
      expect(backend.requests, isNotEmpty);
      for (final request in backend.requests) {
        expect(request.androidAudioEffects, isEmpty);
      }
      expect(handler.player.playing, isTrue);
    });

    test('ignores benign interrupted errors on active deck without skipping or pausing', () async {
      final bridge = _ErrorInjectingBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler();

      await handler.playList([_t(0), _t(1), _t(2)], 0);
      expect(handler.player.currentIndex, 0);
      expect(handler.player.playing, isTrue);

      // Inject a benign interruption error via poll -> must NOT skip or pause.
      bridge.nextPollError = 'Loading interrupted';
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(handler.player.currentIndex, 0);
      expect(bridge.pauseCalls, 0);

      // Inject a benign connection aborted error -> still no skip or pause.
      bridge.nextPollError = 'Connection aborted';
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(handler.player.currentIndex, 0);
      expect(bridge.pauseCalls, 0);

      await handler.stop();
    });

    test('genuine unrecoverable track error retries once then skips cleanly without 6-track cascade', () async {
      final bridge = _ErrorInjectingBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler();

      await handler.playList([_t(0), _t(1), _t(2), _t(3)], 0);
      expect(handler.player.currentIndex, 0);
      final initialLoads = bridge.loadCalls;

      // Allow WinJustAudioPlayer's 450ms initial play-command grace window to elapse
      // before simulating a mid-stream upstream 502 error.
      await Future<void>.delayed(const Duration(milliseconds: 520));

      // Make the single retry of track 0 fail too, while track 1 succeeds cleanly.
      bridge.failAllLoadsAfterFirst = true;
      bridge.nextPollError = 'Source error';
      // Wait for poll (200ms) + settle (280ms) + retry delay (450ms) + skip.
      await Future<void>.delayed(const Duration(milliseconds: 1400));

      // Retried track 0 once, then advanced to track 1 (NOT blindly racing through 4+ tracks).
      expect(bridge.loadCalls, greaterThan(initialLoads));
      expect(handler.recentPlayerLogs.any((l) => l.contains('playback_retry')), isTrue);
      expect(handler.recentPlayerLogs.any((l) => l.contains('playback_classified')), isTrue);
      expect(handler.player.currentIndex, 1);

      await handler.stop();
    });

    test('non-skip errors (vpn_blocked, no_internet, proxy_error) pause cleanly without skipping queue', () async {
      for (final entry in <(String, String)>[
        ('[poly:vpn_blocked] HTTP 403 Forbidden: Sign in to confirm you are not a bot', 'code=vpnBlocked'),
        ('[poly:no_internet] Failed host lookup: googlevideo.com', 'code=noInternet'),
        ('[poly:proxy_error] HTTP 502: системный прокси перехватил локальное соединение', 'code=proxyError'),
      ]) {
        final bridge = _ErrorInjectingBridge()..failLoadError = entry.$1;
        registerWindowsJustAudio(bridge: bridge);
        final handler = PolyAudioHandler();

        await handler.playList([_t(0), _t(1), _t(2)], 0);
        await Future<void>.delayed(const Duration(milliseconds: 250));

        // Must NOT cascade-skip to track 1 or retry pointlessly!
        expect(handler.player.currentIndex, 0, reason: 'should stay on track 0 for ${entry.$2}');
        expect(bridge.loadCalls, 1, reason: 'should not retry for ${entry.$2}');
        expect(handler.player.playing, isFalse, reason: 'should pause for ${entry.$2}');
        expect(
          handler.recentPlayerLogs.any((l) => l.contains('playback_error_pause') && l.contains(entry.$2)),
          isTrue,
          reason: 'missing pause diag log for ${entry.$2}: ${handler.recentPlayerLogs}',
        );
        expect(
          handler.recentPlayerLogs.any((l) => l.contains('playback_classified') && l.contains(entry.$2)),
          isTrue,
          reason: 'missing diag log for ${entry.$2}: ${handler.recentPlayerLogs}',
        );
        await handler.stop();
      }
    });

    test('geo_or_unavailable skips immediately without pointless retry and caps cascade', () async {
      final bridge = _ErrorInjectingBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler();

      await handler.playList([_t(0), _t(1), _t(2)], 0);
      expect(handler.player.currentIndex, 0);
      final loadsBefore = bridge.loadCalls;
      await Future<void>.delayed(const Duration(milliseconds: 520));

      bridge.nextPollError = '[poly:geo_or_unavailable] HTTP 404 Not Found: Video unavailable';
      await Future<void>.delayed(const Duration(milliseconds: 900));

      // Should skip directly to track 1 without retrying track 0.
      expect(handler.recentPlayerLogs.any((l) => l.contains('playback_retry')), isFalse);
      expect(
        handler.recentPlayerLogs.any((l) => l.contains('code=geoOrUnavailable')),
        isTrue,
      );
      expect(handler.player.currentIndex, 1);
      expect(bridge.loadCalls, loadsBefore + 1);

      await handler.stop();
    });

    test('queries local Rust /e/ endpoint when Android-style error lacks [poly:] tag', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var errorRouteHits = 0;
        const tok = '0123456789abcdef0123456789abcdef';
        const hexId = '7669645f30'; // "vid_0"
        server.listen((HttpRequest req) async {
          if (req.uri.path == '/e/$tok/youtube/$hexId') {
            errorRouteHits++;
            req.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'code': 'dpi_blocked',
                'detail': 'stream failed before first byte',
              }));
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.noContent;
          await req.response.close();
        });

        try {
          Track mkTrack(int n) => Track(
                source: 'youtube',
                id: 'vid_$n',
                title: 'Track $n',
                artist: 'Artist $n',
                artwork: null,
                durationSec: 180.0,
                url: 'http://127.0.0.1:${server.port}/t/$tok/youtube/${n == 0 ? hexId : '7669645f31'}',
              );

          final bridge = _ErrorInjectingBridge();
          registerWindowsJustAudio(bridge: bridge);
          final handler = PolyAudioHandler();

          await handler.playList([mkTrack(0), mkTrack(1)], 0);
          await Future<void>.delayed(const Duration(milliseconds: 520));

          // Bare ExoPlayer-style error without `[poly:...]` tag; retry also fails with bare error.
          bridge.failLoadError = 'Source error';
          bridge.nextPollError = 'Source error';
          await Future<void>.delayed(const Duration(milliseconds: 1400));

          expect(errorRouteHits, greaterThanOrEqualTo(1));
          expect(
            handler.recentPlayerLogs.any(
              (l) => l.contains('playback_classified') && l.contains('code=dpiBlocked'),
            ),
            isTrue,
            reason: 'Expected dpiBlocked via /e/ lookup, logs: ${handler.recentPlayerLogs}',
          );
          // dpiBlocked retries once then pauses WITHOUT skipping to track 1!
          expect(handler.player.currentIndex, 0);
          expect(handler.player.playing, isFalse);
          expect(
            handler.recentPlayerLogs.any((l) => l.contains('playback_error_pause') && l.contains('code=dpiBlocked')),
            isTrue,
            reason: 'Expected pause diag log for dpiBlocked, logs: ${handler.recentPlayerLogs}',
          );
          await handler.stop();
        } finally {
          await server.close(force: true);
        }
      }, _RealLoopbackHttpOverrides());
    });

    testWidgets('throttled snackbar replaces previous toast without stacking', (tester) async {
      final messengerKey = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: messengerKey,
          home: const Scaffold(body: SizedBox.shrink()),
        ),
      );

      var now = DateTime(2026, 12, 22, 15, 0, 0);
      final coord = PlaybackErrorCoordinator(now: () => now);
      var shownCount = 0;

      void showThrottled(String msg) {
        if (!coord.consumeSnackBarSlot(isManualSkip: false, isLoadingQueue: false)) {
          return;
        }
        shownCount++;
        messengerKey.currentState!.hideCurrentSnackBar();
        messengerKey.currentState!.showSnackBar(SnackBar(content: Text(msg)));
      }

      showThrottled('Трек недоступен — пропускаю');
      showThrottled('Трек недоступен — пропускаю');
      showThrottled('Трек недоступен — пропускаю');
      await tester.pump();
      expect(shownCount, 1);
      expect(find.text('Трек недоступен — пропускаю'), findsOneWidget);

      // After cooldown >= 4s, next toast replaces the current one cleanly.
      now = now.add(const Duration(seconds: 5));
      showThrottled('Треки недоступны — воспроизведение остановлено');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(shownCount, 2);
      expect(find.text('Треки недоступны — воспроизведение остановлено'), findsOneWidget);
      expect(find.text('Трек недоступен — пропускаю'), findsNothing);
    });
  });

  group('classifyPlaybackError & PlaybackFailure policies', () {
    test('parses every [poly:<code>] tag with exact Russian message and flags', () {
      final cases = <(String, PlaybackFailureCode, String, bool, bool)>[
        (
          '[poly:no_internet] dns error',
          PlaybackFailureCode.noInternet,
          'Нет подключения к интернету — проверь сеть',
          false,
          false,
        ),
        (
          '[poly:vpn_blocked] HTTP 403 Forbidden: Sign in',
          PlaybackFailureCode.vpnBlocked,
          'YouTube отклонил IP твоего VPN — смени сервер VPN или переключи источник',
          false,
          false,
        ),
        (
          '[poly:dpi_blocked] HTTP 504 Gateway Timeout: stream failed before first byte',
          PlaybackFailureCode.dpiBlocked,
          'YouTube ограничен провайдером — включи VPN или выбери SoundCloud',
          false,
          true,
        ),
        (
          '[poly:proxy_error] HTTP 502: системный прокси перехватил локальное соединение',
          PlaybackFailureCode.proxyError,
          'Конфликт с системным прокси или VPN — проверь настройки сети',
          false,
          false,
        ),
        (
          '[poly:geo_or_unavailable] HTTP 404 Not Found',
          PlaybackFailureCode.geoOrUnavailable,
          'Трек удалён или недоступен в этом регионе — пропускаю',
          true,
          false,
        ),
        (
          '[poly:source_down] HTTP 503 Service Unavailable',
          PlaybackFailureCode.sourceDown,
          'Сервер источника временно перегружен — попробуй позже',
          false,
          true,
        ),
        (
          '[poly:timeout] download timed out',
          PlaybackFailureCode.timeout,
          'Источник слишком долго отвечает — проверь сеть или VPN',
          false,
          true,
        ),
        (
          '[poly:decode_error] corrupt frame',
          PlaybackFailureCode.decodeError,
          'Повреждённый аудиопоток — пропускаю трек',
          true,
          false,
        ),
        (
          '[poly:unknown] mysterious failure',
          PlaybackFailureCode.unknown,
          'Не удалось загрузить трек — проверь сеть или источник',
          true,
          true,
        ),
      ];

      for (final c in cases) {
        final f = classifyPlaybackError(Exception(c.$1), source: 'youtube');
        expect(f.code, c.$2, reason: 'input=${c.$1}');
        expect(f.message, c.$3, reason: 'input=${c.$1}');
        expect(f.shouldAutoSkip, c.$4, reason: 'shouldAutoSkip for ${c.$2}');
        expect(f.shouldRetryOnce, c.$5, reason: 'shouldRetryOnce for ${c.$2}');
      }
    });

    test('uses explicit proxyCode from /e/ when error has no [poly:] tag', () {
      final f = classifyPlaybackError(
        PlayerException(2004, 'Source error', 0),
        proxyCode: 'vpn_blocked',
        proxyDetail: 'YouTube просит войти (антибот-проверка)',
        source: 'youtube',
      );
      expect(f.code, PlaybackFailureCode.vpnBlocked);
      expect(f.shouldAutoSkip, isFalse);
      expect(f.shouldRetryOnce, isFalse);
    });

    test('classifies raw exception patterns accurately across sources', () {
      expect(
        classifyPlaybackError(
          const SocketException('Failed host lookup: www.youtube.com'),
          source: 'youtube',
        ).code,
        PlaybackFailureCode.noInternet,
      );
      expect(
        classifyPlaybackError(
          Exception('HTTP 407 Proxy Authentication Required'),
          source: 'youtube',
        ).code,
        PlaybackFailureCode.proxyError,
      );
      expect(
        classifyPlaybackError(
          Exception('LOGIN_REQUIRED: Sign in to confirm you are not a bot'),
          source: 'youtube',
        ).code,
        PlaybackFailureCode.vpnBlocked,
      );
      expect(
        classifyPlaybackError(
          Exception('YouTube просит войти (антибот-проверка для этой сети)'),
          source: 'youtube',
        ).code,
        PlaybackFailureCode.vpnBlocked,
      );
      expect(
        classifyPlaybackError(
          Exception('HTTP 429 Too Many Requests'),
          source: 'youtube',
        ).code,
        PlaybackFailureCode.vpnBlocked,
      );
      expect(
        classifyPlaybackError(
          Exception('SocketTimeoutException while reading stream'),
          source: 'youtube',
        ).code,
        PlaybackFailureCode.dpiBlocked,
      );
      expect(
        classifyPlaybackError(
          Exception('SocketTimeoutException while reading stream'),
          source: 'soundcloud',
        ).code,
        PlaybackFailureCode.timeout,
      );
      expect(
        classifyPlaybackError(
          Exception('UnrecognizedInputFormatException'),
          source: 'soundcloud',
        ).code,
        PlaybackFailureCode.decodeError,
      );
      expect(
        classifyPlaybackError(
          Exception('HTTP 410 Gone: Video UNPLAYABLE'),
          source: 'youtube',
        ).code,
        PlaybackFailureCode.geoOrUnavailable,
      );
      expect(
        classifyPlaybackError(
          Exception('HTTP 503 Service Unavailable'),
          source: 'soundcloud',
        ).code,
        PlaybackFailureCode.sourceDown,
      );
    });

    test('PlaybackErrorCoordinator respects PlaybackFailure retry & no-cascade policies', () {
      final coord = PlaybackErrorCoordinator();

      // VPN blocked -> immediate pause, zero retries, zero skips.
      final vpnFail = classifyPlaybackError(Exception('[poly:vpn_blocked] HTTP 403'));
      expect(
        coord.evaluate(
          error: Exception('[poly:vpn_blocked] HTTP 403'),
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 1,
          currentIndex: 0,
          trackKey: 'youtube:a',
          hasNext: true,
          failure: vpnFail,
        ),
        PlaybackErrorAction.pauseCascade,
      );

      // DPI blocked -> 1 retry, then pause (no skip cascade).
      coord.resetForUserAction();
      final dpiFail = classifyPlaybackError(Exception('[poly:dpi_blocked] stall'));
      expect(
        coord.evaluate(
          error: Exception('[poly:dpi_blocked] stall'),
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 2,
          currentIndex: 0,
          trackKey: 'youtube:b',
          hasNext: true,
          failure: dpiFail,
        ),
        PlaybackErrorAction.retryCurrent,
      );
      expect(
        coord.evaluate(
          error: Exception('[poly:dpi_blocked] stall'),
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 2,
          currentIndex: 0,
          trackKey: 'youtube:b',
          hasNext: true,
          failure: dpiFail,
        ),
        PlaybackErrorAction.pauseCascade,
      );

      // geoOrUnavailable -> immediate skip (no retry), still capped at max 2 skips!
      coord.resetForUserAction();
      final geoFail = classifyPlaybackError(Exception('[poly:geo_or_unavailable] 404'));
      for (var i = 0; i < 2; i++) {
        coord.resetForTrackChange();
        expect(
          coord.evaluate(
            error: Exception('[poly:geo_or_unavailable] 404'),
            isLoadingQueue: false,
            isSwitchingTrack: false,
            isPlayingAndReady: false,
            gen: 3,
            currentIndex: i,
            trackKey: 'youtube:g$i',
            hasNext: true,
            failure: geoFail,
          ),
          PlaybackErrorAction.skipNext,
        );
      }
      coord.resetForTrackChange();
      expect(
        coord.evaluate(
          error: Exception('[poly:geo_or_unavailable] 404'),
          isLoadingQueue: false,
          isSwitchingTrack: false,
          isPlayingAndReady: false,
          gen: 3,
          currentIndex: 2,
          trackKey: 'youtube:g2',
          hasNext: true,
          failure: geoFail,
        ),
        PlaybackErrorAction.pauseCascade,
      );
    });
  });
}
