// Cross-device «Poly Connect» playback state sharing and instant handoff over WsClient.
import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart' show AudioProcessingState;
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;

import '../api.dart' show Api;
import '../art.dart' show sanitizeRemoteArtUrl;
import '../main.dart' show audio;
import '../settings_page.dart' show incognitoOn;
import '../src/rust/api/core.dart' show Track, trackFromLink;
import '../src/rust/api/library.dart' show getSetting, setSetting;
import '../ws_client.dart' show WsClient;

/// Snapshot of another signed-in device's playback state received over WebSocket.
class RemotePlaybackSession {
  const RemotePlaybackSession({
    required this.deviceId,
    required this.deviceName,
    required this.playing,
    required this.positionMs,
    required this.track,
    required this.updatedAtMs,
    this.receivedAtMs,
  });

  final String deviceId;
  final String deviceName;
  final bool playing;
  final int positionMs;
  final Track track;
  final int updatedAtMs;
  final int? receivedAtMs;

  /// Estimated playback position in milliseconds accounting for elapsed time while playing.
  int get estimatedPositionMs {
    final baseMs = math.max(0, positionMs);
    if (!playing) {
      if (track.durationSec > 0) {
        return baseMs.clamp(0, (track.durationSec * 1000).round());
      }
      return baseMs;
    }
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final int serverElapsed = nowMs - updatedAtMs;
    final int localElapsed = receivedAtMs != null ? nowMs - receivedAtMs! : 0;
    final int elapsed = (serverElapsed >= 0 && serverElapsed < 15 * 60 * 1000)
        ? math.max<int>(serverElapsed, localElapsed)
        : math.max<int>(0, localElapsed);
    final int est = baseMs + math.max<int>(0, elapsed);
    if (track.durationSec > 0) {
      return est.clamp(0, (track.durationSec * 1000).round());
    }
    return est;
  }

  Duration get estimatedPosition => Duration(milliseconds: estimatedPositionMs);
}

/// Manages persistent device identity, live `playback_state` broadcasts, and
/// one-click `playback_handoff` transfer between user devices.
class PolyConnectService {
  PolyConnectService._();
  static final instance = PolyConnectService._();

  /// Shelved («в долгий ящик») until ready for public release.
  static bool enabled = false;

  static const _deviceIdKey = 'poly_device_id_v1';
  static const _pausedExpiryMs = 15 * 60 * 1000;
  static const _maxSessionAgeMs = 30 * 60 * 1000;
  static const _publishInterval = Duration(seconds: 15);
  static final RegExp _validDeviceIdRe = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');

  /// Active or recently paused (< 15 min) playback session on another device.
  final ValueNotifier<RemotePlaybackSession?> remoteSession = ValueNotifier(null);

  String? _deviceId;
  Future<void>? _initFuture;
  bool _initialized = false;
  bool _listenersAttached = false;
  bool _audioHooked = false;
  bool _takingOver = false;

  Timer? _publishTimer;
  Timer? _expiryTimer;
  StreamSubscription<dynamic>? _mediaSub;
  StreamSubscription<bool>? _playingSub;

  String? _lastPublishedTrackKey;
  bool? _lastPublishedPlaying;
  bool _lastPublishedHadDur = false;

  String? _suppressedDeviceId;
  DateTime? _suppressedUntil;

  String? get deviceId => _deviceId;

  String get deviceName {
    if (kIsWeb) return 'Web';
    return switch (defaultTargetPlatform) {
      TargetPlatform.windows => 'Windows',
      TargetPlatform.android => 'Android',
      TargetPlatform.iOS => 'iOS',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.linux => 'Linux',
      TargetPlatform.fuchsia => 'Poly Music',
    };
  }

  /// Initializes device identity and hooks WebSocket + player + auth listeners.
  Future<void> init() {
    if (!enabled) {
      remoteSession.value = null;
      return Future.value();
    }
    if (_initialized) return Future.value();
    return _initFuture ??= _initImpl().whenComplete(() {
      _initFuture = null;
    });
  }

  Future<void> _initImpl() async {
    await _ensureDeviceId();
    _attachListeners();
    _initialized = true;
    _syncPublishTimer();
    if (WsClient.instance.lastRemotePlaybackEvent.value != null) {
      _onRemotePlaybackEvent();
    }
  }

