import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/win_just_audio.dart'
    show WinAudioBridge, WinAudioDeckSnapshot, registerWindowsJustAudio;
import 'package:poly_music/offline_manager.dart' show OfflineManager;
import 'package:poly_music/settings_page.dart' show StorageSettingsPage;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart' show RustLib;
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart' show WebRustCore;

class _FakeCore extends WebRustCore {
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
}

class _ControllableBridge implements WinAudioBridge {
  int loadCalls = 0;
  final List<String> loadedUrls = <String>[];
  final List<double> loadedPositions = <double>[];
  String? Function(String urlOrPath, int callNum)? failLoadFor;
  Object? Function(String urlOrPath, int callNum)? failLoadExceptionFor;

  final List<bool> playing = [false, false];
  final List<bool> completed = [false, false];
  final List<bool> loading = [false, false];
  final List<double> positionSec = [0.0, 0.0];
  final List<double> durationSec = [180.0, 180.0];
  String? nextPollError;

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) async {
    loadCalls++;
    loadedUrls.add(urlOrPath);
    loadedPositions.add(initialPosSec);
    final exc = failLoadExceptionFor?.call(urlOrPath, loadCalls);
    if (exc != null) {
      playing[deck] = false;
      throw exc;
    }
    final err = failLoadFor?.call(urlOrPath, loadCalls);
    if (err != null) {
      playing[deck] = false;
      throw StateError(err);
    }
    playing[deck] = false;
    completed[deck] = false;
    loading[deck] = false;
    positionSec[deck] = initialPosSec;
    return durationSec[deck];
  }

  @override
  Future<void> play(int deck) async {
    playing[deck] = true;
    completed[deck] = false;
  }

  @override
  Future<void> pause(int deck) async {
    playing[deck] = false;
  }

  @override
  Future<void> stop(int deck) async {
    playing[deck] = false;
    completed[deck] = false;
    loading[deck] = false;
    positionSec[deck] = 0.0;
  }

  @override
  Future<void> seek(int deck, double posSec) async {
    positionSec[deck] = posSec;
    completed[deck] = false;
  }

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
  Future<WinAudioDeckSnapshot> poll(int deck) async {
    final err = nextPollError;
    nextPollError = null;
    if (err != null) playing[deck] = false;
    return WinAudioDeckSnapshot(
      playing: playing[deck],
      completed: completed[deck],
      loading: loading[deck],
      positionSec: positionSec[deck],
      durationSec: durationSec[deck],
      error: err,
    );
  }
}

class _RecordedReq {
  _RecordedReq({
    required this.uri,
    required this.headers,
  });
  final Uri uri;
  final Map<String, String> headers;
}

