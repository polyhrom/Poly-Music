import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show AudioProcessingState;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/win_just_audio.dart'
    show WinAudioBridge, WinAudioDeckSnapshot, registerWindowsJustAudio;
import 'package:poly_music/offline_manager.dart' show OfflineManager;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart' show RustLib;
import 'package:poly_music/track_source_switch.dart'
    show alternativeProvidersForSource;
import 'package:poly_music/web_core.dart' show WebRustCore;

const _tok = '0123456789abcdef0123456789abcdef';

String _hex(String s) =>
    utf8.encode(s).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Track _track(int n, {String source = 'youtube', int port = 45123}) {
  final id = 'chaos_$n';
  return Track(
    source: source,
    id: id,
    title: 'Chaos Track $n',
    artist: 'Chaos Artist $n',
    artwork: null,
    durationSec: 180.0,
    url: 'http://127.0.0.1:$port/t/$_tok/$source/${_hex(id)}',
  );
}

class _FakeChaosCore extends WebRustCore {
  final Map<String, String> settings = <String, String>{};
  int relatedCalls = 0;
  bool failRelated = false;
  List<Track> relatedTracks = <Track>[];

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
  Future<List<Track>> crateApiCoreRelated({
    required String source,
    required String id,
  }) async {
    relatedCalls++;
    if (failRelated) {
      throw const SocketException('transient radio error');
    }
    return relatedTracks;
  }
}

/// Mock `JustAudioPlatform` faithfully mimicking Android ExoPlayer (`AudioPlayer.java`):
/// - On `emitAndroidMidTrackError`: emits `processingState=idle` with
///   `updatePosition=Duration.zero` + `errorCode`/`errorMessage` (exact `sendError`
///   behavior in `just_audio-0.10.6/AudioPlayer.java:964-974`).
/// - On `load`: emits `processingState=loading` with `updatePosition=Duration.zero`
///   (exact `AudioPlayer.java:765` behavior) before resolving or failing.
class _AndroidExoSimPlatform extends JustAudioPlatform {
  final List<_AndroidExoSimPlayer> players = <_AndroidExoSimPlayer>[];
  final List<({String playerId, int? index, Duration? initialPosition, int sourceCount})>
      loadLog =
      <({String playerId, int? index, Duration? initialPosition, int sourceCount})>[];
  int concatenatingInsertCount = 0;
  Object? Function(int callNumber, String playerId, int? index, Duration? pos)?
      failLoadWhen;
  int _globalLoadCount = 0;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final p = _AndroidExoSimPlayer(request.id, this);
    players.add(p);
    return p;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async {
    players.removeWhere((p) => p.id == request.id);
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async {
    players.clear();
    return DisposeAllPlayersResponse();
  }
}

class _AndroidExoSimPlayer extends AudioPlayerPlatform {
  _AndroidExoSimPlayer(super.id, this._owner);

  final _AndroidExoSimPlatform _owner;
  final _eventCtrl = StreamController<PlaybackEventMessage>.broadcast();
  final _dataCtrl = StreamController<PlayerDataMessage>.broadcast();

  ProcessingStateMessage _state = ProcessingStateMessage.idle;
  bool _playing = false;
  LoopModeMessage lastLoopMode = LoopModeMessage.off;
  int? _index = 0;
  Duration _position = Duration.zero;
  Duration _buffered = const Duration(seconds: 60);
  Duration _duration = const Duration(seconds: 180);

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      _eventCtrl.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _dataCtrl.stream;

  void emitPositionTick(
    Duration pos, {
    Duration? buffered,
    ProcessingStateMessage? state,
    bool? playing,
    int? currentIndex,
  }) {
    if (state != null) _state = state;
    if (playing != null) {
      _playing = playing;
      _dataCtrl.add(PlayerDataMessage(playing: _playing));
    }
    if (currentIndex != null) _index = currentIndex;
    _position = pos;
    if (buffered != null) _buffered = buffered;
    _eventCtrl.add(PlaybackEventMessage(
      processingState: _state,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _buffered,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _index,
      androidAudioSessionId: null,
    ));
  }

