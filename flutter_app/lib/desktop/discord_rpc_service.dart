// Desktop Discord Rich Presence bridge (Windows & Linux).
// Sends deduplicated, sanitized playback snapshots over loopback HTTP
// (`POST http://127.0.0.1:<port>/rpc` with `X-Poly-Token`) to the embedded
// Rust proxy worker (`discord_rpc.rs`), which talks to the local Discord IPC
// pipe/socket off the UI thread.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier, kIsWeb, visibleForTesting;

import '../art.dart' show sanitizeRemoteArtUrl;
import '../main.dart' show audio;
import '../src/rust/api/core.dart' show start, trackFromLink;
import '../src/rust/api/library.dart' show getSetting, setSetting;

typedef DiscordRpcTransport = Future<void> Function(
  Uri uri,
  Map<String, String> headers,
  Map<String, dynamic> payload,
);

class _ProxyEndpoint {
  const _ProxyEndpoint({required this.port, required this.token});
  final int port;
  final String token;
}

class _TrackSnapshot {
  const _TrackSnapshot({
    required this.title,
    required this.artist,
    required this.source,
    required this.id,
    required this.artwork,
    required this.playing,
    required this.positionMs,
    required this.durationMs,
    required this.capturedAtMs,
  });

  final String title;
  final String artist;
  final String source;
  final String id;
  final String? artwork;
  final bool playing;
  final int positionMs;
  final int durationMs;
  final int capturedAtMs;

  int livePositionMs(int nowMs) {
    var pos = positionMs;
    if (playing) {
      final elapsed = (nowMs - capturedAtMs).clamp(0, 86400000);
      pos += elapsed;
    }
    if (pos < 0) pos = 0;
    if (durationMs > 0 && pos > durationMs) pos = durationMs;
    return pos;
  }
}

class _SentState {
  const _SentState({
    required this.enabled,
    required this.hideOnPause,
    required this.playing,
    required this.trackKey,
    required this.artwork,
    required this.durationMs,
    required this.sentPositionMs,
    required this.sentAtMs,
  });

  final bool enabled;
  final bool hideOnPause;
  final bool playing;
  final String trackKey;
  final String? artwork;
  final int durationMs;
  final int sentPositionMs;
  final int sentAtMs;
}

class DiscordRpcService {
  DiscordRpcService._();
  static final DiscordRpcService instance = DiscordRpcService._();

  static const String enabledSettingKey = 'discord_rpc_enabled_v1';
  static const String hideOnPauseSettingKey = 'discord_rpc_hide_pause_v1';
  static const int seekDriftThresholdMs = 2500;
  static const Duration requestTimeout = Duration(milliseconds: 1500);

  final ValueNotifier<bool> enabled = ValueNotifier<bool>(true);
  final ValueNotifier<bool> hideOnPause = ValueNotifier<bool>(false);

  /// Injectable transport for deterministic unit tests without real sockets.
  @visibleForTesting
  DiscordRpcTransport? debugTransport;

  /// Injectable clock for deterministic seek-drift / timestamp tests.
  @visibleForTesting
  DateTime Function()? debugClock;

  /// Injectable platform gate for testing non-desktop no-op behavior.
  @visibleForTesting
  bool? debugPlatformSupportedOverride;

  HttpClient? _httpClient;
  _ProxyEndpoint? _endpoint;
  Future<_ProxyEndpoint?>? _resolvingEndpoint;
  _TrackSnapshot? _lastTrack;
  _SentState? _lastSent;

  bool _inited = false;
  bool _sending = false;
  Map<String, dynamic>? _queuedPayload;
  Completer<void>? _drainCompleter;

  bool get _isSupported {
    final override = debugPlatformSupportedOverride;
    if (override != null) return override;
    return !kIsWeb && (Platform.isWindows || Platform.isLinux);
  }

  int _nowMs() => (debugClock?.call() ?? DateTime.now()).millisecondsSinceEpoch;