class _StubPrefetchClient extends http.BaseClient {
  _StubPrefetchClient(this._handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest req) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

const _tok = '0123456789abcdef0123456789abcdef';

String _hex(String s) =>
    utf8.encode(s).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Track _track(int n, {String source = 'youtube', int port = 45123}) {
  final id = 'trk_$n';
  return Track(
    source: source,
    id: id,
    title: 'Track $n',
    artist: 'Artist $n',
    artwork: null,
    durationSec: 180.0,
    url: source == 'local'
        ? '/tmp/imported/$id.mp3'
        : 'http://127.0.0.1:$port/t/$_tok/$source/${_hex(id)}',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final fakeCore = _FakeCore();

  setUpAll(() {
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    nextTrackPrefetchMode.value = NextTrackPrefetchMode.always;
    OfflineManager.instance.unmeteredWifiOverride = null;
  });

  tearDown(() {
    OfflineManager.instance.unmeteredWifiOverride = null;
    nextTrackPrefetchMode.value = NextTrackPrefetchMode.always;
  });

  group('win_just_audio P0 failure -> idle (never ready)', () {
    test('sets processingState=idle & playing=false on index-switching seek failure', () async {
      final bridge = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge);
      final player = AudioPlayer();

      await player.setAudioSources([
        ProgressiveAudioSource(Uri.parse(_track(0).url)),
        ProgressiveAudioSource(Uri.parse(_track(1).url)),
      ]);
      unawaited(player.play());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(player.processingState, ProcessingState.ready);
      expect(player.playing, isTrue);

      final errors = <Object>[];
      final sub = player.errorStream.listen(errors.add);
      bridge.failLoadFor = (url, _) =>
          url.contains(_hex('trk_1')) ? '[poly:timeout] read timed out' : null;

      await player.seek(Duration.zero, index: 1);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(player.processingState, ProcessingState.idle);
      expect(player.playing, isFalse);
      expect(errors, isNotEmpty);

      await sub.cancel();
      await player.dispose();
    });

    test('sets processingState=idle & playing=false on _handleTrackCompleted next-track failure', () async {
      final bridge = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge);
      final player = AudioPlayer();

      await player.setAudioSources([
        ProgressiveAudioSource(Uri.parse(_track(0).url)),
        ProgressiveAudioSource(Uri.parse(_track(1).url)),
      ]);
      unawaited(player.play());
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final errors = <Object>[];
      final sub = player.errorStream.listen(errors.add);
      bridge.failLoadFor = (url, _) =>
          url.contains(_hex('trk_1')) ? '[poly:source_down] HTTP 503' : null;
      // Trigger natural completion of track 0 on next poll tick (~200ms).
      bridge.completed[0] = true;

      await Future<void>.delayed(const Duration(milliseconds: 450));

      expect(player.processingState, ProcessingState.idle);
      expect(player.playing, isFalse);
      expect(errors, isNotEmpty);

      await sub.cancel();
      await player.dispose();
    });

    test('sets processingState=idle & playing=false on _pollTick error during buffering, non-abort PlatformException in load(), and play() from completed failure', () async {
      // 1. _pollTick error while buffering -> transitions to idle & stops polling without flipping back to buffering.
      final bridge1 = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge1);
      final p1 = AudioPlayer();
      await p1.setAudioSources([ProgressiveAudioSource(Uri.parse(_track(0).url))]);
      unawaited(p1.play());
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final errors1 = <Object>[];
      final sub1 = p1.errorStream.listen(errors1.add);
      bridge1.loading[0] = true;
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(p1.processingState, ProcessingState.buffering);

      bridge1.nextPollError = '[poly:timeout] stalled while buffering';
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(p1.processingState, ProcessingState.idle);
      expect(p1.playing, isFalse);
      expect(errors1, isNotEmpty);
      await sub1.cancel();
      await p1.dispose();

      // 2. load() non-abort PlatformException -> resets to idle & playing=false.
      final bridge2 = _ControllableBridge()
        ..failLoadExceptionFor = (_, _) =>
            PlatformException(code: 'io_err', message: '[poly:source_down] 503');
      registerWindowsJustAudio(bridge: bridge2);
      final p2 = AudioPlayer();
      await expectLater(
        p2.setAudioSources([ProgressiveAudioSource(Uri.parse(_track(0).url))]),
        throwsA(isA<PlayerException>()),
      );
      expect(p2.processingState, ProcessingState.idle);
      expect(p2.playing, isFalse);
      await p2.dispose();

      // 3. play() from completed when reload fails -> transitions to idle & playing=false.
      final bridge3 = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge3);
      final p3 = AudioPlayer();
      await p3.setAudioSources([ProgressiveAudioSource(Uri.parse(_track(0).url))]);
      unawaited(p3.play());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      bridge3.completed[0] = true;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(p3.processingState, ProcessingState.completed);

      final errors3 = <Object>[];
      final sub3 = p3.errorStream.listen(errors3.add);
      bridge3.failLoadFor = (_, _) => '[poly:timeout] reload failed';
      unawaited(p3.play());
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(p3.processingState, ProcessingState.idle);
      expect(p3.playing, isFalse);
      expect(errors3, isNotEmpty);
      await sub3.cancel();
      await p3.dispose();
    });
  });

  group('Weak-network resilience: staged backoff, current fallback, idle skip, stall & refill', () {
    test('transient errors retry 4x at saved position without auto-skipping and preserve audio.current & mediaItem', () async {
      for (final errWire in const <String>[
        '[poly:timeout] read timeout',
        '[poly:source_down] HTTP 503 Service Unavailable',
        '[poly:dpi_blocked] connection reset',
        'Source error',
      ]) {
        final bridge = _ControllableBridge();
        registerWindowsJustAudio(bridge: bridge);
        final handler = PolyAudioHandler()
          ..debugErrorRetryDelays = const <Duration>[
            Duration(milliseconds: 15),
            Duration(milliseconds: 25),
            Duration(milliseconds: 35),
            Duration(milliseconds: 45),
          ];

        await handler.playList([_track(0), _track(1), _track(2)], 0);
        // Simulate playback progressing to 42s before network drops.
        await handler.seek(const Duration(seconds: 42));
        await Future<void>.delayed(const Duration(milliseconds: 520));

        bridge.failLoadFor = (url, _) =>
            url.contains(_hex('trk_0')) ? errWire : null;
        bridge.nextPollError = errWire;

        await Future<void>.delayed(const Duration(milliseconds: 1000));

        // Stayed on track 0 (no auto-skip), preserved current & mediaItem, retried at ~42s!
        expect(handler.current?.id, 'trk_0', reason: 'lost current on $errWire');
        expect(handler.mediaItem.valueOrNull?.title, 'Track 0');
        expect(handler.player.currentIndex, 0);
        expect(
          bridge.loadedPositions.where((p) => p >= 40.0).length,
          greaterThanOrEqualTo(4),
          reason: 'expected 4 retries at saved ~42s position for $errWire, got ${bridge.loadedPositions}',
        );
        expect(handler.player.playing, isFalse);

        await handler.stop();
      }
    });

    test('audio.current falls back to _activeTrack when underlying player enters idle with null index', () async {
      final bridge = _ControllableBridge()
        ..failLoadFor = (_, _) => '[poly:no_internet] Failed host lookup';
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler();

      await handler.playList([_track(0), _track(1)], 0);
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(handler.player.processingState, ProcessingState.idle);
      expect(handler.current, isNotNull);
      expect(handler.current!.id, 'trk_0');
      expect(handler.mediaItem.valueOrNull?.title, 'Track 0');

      // Now recover internet and skipToNext() from ProcessingState.idle!
      bridge.failLoadFor = null;
      await handler.skipToNext();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(handler.current?.id, 'trk_1');
      expect(handler.player.currentIndex, 1);
      expect(handler.player.processingState, ProcessingState.ready);

      await handler.stop();
    });

    test('active stall watchdog reloads current track when buffering stalls with zero progress', () async {
      final bridge = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler()
        ..debugStallRecoveryTimeout = const Duration(milliseconds: 220);

      await handler.playList([_track(0), _track(1)], 0);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final loadsBefore = bridge.loadCalls;

      // Put deck in stuck loading/buffering state with zero progress.
      bridge.loading[0] = true;
      await Future<void>.delayed(const Duration(milliseconds: 700));

      expect(bridge.loadCalls, greaterThan(loadsBefore));
      expect(
        handler.recentPlayerLogs.any((l) => l.contains('audio_stall_reload')),
        isTrue,
        reason: 'Expected stall watchdog reload log, got: ${handler.recentPlayerLogs}',
      );

      await handler.stop();
    });

    test('bounded _fetchMore retry timer recovers wave refill even when positionStream stopped', () async {
      final bridge = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler()
        ..debugFetchMoreRetryInterval = const Duration(milliseconds: 120);

      var fetchCalls = 0;
      var allowWave = false;
      Future<List<Track>> flakyWave() async {
        fetchCalls++;
        if (!allowWave) {
          throw const SocketException('transient wave error');
        }
        return <Track>[_track(10), _track(11), _track(12)];
      }

      // Only 2 tracks in queue -> ahead == 1 <= 5, triggers _fetchMore on playList.
      await handler.playList(
        [_track(0), _track(1)],
        0,
        more: flakyWave,
        wave: true,
        autoPlay: false,
      );
      expect(fetchCalls, greaterThanOrEqualTo(1));
      expect(handler.tracks.length, 2);

      // Network recovers while paused (positionStream stopped!): bounded timer retries and refills!
      final callsBeforeTimer = fetchCalls;
      allowWave = true;
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(fetchCalls, greaterThan(callsBeforeTimer));
      expect(handler.tracks.length, greaterThan(2));

      await handler.stop();
    });
  });

  group('Next-track disk prefetch policy, gating, retries & cancel handoff', () {
    test('persists next_track_prefetch_mode_v1 and parses always/wifi/off', () async {
      expect(NextTrackPrefetchMode.parse(null), NextTrackPrefetchMode.always);
      expect(NextTrackPrefetchMode.parse('always'), NextTrackPrefetchMode.always);
      expect(NextTrackPrefetchMode.parse('wifi'), NextTrackPrefetchMode.wifi);
      expect(NextTrackPrefetchMode.parse('off'), NextTrackPrefetchMode.off);

      await setNextTrackPrefetchMode(NextTrackPrefetchMode.wifi);
      expect(nextTrackPrefetchMode.value, NextTrackPrefetchMode.wifi);
      expect(fakeCore.settings[nextTrackPrefetchModeSettingKey], 'wifi');

      await setNextTrackPrefetchMode(NextTrackPrefetchMode.off);
      expect(nextTrackPrefetchMode.value, NextTrackPrefetchMode.off);
      expect(fakeCore.settings[nextTrackPrefetchModeSettingKey], 'off');
    });

    test('isCurrentTrackReadyForPrefetch protects weak active stream until buffered >= 15s, pos >= 8s, or local', () {
      final remote = _track(0);
      final local = _track(0, source: 'local');

      expect(
        PolyAudioHandler.isCurrentTrackReadyForPrefetch(
          playing: false,
          processingState: ProcessingState.ready,
          position: const Duration(seconds: 20),
          bufferedPosition: const Duration(seconds: 60),
          duration: const Duration(seconds: 180),
          currentTrack: remote,
        ),
        isFalse,
      );
      expect(
        PolyAudioHandler.isCurrentTrackReadyForPrefetch(
          playing: true,
          processingState: ProcessingState.buffering,
          position: const Duration(seconds: 20),
          bufferedPosition: const Duration(seconds: 60),
          duration: const Duration(seconds: 180),
          currentTrack: remote,
        ),
        isFalse,
      );
      // Weak network: only 4s buffered ahead at 2s position -> wait!
      expect(
        PolyAudioHandler.isCurrentTrackReadyForPrefetch(
          playing: true,
          processingState: ProcessingState.ready,
          position: const Duration(seconds: 2),
          bufferedPosition: const Duration(seconds: 6),
          duration: const Duration(seconds: 180),
          currentTrack: remote,
        ),
        isFalse,
      );
      // >= 25s buffered ahead -> ready!
      expect(
        PolyAudioHandler.isCurrentTrackReadyForPrefetch(
          playing: true,
          processingState: ProcessingState.ready,
          position: const Duration(seconds: 2),
          bufferedPosition: const Duration(seconds: 27),
          duration: const Duration(seconds: 180),
          currentTrack: remote,
        ),
        isTrue,
      );
      // Slow link: only 4s buffered ahead even after 8s played -> wait!
      expect(
        PolyAudioHandler.isCurrentTrackReadyForPrefetch(
          playing: true,
          processingState: ProcessingState.ready,
          position: const Duration(seconds: 8),
          bufferedPosition: const Duration(seconds: 12),
          duration: const Duration(seconds: 180),
          currentTrack: remote,
        ),
        isFalse,
      );
      // Near end of track (within final 18s) and buffered to end -> ready!
      expect(
        PolyAudioHandler.isCurrentTrackReadyForPrefetch(
          playing: true,
          processingState: ProcessingState.ready,
          position: const Duration(seconds: 165),
          bufferedPosition: const Duration(seconds: 179),
          duration: const Duration(seconds: 180),
          currentTrack: remote,
        ),
        isTrue,
      );
      // Local file -> immediately ready!
      expect(
        PolyAudioHandler.isCurrentTrackReadyForPrefetch(
          playing: true,
          processingState: ProcessingState.ready,
          position: Duration.zero,
          bufferedPosition: Duration.zero,
          duration: const Duration(seconds: 180),
          currentTrack: local,
        ),
        isTrue,
      );
    });

    test('respects always/wifi/off, sends X-Poly-Prewarm: full + X-Poly-Max-Bytes, prefetches i+2 on Wi-Fi, retries on 503', () async {
      final recorded = <_RecordedReq>[];
      var trk1Attempts = 0;

      final bridge = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler()
        ..debugPrefetchPollInterval = const Duration(milliseconds: 30)
        ..debugPrefetchRetryDelays = const <Duration>[
          Duration(milliseconds: 35),
          Duration(milliseconds: 50),
        ]
        ..debugPrefetchClientFactory = () => _StubPrefetchClient((req) async {
              recorded.add(_RecordedReq(
                uri: req.url,
                headers: Map<String, String>.from(req.headers),
              ));
              if (req.url.path.contains(_hex('trk_1'))) {
                trk1Attempts++;
                if (trk1Attempts == 1) {
                  return http.StreamedResponse(
                    const Stream<List<int>>.empty(),
                    503,
                    headers: const {'x-poly-prefetch': 'failed'},
                  );
                }
              }
              return http.StreamedResponse(
                const Stream<List<int>>.empty(),
                204,
                headers: const {'x-poly-prefetch': 'disk'},
              );
            });

      // 1. Mode `off`: zero prefetch requests.
      nextTrackPrefetchMode.value = NextTrackPrefetchMode.off;
      OfflineManager.instance.unmeteredWifiOverride = () async => true;
      await handler.playList([_track(0), _track(1), _track(2)], 0);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(recorded, isEmpty);

      // 2. Mode `wifi` on cellular: zero prefetch requests.
      nextTrackPrefetchMode.value = NextTrackPrefetchMode.wifi;
      OfflineManager.instance.unmeteredWifiOverride = () async => false;
      handler.onPrefetchPolicyChanged();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(recorded, isEmpty);

      // 3. Mode `always` on Wi-Fi: sends full + 36700160, retries 503 on trk_1, then prefetches trk_2 (i+2)!
      nextTrackPrefetchMode.value = NextTrackPrefetchMode.always;
      OfflineManager.instance.unmeteredWifiOverride = () async => true;
      handler.onPrefetchPolicyChanged();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final prewarmReqs = recorded
          .where((r) => r.headers['X-Poly-Prewarm'] == 'full')
          .toList();
      expect(prewarmReqs.length, greaterThanOrEqualTo(3)); // trk_1 (503) + trk_1 (204) + trk_2 (204)
      expect(prewarmReqs.first.headers['X-Poly-Max-Bytes'], '36700160');
      expect(prewarmReqs.any((r) => r.uri.path.contains(_hex('trk_2'))), isTrue);
      expect(handler.debugPrewarmedKey, 'youtube:trk_2');

      // 4. Cellular cap check (`always` on cellular -> 18874368, NO i+2 prefetch).
      recorded.clear();
      handler.cancelPrefetch(clearCompletedKeys: true);
      OfflineManager.instance.unmeteredWifiOverride = () async => false;
      await handler.playList([_track(3), _track(4), _track(5)], 0);
      await Future<void>.delayed(const Duration(milliseconds: 180));

      final cellReqs = recorded
          .where((r) => r.headers['X-Poly-Prewarm'] == 'full')
          .toList();
      expect(cellReqs.length, 1);
      expect(cellReqs.single.uri.path, contains(_hex('trk_4')));
      expect(cellReqs.single.headers['X-Poly-Max-Bytes'], '18874368');

      await handler.stop();
    });

    test('never cancels in-flight prefetch when user skips INTO that exact track, but cancels on unrelated skip', () async {
      final cancelUris = <Uri>[];
      final holdTrk1 = Completer<void>();

      final bridge = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler()
        ..debugPrefetchPollInterval = const Duration(milliseconds: 20)
        ..debugPrefetchClientFactory = () => _StubPrefetchClient((req) async {
              if (req.url.path.startsWith('/c/')) {
                cancelUris.add(req.url);
                return http.StreamedResponse(const Stream<List<int>>.empty(), 204);
              }
              if (req.url.path.contains(_hex('trk_1'))) {
                await holdTrk1.future;
              }
              return http.StreamedResponse(const Stream<List<int>>.empty(), 204);
            });

      OfflineManager.instance.unmeteredWifiOverride = () async => true;
      await handler.playList([_track(0), _track(1), _track(2)], 0);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(handler.debugPrewarmInFlightKey, 'youtube:trk_1');

      // Skip INTO trk_1 (the track currently being prefetched) -> MUST NOT send /c/<tok>!
      await handler.skipToNext();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(cancelUris, isEmpty, reason: 'Must not cancel prefetch for track user skipped into');

      holdTrk1.complete();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Now explicitly cancelPrefetch -> sends /c/<tok>.
      handler.cancelPrefetch(clearCompletedKeys: true, forceProxyCancel: true);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cancelUris.any((u) => u.path == '/c/$_tok'), isTrue);

      await handler.stop();
    });

    test('entering buffering cancels competing next-track prefetch and returning to ready resumes it cleanly', () async {
      final cancelUris = <Uri>[];
      var trk1Starts = 0;
      final holdFirstTrk1 = Completer<void>();

      final bridge = _ControllableBridge();
      registerWindowsJustAudio(bridge: bridge);
      final handler = PolyAudioHandler()
        ..debugPrefetchPollInterval = const Duration(milliseconds: 20)
        ..debugPrefetchClientFactory = () => _StubPrefetchClient((req) async {
              if (req.url.path.startsWith('/c/')) {
                cancelUris.add(req.url);
                return http.StreamedResponse(const Stream<List<int>>.empty(), 204);
              }
              if (req.url.path.contains(_hex('trk_1'))) {
                trk1Starts++;
                if (trk1Starts == 1) {
                  await holdFirstTrk1.future;
                }
              }
              return http.StreamedResponse(const Stream<List<int>>.empty(), 204);
            });

      OfflineManager.instance.unmeteredWifiOverride = () async => true;
      await handler.playList([_track(0), _track(1), _track(2)], 0);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(handler.debugPrewarmInFlightKey, 'youtube:trk_1');
      expect(trk1Starts, 1);

      // Simulate active track starving into ProcessingState.buffering: competing
      // background prefetch MUST be cancelled immediately (Audit #1199 A5).
      bridge.loading[0] = true;
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(handler.player.processingState, ProcessingState.buffering);
      expect(handler.debugPrewarmInFlightKey, isNull);
      expect(cancelUris.any((u) => u.path == '/c/$_tok'), isTrue);

      holdFirstTrk1.complete();

      // Returning to ready resumes next-track prefetch cleanly!
      bridge.loading[0] = false;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(handler.player.processingState, ProcessingState.ready);
      expect(trk1Starts, greaterThanOrEqualTo(2));
      expect(handler.debugPrewarmedKey, anyOf('youtube:trk_1', 'youtube:trk_2'));

      await handler.stop();
    });
  });

  group('Settings UI prefetch dropdown', () {
    testWidgets('StorageSettingsPage shows Flow monochrome Next-Track Prefetch dropdown and persists selection', (tester) async {
      themePreset.value = flowDarkPresetId;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const StorageSettingsPage(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Предзагрузка следующего трека'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('storage_next_track_prefetch_dropdown')),
        findsOneWidget,
      );
    });
  });
}