  /// Mirrors `AudioPlayer.java:964-974` (`sendError`): broadcasts
  /// `processingState = idle` with `updatePosition = 0` immediately.
  void emitAndroidMidTrackError({
    String message = 'Source error',
    int code = 2004,
    int? errorIndex,
  }) {
    _state = ProcessingStateMessage.idle;
    _position = Duration.zero;
    _eventCtrl.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.idle,
      updateTime: DateTime.now(),
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
      duration: _duration,
      icyMetadata: null,
      currentIndex: errorIndex ?? _index,
      androidAudioSessionId: null,
      errorCode: code,
      errorMessage: message,
    ));
  }

  void emitBufferingStall({required Duration pos, required Duration buffered}) {
    _state = ProcessingStateMessage.buffering;
    _position = pos;
    _buffered = buffered;
    _eventCtrl.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.buffering,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _buffered,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _index,
      androidAudioSessionId: null,
    ));
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final callNo = ++_owner._globalLoadCount;
    final srcMsg = request.audioSourceMessage;
    final srcCount = srcMsg is ConcatenatingAudioSourceMessage
        ? srcMsg.children.length
        : 1;
    _owner.loadLog.add((
      playerId: id,
      index: request.initialIndex,
      initialPosition: request.initialPosition,
      sourceCount: srcCount,
    ));
    _index = request.initialIndex ?? 0;
    // Mirrors AudioPlayer.java:765 — emits `loading` with index bounce `null -> idx`
    // and `updatePosition=0` while preparing new media items.
    _state = ProcessingStateMessage.loading;
    _position = Duration.zero;
    _buffered = Duration.zero;
    _eventCtrl.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.loading,
      updateTime: DateTime.now(),
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
      duration: null,
      icyMetadata: null,
      currentIndex: null,
      androidAudioSessionId: null,
    ));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    _eventCtrl.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.loading,
      updateTime: DateTime.now(),
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
      duration: null,
      icyMetadata: null,
      currentIndex: _index,
      androidAudioSessionId: null,
    ));

    final err = _owner.failLoadWhen?.call(
      callNo,
      id,
      request.initialIndex,
      request.initialPosition,
    );
    if (err != null) {
      // Hold in `loading + pos=0` briefly so Dart `positionStream` receives `0:00`
      // before `load()` rejects (matching AudioPlayer.java:765 + failed reload).
      await Future<void>.delayed(const Duration(milliseconds: 35));
      throw err;
    }

    _state = ProcessingStateMessage.ready;
    _position = request.initialPosition ?? Duration.zero;
    _buffered = _position + const Duration(seconds: 30);
    _duration = const Duration(seconds: 180);
    _eventCtrl.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.ready,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _buffered,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _index,
      androidAudioSessionId: null,
    ));
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    _playing = true;
    _dataCtrl.add(PlayerDataMessage(playing: true));
    _eventCtrl.add(PlaybackEventMessage(
      processingState: _state,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _buffered,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _index,
      androidAudioSessionId: null,
    ));
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _playing = false;
    _dataCtrl.add(PlayerDataMessage(playing: false));
    _eventCtrl.add(PlaybackEventMessage(
      processingState: _state,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _buffered,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _index,
      androidAudioSessionId: null,
    ));
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    if (request.index != null) _index = request.index;
    _position = request.position ?? Duration.zero;
    if (_state == ProcessingStateMessage.completed) {
      _state = ProcessingStateMessage.ready;
    }
    _eventCtrl.add(PlaybackEventMessage(
      processingState: _state,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _buffered,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _index,
      androidAudioSessionId: null,
    ));
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
    SetSkipSilenceRequest request,
  ) async =>
      SetSkipSilenceResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async {
    lastLoopMode = request.loopMode;
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async =>
      SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async =>
      SetShuffleOrderResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest request,
  ) async =>
          SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      setCanUseNetworkResourcesForLiveStreamingWhilePaused(
    SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest request,
  ) async =>
          SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse();

  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
    SetPreferredPeakBitRateRequest request,
  ) async =>
      SetPreferredPeakBitRateResponse();

  @override
  Future<SetAllowsExternalPlaybackResponse> setAllowsExternalPlayback(
    SetAllowsExternalPlaybackRequest request,
  ) async =>
      SetAllowsExternalPlaybackResponse();

  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
    SetAndroidAudioAttributesRequest request,
  ) async =>
      SetAndroidAudioAttributesResponse();

  @override
  Future<SetWebCrossOriginResponse> setWebCrossOrigin(
    SetWebCrossOriginRequest request,
  ) async =>
      SetWebCrossOriginResponse();

  @override
  Future<SetWebSinkIdResponse> setWebSinkId(
    SetWebSinkIdRequest request,
  ) async =>
      SetWebSinkIdResponse();

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
    ConcatenatingInsertAllRequest request,
  ) async {
    _owner.concatenatingInsertCount += request.children.length;
    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
    ConcatenatingRemoveRangeRequest request,
  ) async =>
      ConcatenatingRemoveRangeResponse();

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
    ConcatenatingMoveRequest request,
  ) async =>
      ConcatenatingMoveResponse();

  @override
  Future<AudioEffectSetEnabledResponse> audioEffectSetEnabled(
    AudioEffectSetEnabledRequest request,
  ) async =>
      AudioEffectSetEnabledResponse();

  @override
  Future<AndroidLoudnessEnhancerSetTargetGainResponse>
      androidLoudnessEnhancerSetTargetGain(
    AndroidLoudnessEnhancerSetTargetGainRequest request,
  ) async =>
          AndroidLoudnessEnhancerSetTargetGainResponse();

  @override
  Future<AndroidEqualizerGetParametersResponse> androidEqualizerGetParameters(
    AndroidEqualizerGetParametersRequest request,
  ) async =>
      AndroidEqualizerGetParametersResponse(
        parameters: AndroidEqualizerParametersMessage(
          minDecibels: -12,
          maxDecibels: 12,
          bands: const [],
        ),
      );

  @override
  Future<AndroidEqualizerBandSetGainResponse> androidEqualizerBandSetGain(
    AndroidEqualizerBandSetGainRequest request,
  ) async =>
      AndroidEqualizerBandSetGainResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    await _eventCtrl.close();
    await _dataCtrl.close();
    return DisposeResponse();
  }
}