  Future<String> _ensureDeviceId() async {
    final cached = _deviceId;
    if (cached != null && _validDeviceIdRe.hasMatch(cached)) {
      return cached;
    }
    try {
      final stored = (await getSetting(key: _deviceIdKey))?.trim();
      if (stored != null && _validDeviceIdRe.hasMatch(stored)) {
        _deviceId = stored;
        return stored;
      }
    } catch (_) {}

    final prefix = kIsWeb ? 'web' : defaultTargetPlatform.name;
    final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    final salt = math.Random.secure().nextInt(1 << 30).toRadixString(36);
    final fresh = '$prefix-$ts-$salt';
    _deviceId = fresh;
    try {
      await setSetting(key: _deviceIdKey, value: fresh);
    } catch (_) {}
    return fresh;
  }

  void _attachListeners() {
    if (!_listenersAttached) {
      _listenersAttached = true;
      WsClient.instance.lastRemotePlaybackEvent.addListener(_onRemotePlaybackEvent);
      WsClient.instance.lastHandoffEvent.addListener(_onHandoffEvent);
      Api.instance.account.addListener(_onAuthChanged);
      incognitoOn.addListener(_onIncognitoChanged);
    }
    if (!_audioHooked) {
      try {
        _mediaSub = audio.mediaItem.listen(_onMediaItemChanged);
        _playingSub = audio.player.playingStream.distinct().listen(_onPlayingChanged);
        _audioHooked = true;
      } catch (_) {
        // `audio` may be uninitialized in headless unit tests.
      }
    }
  }

  void _onAuthChanged() {
    if (!Api.instance.signedIn) {
      _publishTimer?.cancel();
      _publishTimer = null;
      _expiryTimer?.cancel();
      _expiryTimer = null;
      remoteSession.value = null;
      _lastPublishedTrackKey = null;
      _lastPublishedPlaying = null;
      _lastPublishedHadDur = false;
      _suppressedDeviceId = null;
      _suppressedUntil = null;
      return;
    }
    _syncPublishTimer();
    if (_isAudioPlayingSafe()) {
      _publishPlaybackState();
    }
  }

  void _onIncognitoChanged() {
    _syncPublishTimer();
  }

  void _onMediaItemChanged(dynamic _) {
    Track? cur;
    try {
      cur = audio.current;
    } catch (_) {
      return;
    }
    final key = cur != null ? '${cur.source}:${cur.id}' : null;
    final hasDur = (cur?.durationSec ?? 0) > 0;
    if (key == _lastPublishedTrackKey && hasDur == _lastPublishedHadDur) {
      return;
    }
    _lastPublishedTrackKey = key;
    _lastPublishedHadDur = hasDur;
    if (cur != null) {
      _publishPlaybackState();
    }
  }

  void _onPlayingChanged(bool playing) {
    _syncPublishTimer();
    if (_lastPublishedPlaying == playing) return;
    _lastPublishedPlaying = playing;
    _publishPlaybackState();
  }

  bool _isAudioPlayingSafe() {
    try {
      return audio.player.playing;
    } catch (_) {
      return false;
    }
  }

  void _syncPublishTimer() {
    final shouldRun = enabled &&
        _initialized &&
        Api.instance.signedIn &&
        !incognitoOn.value &&
        _isAudioPlayingSafe();
    if (shouldRun) {
      _publishTimer ??= Timer.periodic(_publishInterval, (_) => _publishPlaybackState());
    } else {
      _publishTimer?.cancel();
      _publishTimer = null;
    }
  }

  void _publishPlaybackState() {
    if (!enabled || !_initialized || incognitoOn.value || !Api.instance.signedIn) return;
    final devId = _deviceId;
    if (devId == null || devId.isEmpty) return;

    Track? cur;
    bool playing = false;
    int posMs = 0;
    try {
      cur = audio.current;
      playing = audio.player.playing;
      posMs = math.max(0, audio.player.position.inMilliseconds);
    } catch (_) {
      return;
    }
    if (cur == null) return;

    WsClient.instance.sendPayload({
      'type': 'playback_state',
      'device_id': devId,
      'device_name': deviceName,
      'playing': playing,
      'position_ms': posMs,
      'track': {
        'source': cur.source,
        'id': cur.id,
        'title': cur.title,
        'artist': cur.artist,
        'artwork': cur.artwork,
        'duration_sec': cur.durationSec,
      },
    });
  }

