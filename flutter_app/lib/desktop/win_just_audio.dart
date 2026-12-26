import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import '../anim_settings.dart' show isReducedMotion;
import '../src/rust/api/win_audio.dart' as rust_win;
import 'win_platform_service.dart' show WinPlatformService;

/// Snapshot of a native Windows WASAPI deck returned by [WinAudioBridge.poll].
class WinAudioDeckSnapshot {
  const WinAudioDeckSnapshot({
    required this.playing,
    required this.completed,
    required this.loading,
    required this.positionSec,
    required this.durationSec,
    this.error,
  });

  final bool playing;
  final bool completed;
  final bool loading;
  final double positionSec;
  final double durationSec;
  final String? error;
}

/// Abstraction over the FRB v2 `win_audio` API so tests can inject a fake/dry-run bridge.
abstract class WinAudioBridge {
  Future<double> load(int deck, String urlOrPath, double initialPosSec);
  Future<void> play(int deck);
  Future<void> pause(int deck);
  Future<void> stop(int deck);
  Future<void> seek(int deck, double positionSec);
  Future<void> setVolume(int deck, double volume);
  Future<void> setSpeed(int deck, double speed);
  Future<void> setEq(int deck, double bassDb, double midDb, double trebleDb);
  Future<WinAudioDeckSnapshot> poll(int deck);
}

class _RustWinAudioBridge implements WinAudioBridge {
  const _RustWinAudioBridge();

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) =>
      rust_win.winAudioLoad(
        deck: deck,
        urlOrPath: urlOrPath,
        initialPosSec: initialPosSec,
      );

  @override
  Future<void> play(int deck) => rust_win.winAudioPlay(deck: deck);

  @override
  Future<void> pause(int deck) => rust_win.winAudioPause(deck: deck);

  @override
  Future<void> stop(int deck) => rust_win.winAudioStop(deck: deck);

  @override
  Future<void> seek(int deck, double positionSec) =>
      rust_win.winAudioSeek(deck: deck, positionSec: positionSec);

  @override
  Future<void> setVolume(int deck, double volume) =>
      rust_win.winAudioSetVolume(deck: deck, volume: volume);

  @override
  Future<void> setSpeed(int deck, double speed) =>
      rust_win.winAudioSetSpeed(deck: deck, speed: speed);

  @override
  Future<void> setEq(int deck, double bassDb, double midDb, double trebleDb) =>
      rust_win.winAudioSetEq(
        deck: deck,
        bassDb: bassDb,
        midDb: midDb,
        trebleDb: trebleDb,
      );

  @override
  Future<WinAudioDeckSnapshot> poll(int deck) async {
    final s = await rust_win.winAudioPoll(deck: deck);
    return WinAudioDeckSnapshot(
      playing: s.playing,
      completed: s.completed,
      loading: s.loading,
      positionSec: s.positionSec,
      durationSec: s.durationSec,
      error: s.error,
    );
  }
}

class _DryRunDeck {
  bool playing = false;
  bool completed = false;
  double positionSec = 0.0;
  double durationSec = 180.0;
  double volume = 1.0;
  double speed = 1.0;
}

class _DryRunWinAudioBridge implements WinAudioBridge {
  final List<_DryRunDeck> _decks = [_DryRunDeck(), _DryRunDeck()];

  _DryRunDeck _d(int deck) => _decks[deck.clamp(0, 1)];

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) async {
    final d = _d(deck);
    d.playing = false;
    d.completed = false;
    d.positionSec = initialPosSec;
    return d.durationSec;
  }

  @override
  Future<void> play(int deck) async {
    final d = _d(deck);
    d.playing = true;
    d.completed = false;
  }

  @override
  Future<void> pause(int deck) async {
    _d(deck).playing = false;
  }

  @override
  Future<void> stop(int deck) async {
    final d = _d(deck);
    d.playing = false;
    d.completed = false;
    d.positionSec = 0.0;
  }

  @override
  Future<void> seek(int deck, double positionSec) async {
    final d = _d(deck);
    d.positionSec = math.max(0.0, positionSec);
    d.completed = false;
  }

  @override
  Future<void> setVolume(int deck, double volume) async {
    _d(deck).volume = volume;
  }

  @override
  Future<void> setSpeed(int deck, double speed) async {
    _d(deck).speed = speed;
  }

  @override
  Future<void> setEq(int deck, double bassDb, double midDb, double trebleDb) async {}

  @override
  Future<WinAudioDeckSnapshot> poll(int deck) async {
    final d = _d(deck);
    return WinAudioDeckSnapshot(
      playing: d.playing,
      completed: d.completed,
      loading: false,
      positionSec: d.positionSec,
      durationSec: d.durationSec,
    );
  }
}