class _ChaosWinBridge implements WinAudioBridge {
  int loadCalls = 0;
  final List<int> loadDecks = <int>[];
  final List<String> loadedUrls = <String>[];
  final List<double> loadedPositions = <double>[];
  String? Function(int deck, String url, int callNum)? failLoad;

  final List<bool> playing = [false, false];
  final List<bool> completed = [false, false];
  final List<bool> loading = [false, false];
  final List<double> positionSec = [0.0, 0.0];
  final List<double> durationSec = [180.0, 180.0];
  String? nextPollError;

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) async {
    loadCalls++;
    loadDecks.add(deck);
    loadedUrls.add(urlOrPath);
    loadedPositions.add(initialPosSec);
    final err = failLoad?.call(deck, urlOrPath, loadCalls);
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
  Future<void> seek(int deck, double positionSec) async {
    this.positionSec[deck] = positionSec;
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

class _StubHttpClient extends http.BaseClient {
  _StubHttpClient(this._handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest req) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final fakeCore = _FakeChaosCore();

  setUpAll(() {
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    fakeCore.relatedCalls = 0;
    fakeCore.failRelated = false;
    fakeCore.relatedTracks = <Track>[];
    nextTrackPrefetchMode.value = NextTrackPrefetchMode.always;
    OfflineManager.instance.unmeteredWifiOverride = null;
  });

  tearDown(() {
    OfflineManager.instance.unmeteredWifiOverride = null;
    nextTrackPrefetchMode.value = NextTrackPrefetchMode.always;
  });

  group('Chaos A1: Position preservation across mid-track error & stall reload', () {
    test(
      'mid-track error at 83s where platform emits idle+pos=0 before _errorSettleTimer retries at >=80s (never 0:00)',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()
          ..debugErrorRetryDelays = const <Duration>[
            Duration(milliseconds: 25),
            Duration(milliseconds: 35),
          ];

        await handler.playList([_track(0), _track(1)], 0);
        final activePlatformPlayer = platform.players.first;
        // Let track play smoothly to 83s.
        activePlatformPlayer.emitPositionTick(
          const Duration(seconds: 83),
          buffered: const Duration(seconds: 100),
          state: ProcessingStateMessage.ready,
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 400));

        // Platform emits Android ExoPlayer sendError: idle + pos=0 immediately!
        activePlatformPlayer.emitAndroidMidTrackError(
          message: '[poly:timeout] mid-stream socket timeout',
          code: 2004,
          errorIndex: 0,
        );

        await Future<void>.delayed(const Duration(milliseconds: 650));

        // Must have retried track 0 at >= 80s (NEVER restarted at 0:00!).
        expect(
          platform.loadLog.length,
          greaterThanOrEqualTo(2),
          reason: 'Expected a retry load call, log=${platform.loadLog}',
        );
        final retryLoad = platform.loadLog.last;
        expect(retryLoad.index, 0);
        expect(
          retryLoad.initialPosition ?? Duration.zero,
          greaterThanOrEqualTo(const Duration(seconds: 80)),
          reason:
              'Mid-track error at 83s must resume at >=80s, not 0:00! loads=${platform.loadLog}',
        );

        await handler.stop();
      },
    );

    test(
      'stall watchdog reload at 83s failing after emitting loading+pos=0 preserves >=80s on subsequent retry',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()
          ..debugStallRecoveryTimeout = const Duration(milliseconds: 160)
          ..debugErrorRetryDelays = const <Duration>[
            Duration(milliseconds: 30),
            Duration(milliseconds: 40),
          ];

        await handler.playList([_track(0), _track(1)], 0);
        final activePlatformPlayer = platform.players.first;
        activePlatformPlayer.emitPositionTick(
          const Duration(seconds: 83),
          buffered: const Duration(seconds: 84),
          state: ProcessingStateMessage.ready,
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));

        // Fail the stall watchdog reload (call #2) AFTER emitting loading + pos=0;
        // let subsequent retry (call #3) succeed.
        platform.failLoadWhen = (callNo, playerId, idx, pos) {
          if (callNo == 2) {
            // Bare Android ExoPlayer error (no [poly:] tag) so _handleSettledPlaybackError
            // awaits /e/ while loading/idle pos=0 delivers on positionStream!
            return PlatformException(
              code: 'load_error',
              message: 'Source error',
            );
          }
          return null;
        };

        // Enter buffering stall at 83s with zero buffer progress.
        activePlatformPlayer.emitBufferingStall(
          pos: const Duration(seconds: 83),
          buffered: const Duration(seconds: 84),
        );

        await Future<void>.delayed(const Duration(milliseconds: 850));

        expect(
          platform.loadLog.length,
          greaterThanOrEqualTo(3),
          reason:
              'Expected initial load + stall reload + error retry, log=${platform.loadLog}',
        );
        // Call #2 is stall reload, call #3 is subsequent error retry — BOTH must keep >=80s!
        final stallReload = platform.loadLog[1];
        final errorRetry = platform.loadLog[2];
        expect(
          stallReload.initialPosition ?? Duration.zero,
          greaterThanOrEqualTo(const Duration(seconds: 80)),
        );
        expect(
          errorRetry.initialPosition ?? Duration.zero,
          greaterThanOrEqualTo(const Duration(seconds: 80)),
          reason:
              'Retry after failed stall reload wiped pos to 0:00! loads=${platform.loadLog}',
        );

        await handler.stop();
      },
    );
  });

  group('Chaos A5: Slow-link prefetch discipline', () {
    test(
      'isCurrentTrackReadyForPrefetch returns false on slow link (pos=12s, bufferedAhead=2s)',
      () {
        final remote = _track(0);
        expect(
          PolyAudioHandler.isCurrentTrackReadyForPrefetch(
            playing: true,
            processingState: ProcessingState.ready,
            position: const Duration(seconds: 12),
            bufferedPosition: const Duration(seconds: 14),
            duration: const Duration(seconds: 180),
            currentTrack: remote,
          ),
          isFalse,
          reason:
              'Must NOT start full-file prefetch with only 2s buffered ahead on a slow link!',
        );
      },
    );

    test(
      'entering ProcessingState.buffering immediately cancels active background prefetch',
      () async {
        final cancelUris = <Uri>[];
        final holdPrefetch = Completer<void>();

        final bridge = _ChaosWinBridge();
        registerWindowsJustAudio(bridge: bridge);
        final handler = PolyAudioHandler()
          ..debugPrefetchPollInterval = const Duration(milliseconds: 20)
          ..debugPrefetchClientFactory = () => _StubHttpClient((req) async {
                if (req.url.path.startsWith('/c/')) {
                  cancelUris.add(req.url);
                  return http.StreamedResponse(
                    const Stream<List<int>>.empty(),
                    204,
                  );
                }
                if (req.url.path.contains(_hex('chaos_1'))) {
                  await holdPrefetch.future;
                }
                return http.StreamedResponse(
                  const Stream<List<int>>.empty(),
                  204,
                );
              });

        OfflineManager.instance.unmeteredWifiOverride = () async => true;
        await handler.playList([_track(0), _track(1), _track(2)], 0);
        await Future<void>.delayed(const Duration(milliseconds: 90));
        expect(handler.debugPrewarmInFlightKey, 'youtube:chaos_1');

        // Active stream stalls into ProcessingState.buffering!
        bridge.loading[0] = true;
        await Future<void>.delayed(const Duration(milliseconds: 280));
        expect(handler.player.processingState, ProcessingState.buffering);

        // Background prefetch MUST have been cancelled immediately so it stops starving active audio!
        expect(
          handler.debugPrewarmInFlightKey,
          isNull,
          reason: 'Prefetch must cancel when active stream enters buffering!',
        );
        expect(
          cancelUris.any((u) => u.path == '/c/$_tok'),
          isTrue,
          reason: 'Expected /c/<tok> cancel request on active buffering',
        );

        holdPrefetch.complete();
        await handler.stop();
      },
    );
  });

  group('Chaos B1 & B2: Blackout auto-recovery & Desktop event ordering', () {
    test(
      '10s noInternet blackout at i -> i+1 transition keeps intent and auto-recovers when internet returns',
      () async {
        final bridge = _ChaosWinBridge();
        registerWindowsJustAudio(bridge: bridge);
        final handler = PolyAudioHandler()
          ..debugErrorRetryDelays = const <Duration>[
            Duration(milliseconds: 40),
            Duration(milliseconds: 60),
            Duration(milliseconds: 80),
            Duration(milliseconds: 100),
            Duration(milliseconds: 120),
          ];

        await handler.playList([_track(0), _track(1)], 0);
        await Future<void>.delayed(const Duration(milliseconds: 520));
        expect(handler.player.playing, isTrue);

        // Simulate blackout starting right at track 0 -> track 1 auto-advance!
        var blackoutActive = true;
        bridge.failLoad = (deck, url, callNum) {
          if (blackoutActive && url.contains(_hex('chaos_1'))) {
            return '[poly:no_internet] Failed host lookup: googlevideo.com';
          }
          return null;
        };

        // Track 0 completes -> tries loading track 1 -> hits no_internet!
        bridge.completed[0] = true;
        await Future<void>.delayed(const Duration(milliseconds: 350));

        // Signal returns after blackout!
        blackoutActive = false;
        await Future<void>.delayed(const Duration(milliseconds: 650));

        // Playback MUST have auto-recovered onto track 1 without manual play()!
        expect(handler.current?.id, 'chaos_1');
        expect(
          handler.player.processingState,
          ProcessingState.ready,
          reason:
              'Track 1 stayed stuck in ${handler.player.processingState} after blackout cleared! logs=${handler.recentPlayerLogs}',
        );
        expect(
          handler.player.playing,
          isTrue,
          reason:
              'Blackout permanently killed _userWantsPlaying! logs=${handler.recentPlayerLogs}',
        );

        await handler.stop();
      },
    );

    test(
      'Desktop win_just_audio emits idle/completed BEFORE playing=false on error and end-of-queue completion (preserving _userWantsPlaying for wave refill)',
      () async {
        // 1. Verify exact platform message emission order on completion & error:
        final bridge = _ChaosWinBridge();
        registerWindowsJustAudio(bridge: bridge);
        final platform = JustAudioPlatform.instance;
        final rawPlayer = await platform.init(
          InitRequest(id: 'order-check-1'),
        );
        final timeline = <String>[];
        final evSub = rawPlayer.playbackEventMessageStream.listen((e) {
          timeline.add('event:${e.processingState.name}');
        });
        final dataSub = rawPlayer.playerDataMessageStream.listen((d) {
          if (d.playing != null) timeline.add('data:playing=${d.playing}');
        });

        await rawPlayer.load(LoadRequest(
          audioSourceMessage: ProgressiveAudioSourceMessage(
            id: 'u0',
            uri: _track(0).url,
          ),
        ));
        await rawPlayer.play(PlayRequest());
        timeline.clear();

        // Trigger natural completion at end of queue -> event:completed MUST precede data:playing=false!
        bridge.completed[0] = true;
        await Future<void>.delayed(const Duration(milliseconds: 350));

        final compEventIdx = timeline.indexOf('event:completed');
        final playingFalseIdx = timeline.indexOf('data:playing=false');
        expect(compEventIdx, greaterThanOrEqualTo(0), reason: 'timeline=$timeline');
        expect(playingFalseIdx, greaterThanOrEqualTo(0), reason: 'timeline=$timeline');
        expect(
          compEventIdx,
          lessThan(playingFalseIdx),
          reason:
              'win_just_audio emitted data:playing=false BEFORE event:completed! timeline=$timeline',
        );

        await evSub.cancel();
        await dataSub.cancel();
        await rawPlayer.dispose(DisposeRequest());

        // 2. End-to-end Desktop wave tail auto-resume after >1.6s playback:
        // If playing=false arrives before completed, audio.dart flips _userWantsPlaying=false
        // and refuses to resume when the delayed wave refill finally arrives!
        final bridge2 = _ChaosWinBridge();
        registerWindowsJustAudio(bridge: bridge2);
        final handler = PolyAudioHandler()
          ..debugFetchMoreRetryInterval = const Duration(milliseconds: 120);

        var allowRefill = false;
        Future<List<Track>> delayedWave() async {
          if (!allowRefill) throw const SocketException('slow wave');
          return <Track>[_track(10), _track(11)];
        }

        await handler.playList(
          [_track(0)],
          0,
          more: delayedWave,
          wave: true,
          autoPlay: true,
        );
        // Wait >1.6s so recentTransition grace window expires, then hit queue tail!
        await Future<void>.delayed(const Duration(milliseconds: 1700));
        bridge2.completed[0] = true;
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(handler.player.processingState, ProcessingState.completed);

        // Now delayed wave refill succeeds -> MUST auto-resume onto track 10!
        allowRefill = true;
        await Future<void>.delayed(const Duration(milliseconds: 450));
        expect(handler.tracks.length, greaterThan(1));
        expect(
          handler.player.playing,
          isTrue,
          reason:
              'Desktop win_just_audio event ordering flipped _userWantsPlaying=false at wave tail!',
        );
        expect(handler.current?.id, 'chaos_10');

        await handler.stop();
      },
    );
  });

  group('Chaos B6, B7, B8 & Ticket #59: Crossfade cooldown, Radio retry, Idle skipToPrevious, Spotify switch', () {
    test(
      'crossfade fadeSec > 0 standby prep failure does NOT hammer proxy every 120ms',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()..fadeSec = 4;
        // Local/cached next track exercises standby prep failure + 15s cooldown directly.
        await handler.playList([_track(0), _track(1, source: 'local')], 0);
        final activeP = platform.players.first;
        final activeId = activeP.id;

        // Fail every standby deck load (any player other than the active deck).
        platform.failLoadWhen = (callNo, playerId, idx, pos) {
          if (playerId != activeId) {
            return PlatformException(
              code: 'load_error',
              message: '[poly:timeout] standby failed',
            );
          }
          return null;
        };

        // Drive position inside fadeSec + 4s prep window over 5 ticks (750ms).
        for (var i = 0; i < 5; i++) {
          activeP.emitPositionTick(
            Duration(milliseconds: 173000 + i * 200),
            buffered: const Duration(seconds: 180),
            state: ProcessingStateMessage.ready,
            playing: true,
          );
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }

        final standbyLoads =
            platform.loadLog.where((e) => e.playerId != activeId).length;
        expect(
          standbyLoads,
          1,
          reason:
              'Standby crossfade prep must attempt once and cool down instead of hammering ($standbyLoads loads)!',
        );

        await handler.stop();
      },
    );

    test(
      'Audit #1208: playbackState never drops to idle or playing=false during mid-track error recovery (keeps Android FGS & WakeLock alive)',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()
          ..debugErrorRetryDelays = const <Duration>[
            Duration(milliseconds: 60),
            Duration(milliseconds: 80),
          ];

        await handler.playList([_track(0), _track(1)], 0);
        final activeP = platform.players.first;
        activeP.emitPositionTick(
          const Duration(seconds: 65),
          buffered: const Duration(seconds: 95),
          state: ProcessingStateMessage.ready,
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final observedStates = <AudioProcessingState>[];
        final observedPlaying = <bool>[];
        final sub = handler.playbackState.listen((s) {
          observedStates.add(s.processingState);
          observedPlaying.add(s.playing);
        });

        // Platform emits ExoPlayer idle + pos=0 error mid-track.
        activeP.emitAndroidMidTrackError(
          message: '[poly:timeout] mid-stream stall',
          code: 2004,
          errorIndex: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 550));

        // During recovery, AudioService MUST NEVER see idle or playing=false!
        expect(
          observedStates,
          isNot(contains(AudioProcessingState.idle)),
          reason:
              'Emitting AudioProcessingState.idle kills Android AudioService FGS & WakeLock! states=$observedStates',
        );
        expect(
          observedPlaying,
          isNot(contains(false)),
          reason:
              'Emitting playing=false drops Foreground Service during recovery! playing=$observedPlaying',
        );

        await sub.cancel();

        // Explicit stop() MUST cleanly transition to idle + playing=false!
        await handler.stop();
        expect(handler.playbackState.value.processingState, AudioProcessingState.idle);
        expect(handler.playbackState.value.playing, isFalse);
      },
    );

    test(
      'Chaos A4: Android ExoPlayer source isolation excludes uncached i+1 from initial load and appends once prefetched to disk',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()
          ..debugForceAndroidSourceIsolation = true
          ..debugPrefetchPollInterval = const Duration(milliseconds: 25)
          ..debugPrefetchClientFactory = () => _StubHttpClient((req) async {
                return http.StreamedResponse(
                  const Stream<List<int>>.empty(),
                  204,
                  headers: const {'x-poly-prefetch': 'disk'},
                );
              });

        OfflineManager.instance.unmeteredWifiOverride = () async => true;
        await handler.playList([_track(0), _track(1), _track(2)], 0);

        // Initial ExoPlayer load MUST contain ONLY track 0 (sourceCount == 1),
        // keeping uncached track 1 isolated so its proxy/network failure cannot abort track 0!
        expect(platform.loadLog.first.sourceCount, 1);

        // Once track 0 has >=25s buffered ahead, prefetch caches track 1 and appends it!
        platform.players.first.emitPositionTick(
          const Duration(seconds: 5),
          buffered: const Duration(seconds: 35),
          state: ProcessingStateMessage.ready,
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 220));
        expect(
          platform.concatenatingInsertCount,
          greaterThanOrEqualTo(1),
          reason: 'Expected cached i+1 to be appended via concatenatingInsertAll',
        );

        await handler.stop();
      },
    );

    test(
      'normal radio (!isWave && _more == null) retries failed _radio() refill automatically',
      () async {
        final bridge = _ChaosWinBridge();
        registerWindowsJustAudio(bridge: bridge);
        final handler = PolyAudioHandler()
          ..debugFetchMoreRetryInterval = const Duration(milliseconds: 100);

        fakeCore.failRelated = true;
        fakeCore.relatedTracks = <Track>[_track(10), _track(11)];

        // Start a normal non-wave queue (wave: false, more: null) with 2 tracks.
        await handler.playList(
          [_track(0), _track(1)],
          0,
          wave: false,
          more: null,
          autoPlay: false,
        );
        expect(fakeCore.relatedCalls, greaterThanOrEqualTo(1));
        expect(handler.tracks.length, 2);

        // Network recovers while paused — radio retry timer MUST refill queue!
        final callsBefore = fakeCore.relatedCalls;
        fakeCore.failRelated = false;
        await Future<void>.delayed(const Duration(milliseconds: 350));

        expect(
          fakeCore.relatedCalls,
          greaterThan(callsBefore),
          reason: 'Normal radio (!isWave && _more == null) never retried failed refill!',
        );
        expect(handler.tracks.length, greaterThan(2));

        await handler.stop();
      },
    );

    test(
      'skipToPrevious() from ProcessingState.idle reloads previous track instead of no-oping',
      () async {
        final bridge = _ChaosWinBridge();
        registerWindowsJustAudio(bridge: bridge);
        final handler = PolyAudioHandler();

        await handler.playList([_track(0), _track(1)], 1);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(handler.current?.id, 'chaos_1');

        // Force track 1 into idle via load error on reload/seek.
        bridge.failLoad = (deck, url, _) =>
            url.contains(_hex('chaos_1')) ? '[poly:source_down] 503' : null;
        await handler.playList([_track(0), _track(1)], 1);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(handler.player.processingState, ProcessingState.idle);

        // Now recover and call skipToPrevious() from idle!
        bridge.failLoad = null;
        await handler.skipToPrevious();
        await Future<void>.delayed(const Duration(milliseconds: 100));

        expect(
          handler.current?.id,
          'chaos_0',
          reason: 'skipToPrevious() from idle was a silent no-op!',
        );
        expect(handler.player.processingState, ProcessingState.ready);

        await handler.stop();
      },
    );

    test(
      'Ticket #59: alternativeProvidersForSource excludes metadata-only spotify from audio replacement providers',
      () {
        expect(
          alternativeProvidersForSource('youtube'),
          isNot(contains('spotify')),
          reason:
              'Spotify is metadata-only and re-resolves via substitute() back to YouTube!',
        );
        expect(
          alternativeProvidersForSource('soundcloud'),
          isNot(contains('spotify')),
        );
      },
    );

    test(
      'Review #1223-1: PolyPlayerView.pause() during mid-track error recovery cancels retry and clears playbackState playing/buffering',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()
          ..debugErrorRetryDelays = const <Duration>[
            Duration(milliseconds: 120),
          ];

        await handler.playList([_track(0), _track(1)], 0);
        final activeP = platform.players.first;
        activeP.emitPositionTick(
          const Duration(seconds: 50),
          buffered: const Duration(seconds: 80),
          state: ProcessingStateMessage.ready,
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));

        // Emit transient error -> starts settle/retry timers while keeping FGS alive.
        activeP.emitAndroidMidTrackError(
          message: '[poly:timeout] mid-stream stall',
          code: 2004,
          errorIndex: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(handler.playbackState.value.playing, isTrue);

        final loadsBeforePause = platform.loadLog.length;

        // Pause via PolyPlayerView (the path used by together.dart & player controls)!
        await handler.player.pause();
        expect(handler.playbackState.value.playing, isFalse);
        expect(
          handler.playbackState.value.processingState,
          AudioProcessingState.idle,
        );

        // Wait past settle + retry timers: retry MUST NOT fire or auto-resume!
        await Future<void>.delayed(const Duration(milliseconds: 520));
        expect(platform.loadLog.length, loadsBeforePause);
        expect(handler.player.playing, isFalse);
        expect(handler.playbackState.value.playing, isFalse);

        await handler.stop();
      },
    );

    test(
      'Review #1223-2: Android A4 source isolation + LoopMode.all advances across uncached tracks, wraps to 0, and supports skipToPrevious() wrap',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()
          ..debugForceAndroidSourceIsolation = true;
        // Disable auto-prefetch so tracks[1] & tracks[2] remain uncached.
        nextTrackPrefetchMode.value = NextTrackPrefetchMode.off;

        await handler.playList([_track(0), _track(1), _track(2)], 0);
        final activeP = platform.players.first;
        expect(platform.loadLog.first.sourceCount, 1);

        // Enable RepeatAll (`cycleRepeat`: off -> all).
        await handler.cycleRepeat();
        expect(handler.player.loopMode, LoopMode.all);
        // Physical ExoPlayer deck MUST stay at LoopMode.off while partial so T0 completes!
        expect(activeP.lastLoopMode, LoopModeMessage.off);
        // hasPrevious MUST be true at index 0 under RepeatAll even while ready!
        expect(handler.player.hasPrevious, isTrue);
        expect(handler.player.hasNext, isTrue);

        // T0 completes -> must advance to uncached T1!
        activeP.emitPositionTick(
          const Duration(seconds: 180),
          state: ProcessingStateMessage.completed,
          playing: false,
          currentIndex: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(handler.player.currentIndex, 1);
        expect(handler.current?.id, 'chaos_1');

        // T1 completes -> must advance to uncached T2!
        activeP.emitPositionTick(
          const Duration(seconds: 180),
          state: ProcessingStateMessage.completed,
          playing: false,
          currentIndex: 1,
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(handler.player.currentIndex, 2);
        expect(handler.current?.id, 'chaos_2');

        // T2 completes -> must wrap cleanly back to T0!
        activeP.emitPositionTick(
          const Duration(seconds: 180),
          state: ProcessingStateMessage.completed,
          playing: false,
          currentIndex: 2,
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(handler.player.currentIndex, 0);
        expect(handler.current?.id, 'chaos_0');

        // skipToPrevious() from T0 (at <=3s) under RepeatAll MUST wrap to T2!
        activeP.emitPositionTick(
          const Duration(seconds: 1),
          state: ProcessingStateMessage.ready,
          playing: true,
          currentIndex: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await handler.skipToPrevious();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(handler.player.currentIndex, 2);
        expect(handler.current?.id, 'chaos_2');

        nextTrackPrefetchMode.value = NextTrackPrefetchMode.always;
        await handler.stop();
      },
    );

    test(
      'Review #1223-3: explicit skipToQueueItem(same) clears stale high-water pos & play() from idle keeps saved error resume pos',
      () async {
        final platform = _AndroidExoSimPlatform();
        JustAudioPlatform.instance = platform;

        final handler = PolyAudioHandler()
          ..debugErrorRetryDelays = const <Duration>[
            Duration(milliseconds: 40),
          ];

        await handler.playList([_track(0), _track(1)], 0);
        final activeP = platform.players.first;
        activeP.emitPositionTick(
          const Duration(seconds: 83),
          buffered: const Duration(seconds: 110),
          state: ProcessingStateMessage.ready,
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));

        // 1. User explicitly restarts the SAME track (index 0) -> resets high-water to 0!
        await handler.skipToQueueItem(0);
        await Future<void>.delayed(const Duration(milliseconds: 40));

        // Emit error right after restart -> retry MUST start near 0:00, NOT jump back to 83s!
        activeP.emitAndroidMidTrackError(
          message: '[poly:timeout] glitch after restart',
          code: 2004,
          errorIndex: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(platform.loadLog.length, greaterThanOrEqualTo(2));
        expect(
          platform.loadLog.last.initialPosition ?? Duration.zero,
          lessThan(const Duration(seconds: 5)),
          reason:
              'Same-track skipToQueueItem(0) left stale 83s high-water pos! loads=${platform.loadLog}',
        );

        // 2. Play forward to 77s on the newly reloaded platform player, hit error
        // leaving player idle while settling, then manually tap play() -> MUST
        // reload at >=75s (NOT wipe saved pos before reading)!
        final activeP2 = platform.players.last;
        activeP2.emitPositionTick(
          const Duration(seconds: 77),
          buffered: const Duration(seconds: 100),
          state: ProcessingStateMessage.ready,
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        activeP2.emitAndroidMidTrackError(
          message: '[poly:timeout] mid-stream idle',
          code: 2004,
          errorIndex: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(handler.player.processingState, ProcessingState.idle);

        await handler.play();
        expect(
          platform.loadLog.last.initialPosition ?? Duration.zero,
          greaterThanOrEqualTo(const Duration(seconds: 75)),
          reason:
              'play() from idle wiped _savedErrorResumePos before computing resumePos! loads=${platform.loadLog}',
        );

        await handler.stop();
      },
    );
  });
}