  void _onRemotePlaybackEvent() {
    if (!enabled) {
      _expiryTimer?.cancel();
      _expiryTimer = null;
      remoteSession.value = null;
      return;
    }
    final ev = WsClient.instance.lastRemotePlaybackEvent.value;
    if (!Api.instance.signedIn || ev == null) {
      _expiryTimer?.cancel();
      _expiryTimer = null;
      remoteSession.value = null;
      return;
    }

    final devId = (ev['device_id'] as String? ?? '').trim();
    if (devId.isEmpty || devId == _deviceId) return;

    final trackRaw = ev['track'];
    if (trackRaw is! Map) {
      if (remoteSession.value?.deviceId == devId) {
        _expiryTimer?.cancel();
        _expiryTimer = null;
        remoteSession.value = null;
      }
      return;
    }

    final trackMap = Map<String, dynamic>.from(trackRaw);
    final source = (trackMap['source'] as String? ?? '').trim();
    final id = (trackMap['id'] as String? ?? '').trim();
    if (source.isEmpty || id.isEmpty) {
      if (remoteSession.value?.deviceId == devId) {
        _expiryTimer?.cancel();
        _expiryTimer = null;
        remoteSession.value = null;
      }
      return;
    }

    final playing = ev['playing'] == true;
    final positionMs = math.max(0, (ev['position_ms'] as num?)?.toInt() ?? 0);
    final rawName = (ev['device_name'] as String? ?? '').trim();
    final devName = rawName.isEmpty ? 'Poly Music' : rawName;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final updatedAtMs = (ev['updated_at'] as num?)?.toInt() ?? nowMs;
    final ageMs = math.max(0, nowMs - updatedAtMs);

    if (_suppressedDeviceId == devId &&
        _suppressedUntil != null &&
        DateTime.now().isBefore(_suppressedUntil!)) {
      if (!playing) {
        _suppressedDeviceId = null;
        _suppressedUntil = null;
      } else {
        return;
      }
    }

    if (ageMs >= _maxSessionAgeMs || (!playing && ageMs >= _pausedExpiryMs)) {
      if (remoteSession.value?.deviceId == devId) {
        _expiryTimer?.cancel();
        _expiryTimer = null;
        remoteSession.value = null;
      }
      return;
    }

    final existing = remoteSession.value;
    if (existing != null &&
        existing.deviceId != devId &&
        existing.playing &&
        !playing &&
        updatedAtMs < existing.updatedAtMs) {
      return;
    }

    final durRaw = (trackMap['duration_sec'] as num?)?.toDouble() ?? 0.0;
    final cleanArt = sanitizeRemoteArtUrl(trackMap['artwork'] as String?);
    final track = Track(
      source: source,
      id: id,
      title: (trackMap['title'] as String? ?? '').trim(),
      artist: (trackMap['artist'] as String? ?? '').trim(),
      artwork: cleanArt,
      durationSec: durRaw.isFinite && durRaw > 0 ? durRaw : 0.0,
      url: '',
    );

    final session = RemotePlaybackSession(
      deviceId: devId,
      deviceName: devName,
      playing: playing,
      positionMs: positionMs,
      track: track,
      updatedAtMs: updatedAtMs,
      receivedAtMs: nowMs,
    );
    remoteSession.value = session;

    _expiryTimer?.cancel();
    final ttlMs = playing ? (_maxSessionAgeMs - ageMs) : (_pausedExpiryMs - ageMs);
    if (ttlMs > 0) {
      _expiryTimer = Timer(Duration(milliseconds: ttlMs), () {
        final cur = remoteSession.value;
        if (cur != null && cur.deviceId == devId && cur.updatedAtMs == updatedAtMs) {
          remoteSession.value = null;
        }
      });
    }
  }