/// Registers [WindowsRustJustAudioPlatform] as the active [JustAudioPlatform].
///
/// Pass [bridge] or `dryRun: true` in unit tests where `RustLib` is not initialized.
void registerWindowsJustAudio({WinAudioBridge? bridge, bool dryRun = false}) {
  JustAudioPlatform.instance = WindowsRustJustAudioPlatform(
    bridge: bridge,
    dryRun: dryRun,
  );
}

/// `just_audio` platform implementation backed by Poly Music's Rust WASAPI dual-deck engine.
class WindowsRustJustAudioPlatform extends JustAudioPlatform {
  WindowsRustJustAudioPlatform({WinAudioBridge? bridge, bool dryRun = false})
      : _bridge = bridge ??
            (dryRun ? _DryRunWinAudioBridge() : const _RustWinAudioBridge());

  final WinAudioBridge _bridge;
  final Map<String, _WindowsAudioPlayer> _players = {};
  final List<Set<String>> _slotOwners = [<String>{}, <String>{}];

  int _allocateSlot(String playerId) {
    for (var s = 0; s < _slotOwners.length; s++) {
      if (_slotOwners[s].isEmpty) {
        _slotOwners[s].add(playerId);
        return s;
      }
    }
    _slotOwners[1].add(playerId);
    return 1;
  }