  /// Extracts `(port, token)` from a local Rust proxy URL of the form
  /// `http://127.0.0.1:<port>/t/<token>/<source>/<hex_id>`.
  static ({int port, String token})? parseProxyEndpoint(String? rawUrl) {
    if (rawUrl == null || rawUrl.isEmpty) return null;
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        uri.port <= 0 ||
        uri.pathSegments.length < 4 ||
        uri.pathSegments[0] != 't' ||
        uri.pathSegments[1].length < 16) {
      return null;
    }
    return (port: uri.port, token: uri.pathSegments[1]);
  }

  /// Caches loopback proxy port and auth token from any Rust-generated track URL.
  void registerProxyUrl(String? rawUrl) {
    final parsed = parseProxyEndpoint(rawUrl);
    if (parsed != null) {
      _endpoint = _ProxyEndpoint(port: parsed.port, token: parsed.token);
    }
  }

  @visibleForTesting
  void debugSetProxyEndpoint({required int port, required String token}) {
    _endpoint = _ProxyEndpoint(port: port, token: token);
  }

  /// Loads persisted Discord RPC settings from the local settings store.
  Future<void> init() async {
    if (!_isSupported || _inited) return;
    _inited = true;
    String? rawEnabled;
    String? rawHideOnPause;
    try {
      rawEnabled = await getSetting(key: enabledSettingKey);
    } catch (_) {}
    try {
      rawHideOnPause = await getSetting(key: hideOnPauseSettingKey);
    } catch (_) {}

    final nextEnabled = rawEnabled != '0';
    final nextHideOnPause = rawHideOnPause == '1';
    if (enabled.value != nextEnabled) {
      enabled.value = nextEnabled;
    }
    if (hideOnPause.value != nextHideOnPause) {
      hideOnPause.value = nextHideOnPause;
    }

    if (!nextEnabled) {
      if (_lastSent?.enabled == true) {
        await clear();
      }
      return;
    }

    final snap = _lastTrack ??
        _TrackSnapshot(
          title: '',
          artist: '',
          source: '',
          id: '',
          artwork: null,
          playing: false,
          positionMs: 0,
          durationMs: 0,
          capturedAtMs: _nowMs(),
        );
    if (_lastTrack != null || !nextHideOnPause) {
      if (_lastSent == null ||
          !_lastSent!.enabled ||
          _lastSent!.hideOnPause != nextHideOnPause) {
        await _sendSnapshot(snap, force: true);
      }
    }
  }

  /// Persists the master Discord RPC toggle and immediately applies or clears.
  Future<void> setEnabled(bool v) async {
    if (enabled.value != v) {
      enabled.value = v;
    }
    try {
      await setSetting(key: enabledSettingKey, value: v ? '1' : '0');
    } catch (_) {}
    if (!_isSupported) return;
    if (!v) {
      await clear();
      return;
    }
    final snap = _lastTrack ??
        _TrackSnapshot(
          title: '',
          artist: '',
          source: '',
          id: '',
          artwork: null,
          playing: false,
          positionMs: 0,
          durationMs: 0,
          capturedAtMs: _nowMs(),
        );
    if (_lastTrack != null || !hideOnPause.value) {
      await _sendSnapshot(snap, force: true);
    }
  }

  /// Persists the hide-on-pause toggle and immediately updates Discord if active.
  Future<void> setHideOnPause(bool v) async {
    if (hideOnPause.value != v) {
      hideOnPause.value = v;
    }
    try {
      await setSetting(key: hideOnPauseSettingKey, value: v ? '1' : '0');
    } catch (_) {}
    if (!_isSupported || !enabled.value) return;
    final snap = _lastTrack ??
        _TrackSnapshot(
          title: '',
          artist: '',
          source: '',
          id: '',
          artwork: null,
          playing: false,
          positionMs: 0,
          durationMs: 0,
          capturedAtMs: _nowMs(),
        );
    await _sendSnapshot(snap, force: true);
  }

  /// Deduplicates and forwards track playback state to `/rpc`.
  void syncTrackState({
    required String title,
    required String artist,
    required String source,
    required String id,
    String? artwork,
    required bool playing,
    required Duration position,
    required Duration duration,
    String? proxyUrlHint,
  }) {
    if (!_isSupported) return;
    registerProxyUrl(proxyUrlHint);

    final nowMs = _nowMs();
    final cleanTitle = title.trim();
    final cleanArtist = artist.trim();
    final cleanSource = source.trim().toLowerCase();
    final cleanId = id.trim();
    final durMs = duration.inMilliseconds < 0 ? 0 : duration.inMilliseconds;
    var posMs = position.inMilliseconds < 0 ? 0 : position.inMilliseconds;
    if (durMs > 0 && posMs > durMs) {
      posMs = durMs;
    }

    final snap = _TrackSnapshot(
      title: cleanTitle,
      artist: cleanArtist,
      source: cleanSource,
      id: cleanId,
      artwork: artwork,
      playing: playing,
      positionMs: posMs,
      durationMs: durMs,
      capturedAtMs: nowMs,
    );
    _lastTrack = snap;

    if (!enabled.value) {
      if (_lastSent?.enabled == true) {
        unawaited(clear());
      }
      return;
    }

    unawaited(_sendSnapshot(snap, force: false, nowMs: nowMs));
  }

  /// Sends a disabled/clear payload (`{"enabled": false, ...}`) to `/rpc`.
  Future<void> clear() async {
    if (!_isSupported) return;
    final nowMs = _nowMs();
    final payload = _buildClearPayload();
    final hadActivity = _lastSent?.enabled == true;
    _lastSent = _SentState(
      enabled: false,
      hideOnPause: hideOnPause.value,
      playing: false,
      trackKey: ':::',
      artwork: null,
      durationMs: 0,
      sentPositionMs: 0,
      sentAtMs: nowMs,
    );
    // Avoid bootstrapping a socket on exit if nothing was ever sent and no
    // proxy endpoint/test transport is attached.
    if (debugTransport == null && _endpoint == null && !hadActivity) {
      return;
    }
    await _enqueueAndWait(payload);
  }

  Map<String, dynamic> _buildClearPayload() => <String, dynamic>{
        'enabled': false,
        'hide_on_pause': hideOnPause.value,
        'playing': false,
        'title': '',
        'artist': '',
        'artwork': null,
        'source': '',
        'id': '',
        'position_ms': 0,
        'duration_ms': 0,
      };

  static String? _sanitizeArtwork({
    required String source,
    required String? artwork,
  }) {
    if (source == 'local') return null;
    if (artwork == null) return null;
    final trimmed = artwork.trim();
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('file:') || lower.startsWith('local:')) {
      return null;
    }
    return sanitizeRemoteArtUrl(trimmed);
  }

  Future<void> _sendSnapshot(
    _TrackSnapshot snap, {
    required bool force,
    int? nowMs,
  }) async {
    final ts = nowMs ?? _nowMs();
    final posMs = force ? snap.livePositionMs(ts) : snap.positionMs;
    final durMs = snap.durationMs;
    final isEmptyTrack = snap.title.isEmpty;
    final trackKey = isEmptyTrack
        ? ':::'
        : '${snap.source}:${snap.id}:${snap.title}:${snap.artist}';
    final safeArtwork = isEmptyTrack
        ? null
        : _sanitizeArtwork(source: snap.source, artwork: snap.artwork);
    final rpcEnabled = enabled.value;
    final rpcHideOnPause = hideOnPause.value;

    if (!force && !_shouldSend(
      enabled: rpcEnabled,
      hideOnPause: rpcHideOnPause,
      playing: !isEmptyTrack && snap.playing,
      trackKey: trackKey,
      artwork: safeArtwork,
      positionMs: posMs,
      durationMs: durMs,
      nowMs: ts,
    )) {
      return;
    }

    final effectivePlaying = !isEmptyTrack && snap.playing;
    _lastSent = _SentState(
      enabled: rpcEnabled,
      hideOnPause: rpcHideOnPause,
      playing: effectivePlaying,
      trackKey: trackKey,
      artwork: safeArtwork,
      durationMs: isEmptyTrack ? 0 : durMs,
      sentPositionMs: isEmptyTrack ? 0 : posMs,
      sentAtMs: ts,
    );

    final safeId =
        (isEmptyTrack || snap.source == 'local') ? '' : snap.id;
    final payload = <String, dynamic>{
      'enabled': rpcEnabled,
      'hide_on_pause': rpcHideOnPause,
      'playing': effectivePlaying,
      'title': isEmptyTrack ? '' : snap.title,
      'artist': isEmptyTrack ? '' : snap.artist,
      'artwork': safeArtwork,
      'source': isEmptyTrack ? '' : snap.source,
      'id': safeId,
      'position_ms': isEmptyTrack ? 0 : posMs,
      'duration_ms': isEmptyTrack ? 0 : durMs,
    };

    await _enqueueAndWait(payload);
  }

  bool _shouldSend({
    required bool enabled,
    required bool hideOnPause,
    required bool playing,
    required String trackKey,
    required String? artwork,
    required int positionMs,
    required int durationMs,
    required int nowMs,
  }) {
    final prev = _lastSent;
    if (prev == null) {
      // Send immediately if a track is active OR if idle Poly Music card should show.
      return trackKey != ':::' || (enabled && !hideOnPause);
    }
    if (prev.enabled != enabled) return true;
    if (prev.hideOnPause != hideOnPause) return true;
    if (prev.trackKey != trackKey) return true;
    if (prev.playing != playing) return true;
    if (prev.artwork != artwork) return true;
    if ((prev.durationMs == 0) != (durationMs == 0) ||
        (durationMs - prev.durationMs).abs() > seekDriftThresholdMs) {
      return true;
    }
    if (playing && trackKey != ':::') {
      final elapsedMs = (nowMs - prev.sentAtMs).clamp(0, 86400000);
      final expectedPosMs = prev.sentPositionMs + elapsedMs;
      if ((positionMs - expectedPosMs).abs() > seekDriftThresholdMs) {
        return true;
      }
    }
    return false;
  }

  Future<void> _enqueueAndWait(Map<String, dynamic> payload) {
    _queuedPayload = payload;
    _drainCompleter ??= Completer<void>();
    final done = _drainCompleter!.future;
    if (!_sending) {
      unawaited(_drainQueue());
    }
    return done;
  }

  Future<void> _drainQueue() async {
    _sending = true;
    try {
      while (_queuedPayload != null) {
        final next = _queuedPayload!;
        _queuedPayload = null;
        await _postPayload(next);
      }
    } finally {
      _sending = false;
      final c = _drainCompleter;
      _drainCompleter = null;
      if (c != null && !c.isCompleted) {
        c.complete();
      }
      if (_queuedPayload != null) {
        unawaited(_drainQueue());
      }
    }
  }

  Future<_ProxyEndpoint?> _resolveEndpoint() async {
    if (_endpoint != null) return _endpoint;
    if (debugTransport != null) {
      return const _ProxyEndpoint(
        port: 18080,
        token: 'test_proxy_token_00000000',
      );
    }
    try {
      registerProxyUrl(audio.current?.url);
      if (_endpoint != null) return _endpoint;
    } catch (_) {}

    final pending = _resolvingEndpoint;
    if (pending != null) return pending;

    final future = () async {
      try {
        final port = await start();
        if (port <= 0) return null;
        final probe = await trackFromLink(
          source: 'youtube',
          id: '00000000000',
          title: '',
          artist: '',
        );
        registerProxyUrl(probe.url);
        return _endpoint;
      } catch (_) {
        return null;
      } finally {
        _resolvingEndpoint = null;
      }
    }();
    _resolvingEndpoint = future;
    return future;
  }

  HttpClient _ensureHttpClient() {
    final existing = _httpClient;
    if (existing != null) return existing;
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = requestTimeout;
    _httpClient = client;
    return client;
  }

  Future<void> _postPayload(Map<String, dynamic> payload) async {
    try {
      final ep = await _resolveEndpoint();
      if (ep == null) return;
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: ep.port,
        path: '/rpc',
      );
      final transport = debugTransport;
      if (transport != null) {
        await transport(
          uri,
          <String, String>{
            'Content-Type': 'application/json',
            'X-Poly-Token': ep.token,
          },
          Map<String, dynamic>.of(payload),
        );
        return;
      }

      final client = _ensureHttpClient();
      final bodyBytes = utf8.encode(jsonEncode(payload));
      final req = await client.postUrl(uri).timeout(requestTimeout);
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=utf-8',
      );
      req.headers.set('X-Poly-Token', ep.token);
      req.contentLength = bodyBytes.length;
      req.add(bodyBytes);
      final resp = await req.close().timeout(requestTimeout);
      await resp.drain<void>().timeout(requestTimeout);
    } catch (_) {
      // Discord RPC is strictly best-effort and must never throw or impact playback.
    }
  }

  @visibleForTesting
  Future<void> flushForTest() async {
    final c = _drainCompleter;
    if (c != null) {
      await c.future;
    }
  }

  @visibleForTesting
  void resetForTest() {
    _inited = false;
    _sending = false;
    _queuedPayload = null;
    final c = _drainCompleter;
    _drainCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    _endpoint = null;
    _resolvingEndpoint = null;
    _lastTrack = null;
    _lastSent = null;
    debugTransport = null;
    debugClock = null;
    debugPlatformSupportedOverride = null;
    enabled.value = true;
    hideOnPause.value = false;
    _httpClient?.close(force: true);
    _httpClient = null;
  }
}