  void _onHandoffEvent() {
    if (!enabled) return;
    final ev = WsClient.instance.lastHandoffEvent.value;
    if (ev == null || !Api.instance.signedIn) return;
    final targetId = (ev['target_device_id'] as String? ?? '').trim();
    if (targetId.isEmpty || targetId == _deviceId) return;

    try {
      if (audio.player.playing) {
        unawaited(audio.pause().catchError((_) {}));
      }
    } catch (_) {}
  }

  /// Transfers playback from [remoteSession] to this device: sends `playback_handoff`,
  /// starts the track locally, seeks to the estimated position, and clears the banner.
  Future<void> takeOverHere() async {
    if (!enabled) return;
    final session = remoteSession.value;
    if (session == null || _takingOver) return;
    _takingOver = true;
    try {
      final myId = await _ensureDeviceId();
      final targetPos = session.estimatedPosition;

      _suppressedDeviceId = session.deviceId;
      _suppressedUntil = DateTime.now().add(const Duration(seconds: 4));

      WsClient.instance.sendPayload({
        'type': 'playback_handoff',
        'target_device_id': myId,
        'from_device_id': session.deviceId,
      });

      _expiryTimer?.cancel();
      _expiryTimer = null;
      remoteSession.value = null;

      final srcTrack = session.track;
      final cleanSrcArt = sanitizeRemoteArtUrl(srcTrack.artwork);
      var playable = srcTrack;
      if (srcTrack.source != 'local' && srcTrack.source.isNotEmpty && srcTrack.id.isNotEmpty) {
        try {
          final resolved = await trackFromLink(
            source: srcTrack.source,
            id: srcTrack.id,
            title: srcTrack.title,
            artist: srcTrack.artist,
            artwork: cleanSrcArt,
          );
          playable = Track(
            source: resolved.source,
            id: resolved.id,
            title: resolved.title.isNotEmpty ? resolved.title : srcTrack.title,
            artist: resolved.artist.isNotEmpty ? resolved.artist : srcTrack.artist,
            artwork: sanitizeRemoteArtUrl(resolved.artwork) ?? cleanSrcArt,
            durationSec: resolved.durationSec > 0 ? resolved.durationSec : srcTrack.durationSec,
            url: resolved.url,
          );
        } catch (_) {
          playable = _fallbackPlayableTrack(srcTrack);
        }
      } else {
        playable = _fallbackPlayableTrack(srcTrack);
      }

      await audio.playList([playable], 0);
      if (targetPos > const Duration(milliseconds: 500)) {
        await _seekWhenReady(playable, targetPos);
      }
    } finally {
      _takingOver = false;
    }
  }

  static Track _fallbackPlayableTrack(Track t) {
    if (t.url.isNotEmpty) return t;
    return Track(
      source: t.source,
      id: t.id,
      title: t.title,
      artist: t.artist,
      artwork: t.artwork,
      durationSec: t.durationSec,
      url: t.id,
    );
  }

  Future<void> _seekWhenReady(Track expected, Duration targetPos) async {
    try {
      final st = audio.player.processingState;
      if (st != ProcessingState.ready && st != ProcessingState.completed) {
        await audio.playbackState
            .where((s) => s.processingState == AudioProcessingState.ready)
            .first
            .timeout(const Duration(seconds: 6));
      }
      final cur = audio.current;
      if (cur == null || cur.source != expected.source || cur.id != expected.id) {
        return;
      }
      var seekTo = targetPos;
      final knownDur = audio.player.duration;
      if (knownDur != null && knownDur > const Duration(seconds: 2)) {
        final maxSeek = knownDur - const Duration(milliseconds: 500);
        if (seekTo > maxSeek) seekTo = maxSeek;
      }
      if (seekTo > Duration.zero) {
        await audio.seek(seekTo);
      }
    } catch (_) {}
  }

  @visibleForTesting
  void resetForTest() {
    enabled = false;
    _publishTimer?.cancel();
    _publishTimer = null;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    _mediaSub?.cancel();
    _mediaSub = null;
    _playingSub?.cancel();
    _playingSub = null;
    _audioHooked = false;
    _initialized = false;
    _takingOver = false;
    _deviceId = null;
    _lastPublishedTrackKey = null;
    _lastPublishedPlaying = null;
    _lastPublishedHadDur = false;
    _suppressedDeviceId = null;
    _suppressedUntil = null;
    remoteSession.value = null;
  }
}