  bool _releaseSlot(int slot, String playerId) {
    final owners = _slotOwners[slot.clamp(0, 1)];
    owners.remove(playerId);
    return owners.isEmpty;
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final prev = _players.remove(request.id);
    if (prev != null) {
      final lastOwner = _releaseSlot(prev.slot, request.id);
      await prev._disposeInternal(stopHardware: lastOwner);
    }
    final slot = _allocateSlot(request.id);
    final player = _WindowsAudioPlayer(
      id: request.id,
      slot: slot,
      bridge: _bridge,
      initialEffects: request.androidAudioEffects,
    );
    _players[request.id] = player;
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async {
    final player = _players.remove(request.id);
    if (player != null) {
      final lastOwner = _releaseSlot(player.slot, request.id);
      await player._disposeInternal(stopHardware: lastOwner);
    }
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async {
    final list = _players.values.toList();
    _players.clear();
    for (final owners in _slotOwners) {
      owners.clear();
    }
    final stoppedSlots = <int>{};
    for (final p in list) {
      final stopHardware = stoppedSlots.add(p.slot);
      await p._disposeInternal(stopHardware: stopHardware);
    }
    return DisposeAllPlayersResponse();
  }
}

class _QueueEntry {
  const _QueueEntry({
    this.uri,
    this.clipStart,
    this.clipEnd,
    this.fixedDuration,
  });

  final String? uri;
  final Duration? clipStart;
  final Duration? clipEnd;
  final Duration? fixedDuration;
}

class _WindowsAudioPlayer extends AudioPlayerPlatform {
  _WindowsAudioPlayer({
    required String id,
    required this.slot,
    required this._bridge,
    List<AudioEffectMessage> initialEffects = const [],
  }) : super(id) {
    for (final eff in initialEffects) {
      if (eff is AndroidEqualizerMessage) {
        _eqEnabled = eff.enabled;
      } else if (eff is AndroidLoudnessEnhancerMessage) {
        _loudEnabled = eff.enabled;
        _loudGainDb = eff.targetGain;
        if (_loudEnabled && _loudGainDb != 0.0) {
          _initialVolumeDirty = true;
        }
      }
    }
  }

  Duration get _pollInterval {
    final win = WinPlatformService.instance;
    if (!win.isWindowVisible) return const Duration(milliseconds: 400);
    if (!win.windowFocused.value) return const Duration(milliseconds: 250);
    return Duration(milliseconds: isReducedMotion ? 250 : 200);
  }
  Duration? _activePollInterval;
  static const List<double> _bandCentersHz = [100.0, 1000.0, 8000.0];
  static const List<(double, double)> _bandBoundsHz = [
    (80.0, 250.0),
    (500.0, 2000.0),
    (4000.0, 12000.0),
  ];

  final int slot;
  final WinAudioBridge _bridge;

  final _eventCtrl = StreamController<PlaybackEventMessage>.broadcast();
  final _dataCtrl = StreamController<PlayerDataMessage>.broadcast();

  final List<_QueueEntry> _queue = [];
  List<int> _shuffleOrder = [];
  int? _currentIndex;
  LoopModeMessage _loopMode = LoopModeMessage.off;
  ShuffleModeMessage _shuffleMode = ShuffleModeMessage.none;

  ProcessingStateMessage _processingState = ProcessingStateMessage.idle;
  bool _playing = false;
  Duration _position = Duration.zero;
  Duration? _duration;
  DateTime _lastEventTime = DateTime.now();
  DateTime _lastPlayCmdTime = DateTime.fromMillisecondsSinceEpoch(0);

  double _volume = 1.0;
  double _speed = 1.0;
  bool _loudEnabled = false;
  double _loudGainDb = 0.0;
  bool _initialVolumeDirty = false;

  bool _eqEnabled = true;
  final List<double> _bandGains = [0.0, 0.0, 0.0];

  Timer? _pollTimer;
  bool _pollInFlight = false;
  bool _bridgeEngaged = false;
  bool _disposed = false;
  int _loadGen = 0;
  int _inFlightLoadGen = -1;
  Duration? _pendingSeekPos;
  int _completedForGen = -1;
  String? _lastPolledError;

  bool get _isLoadInFlight =>
      _inFlightLoadGen != -1 && _inFlightLoadGen == _loadGen;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _eventCtrl.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _dataCtrl.stream;

  static String _normalizeUriForRust(String raw) {
    final parsed = Uri.tryParse(raw);
    if (parsed != null && parsed.scheme == 'file') {
      return parsed.toFilePath(
        windows: !kIsWeb && defaultTargetPlatform == TargetPlatform.windows,
      );
    }
    return raw;
  }

  List<_QueueEntry> _unpackSources(AudioSourceMessage msg) {
    if (msg is ConcatenatingAudioSourceMessage) {
      return [for (final c in msg.children) ..._unpackSources(c)];
    }
    if (msg is LoopingAudioSourceMessage) {
      final inner = _unpackSources(msg.child);
      if (msg.count <= 0 || inner.isEmpty) return const [];
      return [for (var i = 0; i < msg.count; i++) ...inner];
    }
    if (msg is ClippingAudioSourceMessage) {
      return [
        _QueueEntry(
          uri: msg.child.uri,
          clipStart: msg.start,
          clipEnd: msg.end,
        ),
      ];
    }
    if (msg is SilenceAudioSourceMessage) {
      return [
        _QueueEntry(
          uri: null,
          fixedDuration: msg.duration,
        ),
      ];
    }
    if (msg is UriAudioSourceMessage) {
      return [_QueueEntry(uri: msg.uri)];
    }
    return const [];
  }

  void _emitEvent({
    int? errorCode,
    String? errorMessage,
  }) {
    if (_disposed || _eventCtrl.isClosed) return;
    _lastEventTime = DateTime.now();
    _eventCtrl.add(PlaybackEventMessage(
      processingState: _processingState,
      updateTime: _lastEventTime,
      updatePosition: _position,
      bufferedPosition: _duration ?? _position,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _currentIndex,
      androidAudioSessionId: null,
      errorCode: errorCode,
      errorMessage: errorMessage,
    ));
  }

  void _emitData({
    bool? playing,
    double? volume,
    double? speed,
    LoopModeMessage? loopMode,
    ShuffleModeMessage? shuffleMode,
  }) {
    if (_disposed || _dataCtrl.isClosed) return;
    _dataCtrl.add(PlayerDataMessage(
      playing: playing,
      volume: volume,
      speed: speed,
      loopMode: loopMode,
      shuffleMode: shuffleMode,
    ));
  }

  Future<void> _applyEffectiveVolume() async {
    if (_disposed) return;
    _initialVolumeDirty = false;
    final gainFactor = _loudEnabled ? math.pow(10.0, _loudGainDb / 20.0).toDouble() : 1.0;
    final effective = (_volume * gainFactor).clamp(0.0, 1.5);
    _bridgeEngaged = true;
    try {
      await _bridge.setVolume(slot, effective);
    } catch (_) {}
  }

  Future<void> _applyEq() async {
    if (_disposed) return;
    _bridgeEngaged = true;
    final bass = _eqEnabled ? _bandGains[0] : 0.0;
    final mid = _eqEnabled ? _bandGains[1] : 0.0;
    final treble = _eqEnabled ? _bandGains[2] : 0.0;
    try {
      await _bridge.setEq(slot, bass, mid, treble);
    } catch (_) {}
  }

  Future<void> _applySpeed() async {
    if (_disposed) return;
    _bridgeEngaged = true;
    try {
      await _bridge.setSpeed(slot, _speed);
    } catch (_) {}
  }

  Duration? _resolveEntryDuration(_QueueEntry entry, double rawDurSec) {
    if (entry.clipEnd != null) {
      final start = entry.clipStart ?? Duration.zero;
      final span = entry.clipEnd! - start;
      return span.isNegative ? Duration.zero : span;
    }
    if (entry.fixedDuration != null) return entry.fixedDuration;
    if (rawDurSec > 0.0 && rawDurSec.isFinite) {
      final total = Duration(milliseconds: (rawDurSec * 1000).round());
      final start = entry.clipStart ?? Duration.zero;
      final span = total - start;
      return span.isNegative ? Duration.zero : span;
    }
    return null;
  }

  Future<Duration?> _loadIndex(
    int index, {
    required Duration initialPosition,
    required int gen,
    bool resumeIfPlaying = false,
  }) async {
    if (_disposed || gen != _loadGen || index < 0 || index >= _queue.length) {
      return null;
    }
    final entry = _queue[index];
    final startOffset = entry.clipStart ?? Duration.zero;
    final safePos = initialPosition.isNegative ? Duration.zero : initialPosition;

    if (entry.uri == null) {
      _stopPolling();
      _duration = entry.fixedDuration ?? Duration.zero;
      _position = safePos;
      _completedForGen = -1;
      _lastPolledError = null;
      _processingState = ProcessingStateMessage.ready;
      _emitEvent();
      return _duration;
    }

    final pathOrUrl = _normalizeUriForRust(entry.uri!);
    final initialSec = (startOffset + safePos).inMicroseconds / 1000000.0;
    _bridgeEngaged = true;
    _inFlightLoadGen = gen;
    _pendingSeekPos = null;
    final double rawDurSec;
    try {
      rawDurSec = await _bridge.load(slot, pathOrUrl, initialSec);
    } finally {
      if (_inFlightLoadGen == gen) _inFlightLoadGen = -1;
    }
    if (_disposed || gen != _loadGen) {
      throw PlatformException(code: 'abort', message: 'Loading interrupted');
    }

    // Rust `AudioCmd::Load` already applies stored `DECK_PARAMS[deck]`
    // (volume, speed, EQ); only flush initial non-default loudness once if needed.
    if (_initialVolumeDirty) {
      await _applyEffectiveVolume();
      if (_disposed || gen != _loadGen) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
    }

    _duration = _resolveEntryDuration(entry, rawDurSec);
    var effectivePos = safePos;
    final pendingSeek = _pendingSeekPos;
    _pendingSeekPos = null;
    if (pendingSeek != null) {
      var clamped = pendingSeek.isNegative ? Duration.zero : pendingSeek;
      if (_duration != null && clamped > _duration!) clamped = _duration!;
      final seekSec = (startOffset + clamped).inMicroseconds / 1000000.0;
      await _bridge.seek(slot, seekSec);
      if (_disposed || gen != _loadGen) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
      effectivePos = clamped;
    }
    _position = effectivePos;
    _completedForGen = -1;
    _lastPolledError = null;
    _processingState = ProcessingStateMessage.ready;

    if (_playing) {
      _lastPlayCmdTime = DateTime.now();
      await _bridge.play(slot);
      if (_disposed || gen != _loadGen) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
    }

    _emitEvent();
    if (_playing ||
        _processingState == ProcessingStateMessage.loading ||
        _processingState == ProcessingStateMessage.buffering) {
      _startPolling();
    }
    return _duration;
  }

  void _startPolling() {
    if (_disposed) return;
    final target = _pollInterval;
    if (_pollTimer != null && _activePollInterval == target) return;
    _pollTimer?.cancel();
    _activePollInterval = target;
    _pollTimer = Timer.periodic(target, (_) {
      unawaited(_pollTick());
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _activePollInterval = null;
  }

  Duration _projectedPosition() {
    if (!_playing || _processingState != ProcessingStateMessage.ready) {
      return _position;
    }
    final elapsedUs = DateTime.now().difference(_lastEventTime).inMicroseconds;
    final projected = _position + Duration(microseconds: (elapsedUs * _speed).round());
    if (_duration != null && projected > _duration!) return _duration!;
    return projected;
  }

  Future<void> _pollTick() async {
    if (_disposed ||
        _pollInFlight ||
        _processingState == ProcessingStateMessage.idle ||
        _currentIndex == null ||
        _currentIndex! >= _queue.length) {
      return;
    }
    final entry = _queue[_currentIndex!];
    if (entry.uri == null) {
      _stopPolling();
      return;
    }

    _pollInFlight = true;
    final gen = _loadGen;
    try {
      final st = await _bridge.poll(slot);
      if (_disposed || gen != _loadGen || _currentIndex == null || _currentIndex! >= _queue.length) {
        return;
      }

      if (st.error != null && st.error!.isNotEmpty && st.error != _lastPolledError) {
        _lastPolledError = st.error;
        if (_processingState == ProcessingStateMessage.loading ||
            _processingState == ProcessingStateMessage.buffering) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: st.error);
          return;
        }
        _emitEvent(errorCode: 1, errorMessage: st.error);
      }

      final startOffset = entry.clipStart ?? Duration.zero;
      final rawPos = Duration(
        milliseconds: (math.max(0.0, st.positionSec) * 1000).round(),
      );
      var relPos = rawPos - startOffset;
      if (relPos.isNegative) relPos = Duration.zero;

      final clipDone = entry.clipEnd != null && rawPos >= entry.clipEnd!;
      if ((st.completed || clipDone) && _completedForGen != gen) {
        _completedForGen = gen;
        await _handleTrackCompleted(gen);
        return;
      }

      final nextDur = _resolveEntryDuration(entry, st.durationSec);
      final durChanged = nextDur != null && nextDur != _duration;
      if (durChanged) _duration = nextDur;

      var nextState = _processingState;
      if (st.loading && _playing) {
        nextState = ProcessingStateMessage.buffering;
      } else if (!st.loading &&
          _processingState == ProcessingStateMessage.buffering) {
        nextState = ProcessingStateMessage.ready;
      }
      final stateChanged = nextState != _processingState;
      _processingState = nextState;

      // Sync unexpected playing transitions only after recent play/pause commands settle.
      if (st.playing != _playing &&
          DateTime.now().difference(_lastPlayCmdTime).inMilliseconds > 450 &&
          _processingState == ProcessingStateMessage.ready &&
          !st.loading) {
        _playing = st.playing;
        _position = relPos;
        _emitData(playing: _playing);
        _emitEvent();
        return;
      }

      final driftMs = (relPos - _projectedPosition()).abs().inMilliseconds;
      if (stateChanged || durChanged || driftMs > 350) {
        _position = relPos;
        _emitEvent();
      }
      if (!_playing &&
          _processingState == ProcessingStateMessage.ready &&
          !st.loading) {
        _stopPolling();
      }
    } catch (_) {
      // Ignore transient poll errors; next tick retries cleanly.
    } finally {
      _pollInFlight = false;
      if (!_disposed &&
          _pollTimer != null &&
          _activePollInterval != _pollInterval) {
        _startPolling();
      }
    }
  }

  int? _resolveNextIndex() {
    if (_queue.isEmpty || _currentIndex == null) return null;
    if (_shuffleMode == ShuffleModeMessage.all &&
        _shuffleOrder.length == _queue.length) {
      final pos = _shuffleOrder.indexOf(_currentIndex!);
      if (pos >= 0 && pos + 1 < _shuffleOrder.length) {
        return _shuffleOrder[pos + 1];
      }
      if (_loopMode == LoopModeMessage.all) {
        return _shuffleOrder.first;
      }
      return null;
    }
    if (_currentIndex! + 1 < _queue.length) {
      return _currentIndex! + 1;
    }
    if (_loopMode == LoopModeMessage.all) {
      return 0;
    }
    return null;
  }

  Future<void> _handleTrackCompleted(int gen) async {
    if (_disposed || gen != _loadGen || _currentIndex == null) return;

    if (_loopMode == LoopModeMessage.one && _currentIndex! < _queue.length) {
      final entry = _queue[_currentIndex!];
      final startSec = (entry.clipStart ?? Duration.zero).inMicroseconds / 1000000.0;
      _playing = true;
      _lastPlayCmdTime = DateTime.now();
      try {
        await _bridge.seek(slot, startSec);
        await _bridge.play(slot);
        if (_disposed || gen != _loadGen) return;
        final after = await _bridge.poll(slot);
        if (_disposed || gen != _loadGen) return;
        if (after.completed && entry.uri != null) {
          await _loadIndex(
            _currentIndex!,
            initialPosition: Duration.zero,
            gen: gen,
            resumeIfPlaying: true,
          );
          return;
        }
        _position = Duration.zero;
        _processingState = ProcessingStateMessage.ready;
        _completedForGen = -1;
        _emitEvent();
      } on PlatformException catch (e) {
        if (e.code != 'abort' && !_disposed && gen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.message ?? e.toString());
        }
      } catch (e) {
        if (!_disposed && gen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.toString());
        }
      }
      return;
    }

    final nextIdx = _resolveNextIndex();
    if (nextIdx != null) {
      final nextGen = ++_loadGen;
      _currentIndex = nextIdx;
      _position = Duration.zero;
      _duration = null;
      _processingState = ProcessingStateMessage.buffering;
      _playing = true;
      _lastPlayCmdTime = DateTime.now();
      _emitEvent();
      try {
        await _loadIndex(
          nextIdx,
          initialPosition: Duration.zero,
          gen: nextGen,
          resumeIfPlaying: true,
        );
      } on PlatformException catch (e) {
        if (e.code != 'abort' && !_disposed && nextGen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.message ?? e.toString());
        }
      } catch (e) {
        if (!_disposed && nextGen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.toString());
        }
      }
      return;
    }

    _playing = false;
    _processingState = ProcessingStateMessage.completed;
    _stopPolling();
    if (_duration != null) {
      _position = _duration!;
    }
    if (_bridgeEngaged) {
      try {
        await _bridge.pause(slot);
      } catch (_) {}
    }
    if (_disposed || gen != _loadGen) return;
    _emitData(playing: false);
    _emitEvent();
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final gen = ++_loadGen;
    _queue
      ..clear()
      ..addAll(_unpackSources(request.audioSourceMessage));
    if (request.audioSourceMessage is ConcatenatingAudioSourceMessage) {
      _shuffleOrder = List<int>.of(
        (request.audioSourceMessage as ConcatenatingAudioSourceMessage).shuffleOrder,
      );
    } else {
      _shuffleOrder = List<int>.generate(_queue.length, (i) => i);
    }

    if (_queue.isEmpty) {
      _stopPolling();
      _currentIndex = null;
      _position = Duration.zero;
      _duration = null;
      _processingState = ProcessingStateMessage.idle;
      if (_bridgeEngaged) {
        try {
          await _bridge.stop(slot);
        } catch (_) {}
      }
      _emitEvent();
      return LoadResponse(duration: null);
    }

    final targetIdx = (request.initialIndex ?? 0).clamp(0, _queue.length - 1);
    final initialPos = request.initialPosition ?? Duration.zero;
    _currentIndex = targetIdx;
    _position = initialPos;
    _duration = null;
    _processingState = ProcessingStateMessage.loading;
    _emitEvent();

    try {
      final dur = await _loadIndex(
        targetIdx,
        initialPosition: initialPos,
        gen: gen,
        resumeIfPlaying: _playing,
      );
      return LoadResponse(duration: dur);
    } on PlatformException catch (e) {
      if (e.code == 'abort') rethrow;
      if (_disposed || gen != _loadGen) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
      _processingState = ProcessingStateMessage.idle;
      _playing = false;
      _stopPolling();
      _emitData(playing: false);
      _emitEvent(errorCode: 1, errorMessage: e.message ?? e.toString());
      rethrow;
    } catch (e) {
      if (_disposed || gen != _loadGen) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
      _processingState = ProcessingStateMessage.idle;
      _playing = false;
      _stopPolling();
      _emitData(playing: false);
      _emitEvent(errorCode: 1, errorMessage: e.toString());
      throw PlatformException(
        code: 'load_error',
        message: e.toString(),
        details: <String, dynamic>{'index': _currentIndex},
      );
    }
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    if (_disposed) return PlayResponse();
    final changed = !_playing;
    _playing = true;
    _lastPlayCmdTime = DateTime.now();
    if (changed) _emitData(playing: true);

    if (_processingState == ProcessingStateMessage.completed &&
        _currentIndex != null &&
        _currentIndex! < _queue.length) {
      final gen = ++_loadGen;
      try {
        await _loadIndex(
          _currentIndex!,
          initialPosition: Duration.zero,
          gen: gen,
          resumeIfPlaying: true,
        );
      } on PlatformException catch (e) {
        if (e.code != 'abort' && !_disposed && gen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.message ?? e.toString());
        }
      } catch (e) {
        if (!_disposed && gen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.toString());
        }
      }
      return PlayResponse();
    }

    if (_isLoadInFlight) {
      // `_loadIndex` is still downloading/opening the track and will call
      // `_bridge.play(slot)` as soon as Rust finishes loading (calling
      // `_bridge.play` now fails with `no track loaded`).
      _emitEvent();
      return PlayResponse();
    }

    if (_processingState == ProcessingStateMessage.ready ||
        _processingState == ProcessingStateMessage.buffering) {
      final hasNativeUri = _currentIndex != null &&
          _currentIndex! < _queue.length &&
          _queue[_currentIndex!].uri != null;
      if (hasNativeUri) {
        _bridgeEngaged = true;
        try {
          await _bridge.play(slot);
        } catch (e) {
          _emitEvent(errorCode: 1, errorMessage: e.toString());
        }
      }
      _emitEvent();
      if (hasNativeUri) {
        _startPolling();
      } else {
        _stopPolling();
      }
    }
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    if (_disposed) return PauseResponse();
    final changed = _playing;
    _playing = false;
    _lastPlayCmdTime = DateTime.now();
    _stopPolling();
    if (_isLoadInFlight) {
      if (changed) _emitData(playing: false);
      _emitEvent();
      return PauseResponse();
    }

    if (_processingState == ProcessingStateMessage.ready ||
        _processingState == ProcessingStateMessage.buffering) {
      _position = _projectedPosition();
      _bridgeEngaged = true;
      try {
        await _bridge.pause(slot);
      } catch (_) {}
      _emitEvent();
    }
    if (changed) _emitData(playing: false);
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async {
    _volume = request.volume.clamp(0.0, 1.0);
    await _applyEffectiveVolume();
    return SetVolumeResponse();
  }

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    if (_processingState == ProcessingStateMessage.ready) {
      _position = _projectedPosition();
      _lastEventTime = DateTime.now();
    }
    _speed = request.speed.clamp(0.25, 4.0);
    await _applySpeed();
    return SetSpeedResponse();
  }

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
    _loopMode = request.loopMode;
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async {
    _shuffleMode = request.shuffleMode;
    return SetShuffleModeResponse();
  }

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async {
    if (request.audioSourceMessage is ConcatenatingAudioSourceMessage) {
      _shuffleOrder = List<int>.of(
        (request.audioSourceMessage as ConcatenatingAudioSourceMessage).shuffleOrder,
      );
    }
    return SetShuffleOrderResponse();
  }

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
  Future<SeekResponse> seek(SeekRequest request) async {
    if (_disposed || _queue.isEmpty) return SeekResponse();

    final targetIndex = request.index;
    final switchingIndex = targetIndex != null && targetIndex != _currentIndex;

    if (switchingIndex) {
      if (targetIndex < 0 || targetIndex >= _queue.length) {
        return SeekResponse();
      }
      final gen = ++_loadGen;
      final targetPos = request.position ?? Duration.zero;
      _currentIndex = targetIndex;
      _position = targetPos;
      _duration = null;
      // Use buffering (not loading) so rapid skip presses are not dropped by just_audio.
      _processingState = ProcessingStateMessage.buffering;
      _emitEvent();
      try {
        await _loadIndex(
          targetIndex,
          initialPosition: targetPos,
          gen: gen,
          resumeIfPlaying: _playing,
        );
      } on PlatformException catch (e) {
        if (e.code != 'abort' && !_disposed && gen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.message ?? e.toString());
        }
      } catch (e) {
        if (!_disposed && gen == _loadGen) {
          _processingState = ProcessingStateMessage.idle;
          _playing = false;
          _stopPolling();
          _emitData(playing: false);
          _emitEvent(errorCode: 1, errorMessage: e.toString());
        }
      }
      return SeekResponse();
    }

    if (_currentIndex == null || _currentIndex! >= _queue.length) {
      return SeekResponse();
    }
    final entry = _queue[_currentIndex!];
    var targetPos = request.position ?? Duration.zero;
    if (targetPos.isNegative) targetPos = Duration.zero;
    if (_duration != null && targetPos > _duration!) targetPos = _duration!;

    if (entry.uri == null) {
      _position = targetPos;
      _processingState = ProcessingStateMessage.ready;
      _emitEvent();
      return SeekResponse();
    }

    if (_isLoadInFlight) {
      _pendingSeekPos = targetPos;
      _position = targetPos;
      _emitEvent();
      return SeekResponse();
    }

    final startOffset = entry.clipStart ?? Duration.zero;
    final seekSec = (startOffset + targetPos).inMicroseconds / 1000000.0;
    final wasCompleted = _processingState == ProcessingStateMessage.completed;
    final gen = _loadGen;

    _bridgeEngaged = true;
    try {
      await _bridge.seek(slot, seekSec);
      if (_disposed || gen != _loadGen) return SeekResponse();

      if (wasCompleted) {
        final after = await _bridge.poll(slot);
        if (_disposed || gen != _loadGen) return SeekResponse();
        if (after.completed) {
          final reloadGen = ++_loadGen;
          await _loadIndex(
            _currentIndex!,
            initialPosition: targetPos,
            gen: reloadGen,
            resumeIfPlaying: _playing,
          );
          return SeekResponse();
        }
      }
    } on PlatformException catch (e) {
      if (e.code != 'abort' && !_disposed && gen == _loadGen) {
        _emitEvent(errorCode: 1, errorMessage: e.message ?? e.toString());
      }
      return SeekResponse();
    } catch (e) {
      if (!_disposed && gen == _loadGen) {
        _emitEvent(errorCode: 1, errorMessage: e.toString());
      }
      return SeekResponse();
    }

    _position = targetPos;
    _processingState = ProcessingStateMessage.ready;
    _completedForGen = -1;
    _emitEvent();
    if (_playing || _processingState == ProcessingStateMessage.buffering) {
      _startPolling();
    }
    return SeekResponse();
  }

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
    ConcatenatingInsertAllRequest request,
  ) async {
    final added = [for (final c in request.children) ..._unpackSources(c)];
    final insertAt = request.index.clamp(0, _queue.length);
    _queue.insertAll(insertAt, added);
    if (request.shuffleOrder.length == _queue.length) {
      _shuffleOrder = List<int>.of(request.shuffleOrder);
    } else {
      _shuffleOrder = List<int>.generate(_queue.length, (i) => i);
    }

    if (added.isNotEmpty) {
      if (_currentIndex == null) {
        _currentIndex = 0;
        _emitEvent();
      } else if (insertAt <= _currentIndex!) {
        _currentIndex = _currentIndex! + added.length;
        _emitEvent();
      }
    }
    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
    ConcatenatingRemoveRangeRequest request,
  ) async {
    final start = request.startIndex.clamp(0, _queue.length);
    final end = request.endIndex.clamp(start, _queue.length);
    if (end <= start) return ConcatenatingRemoveRangeResponse();

    final count = end - start;
    _queue.removeRange(start, end);
    if (request.shuffleOrder.length == _queue.length) {
      _shuffleOrder = List<int>.of(request.shuffleOrder);
    } else {
      _shuffleOrder = List<int>.generate(_queue.length, (i) => i);
    }

    if (_currentIndex != null) {
      if (_queue.isEmpty) {
        _loadGen++;
        _stopPolling();
        _currentIndex = null;
        _position = Duration.zero;
        _duration = null;
        _processingState = ProcessingStateMessage.idle;
        _playing = false;
        if (_bridgeEngaged) {
          try {
            await _bridge.stop(slot);
          } catch (_) {}
        }
        _emitData(playing: false);
        _emitEvent();
      } else if (start <= _currentIndex! && _currentIndex! < end) {
        final nextIdx = start.clamp(0, _queue.length - 1);
        final gen = ++_loadGen;
        _currentIndex = nextIdx;
        _position = Duration.zero;
        _duration = null;
        _processingState = ProcessingStateMessage.buffering;
        _emitEvent();
        try {
          await _loadIndex(
            nextIdx,
            initialPosition: Duration.zero,
            gen: gen,
            resumeIfPlaying: _playing,
          );
        } catch (e) {
          if (!_disposed && gen == _loadGen) {
            _processingState = ProcessingStateMessage.idle;
            _playing = false;
            _stopPolling();
            _emitData(playing: false);
            _emitEvent(errorCode: 1, errorMessage: e.toString());
          }
        }
      } else if (end <= _currentIndex!) {
        _currentIndex = _currentIndex! - count;
        _emitEvent();
      }
    }
    return ConcatenatingRemoveRangeResponse();
  }

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
    ConcatenatingMoveRequest request,
  ) async {
    if (_queue.isEmpty) return ConcatenatingMoveResponse();
    final from = request.currentIndex.clamp(0, _queue.length - 1);
    final to = request.newIndex.clamp(0, _queue.length - 1);
    if (from == to) return ConcatenatingMoveResponse();

    final moved = _queue.removeAt(from);
    _queue.insert(to, moved);
    if (request.shuffleOrder.length == _queue.length) {
      _shuffleOrder = List<int>.of(request.shuffleOrder);
    } else {
      _shuffleOrder = List<int>.generate(_queue.length, (i) => i);
    }

    if (_currentIndex != null) {
      if (_currentIndex == from) {
        _currentIndex = to;
        _emitEvent();
      } else if (from < _currentIndex! && to >= _currentIndex!) {
        _currentIndex = _currentIndex! - 1;
        _emitEvent();
      } else if (from > _currentIndex! && to <= _currentIndex!) {
        _currentIndex = _currentIndex! + 1;
        _emitEvent();
      }
    }
    return ConcatenatingMoveResponse();
  }

  @override
  Future<AudioEffectSetEnabledResponse> audioEffectSetEnabled(
    AudioEffectSetEnabledRequest request,
  ) async {
    if (request.type == 'AndroidEqualizer') {
      if (_eqEnabled != request.enabled) {
        _eqEnabled = request.enabled;
        await _applyEq();
      }
    } else if (request.type == 'AndroidLoudnessEnhancer') {
      if (_loudEnabled != request.enabled) {
        _loudEnabled = request.enabled;
        await _applyEffectiveVolume();
      }
    }
    return AudioEffectSetEnabledResponse();
  }

  @override
  Future<AndroidLoudnessEnhancerSetTargetGainResponse>
      androidLoudnessEnhancerSetTargetGain(
    AndroidLoudnessEnhancerSetTargetGainRequest request,
  ) async {
    _loudGainDb = request.targetGain;
    if (_loudEnabled) {
      await _applyEffectiveVolume();
    }
    return AndroidLoudnessEnhancerSetTargetGainResponse();
  }

  @override
  Future<AndroidEqualizerGetParametersResponse> androidEqualizerGetParameters(
    AndroidEqualizerGetParametersRequest request,
  ) async {
    return AndroidEqualizerGetParametersResponse(
      parameters: AndroidEqualizerParametersMessage(
        minDecibels: -12.0,
        maxDecibels: 12.0,
        bands: [
          for (var i = 0; i < 3; i++)
            AndroidEqualizerBandMessage(
              index: i,
              lowerFrequency: _bandBoundsHz[i].$1,
              upperFrequency: _bandBoundsHz[i].$2,
              centerFrequency: _bandCentersHz[i],
              gain: _bandGains[i],
            ),
        ],
      ),
    );
  }

  @override
  Future<AndroidEqualizerBandSetGainResponse> androidEqualizerBandSetGain(
    AndroidEqualizerBandSetGainRequest request,
  ) async {
    if (request.bandIndex >= 0 && request.bandIndex < _bandGains.length) {
      _bandGains[request.bandIndex] = request.gain.clamp(-12.0, 12.0);
      await _applyEq();
    }
    return AndroidEqualizerBandSetGainResponse();
  }

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    await _disposeInternal(stopHardware: true);
    return DisposeResponse();
  }

  Future<void> _disposeInternal({required bool stopHardware}) async {
    if (_disposed) return;
    _disposed = true;
    _loadGen++;
    _stopPolling();
    if (stopHardware && _bridgeEngaged) {
      try {
        await _bridge.stop(slot);
      } catch (_) {}
    }
    await _eventCtrl.close();
    await _dataCtrl.close();
  }
}
