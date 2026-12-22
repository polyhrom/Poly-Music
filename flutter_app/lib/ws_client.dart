// Real-time WebSocket client (`/api/ws`) for instant cross-device sync & events.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/widgets.dart';

import 'api.dart' show Api, apiBase;
import 'notifications.dart' show checkNotifications;
import 'profile_page.dart' show profileVersion;
import 'smart_wave.dart' show applyRemoteWaveState, refreshWaveState;
import 'social.dart' show invalidateProfileCache;
import 'sync.dart' show applyRemoteFollowsSnapshot, runApplyingRemoteSync, scheduleSync;
import 'ws_connect_io.dart' if (dart.library.js_interop) 'ws_connect_web.dart' as ws_platform;

/// Persistent WebSocket connection manager with exponential backoff reconnect,
/// 25s heartbeat (`{"type":"ping"}`), foreground resume recovery, and sign-out cleanup.
class WsClient with WidgetsBindingObserver {
  WsClient._();
  static final instance = WsClient._();

  static const _backoffSecs = <int>[1, 2, 4, 8, 15, 30];
  static const _heartbeatInterval = Duration(seconds: 25);
  static const _pongTimeout = Duration(seconds: 6);

  bool _started = false;
  bool _wasSignedIn = false;
  String? _lastToken;
  bool _wantConnected = false;
  bool _connecting = false;
  bool _connected = false;
  bool _needsCatchupOnConnect = false;
  bool _inBackground = false;
  bool _suspendedForBackground = false;
  bool _recoveringFromPongTimeout = false;
  int _connGen = 0;
  int _attempt = 0;

  /// Optional playback probe wired by `main.dart` so mobile backgrounding while
  /// paused suspends WebSocket heartbeats/reconnects until foreground resume.
  bool Function()? isAudioPlaying;

  bool get _isMobile =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  bool get _shouldSuspendInBackground =>
      _inBackground && _isMobile && !(isAudioPlaying?.call() ?? false);

  ({void Function(String data) send, Future<void> Function() close})? _handle;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;
  Timer? _pongWatchdog;
  DateTime _lastRxAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastForegroundProbeAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _awaitingPong = false;

  final Map<String, int> _topicCounts = {};
  final ValueNotifier<int> notificationsVersion = ValueNotifier(0);
  final ValueNotifier<int> commentsVersion = ValueNotifier(0);
  final ValueNotifier<Map<String, dynamic>?> lastCommentEvent = ValueNotifier(null);
  final ValueNotifier<Map<String, dynamic>?> lastPlaylistLikeEvent = ValueNotifier(null);
  final ValueNotifier<Map<String, dynamic>?> lastRemotePlaybackEvent = ValueNotifier(null);
  final ValueNotifier<Map<String, dynamic>?> lastHandoffEvent = ValueNotifier(null);

  bool get isConnected => _connected;

  void _sendJson(Map<String, dynamic> payload) {
    final h = _handle;
    if (!_connected || h == null) return;
    try {
      h.send(jsonEncode(payload));
    } catch (_) {}
  }

  /// Sends a typed JSON payload over the active WebSocket if connected.
  void sendPayload(Map<String, dynamic> payload) => _sendJson(payload);

  /// Ref-counted topic subscription (`profile:<id>` or `playlist:<code>`).
  void subscribeTopic(String topic) {
    if (topic.isEmpty) return;
    final next = (_topicCounts[topic] ?? 0) + 1;
    _topicCounts[topic] = next;
    if (next == 1) {
      _sendJson({'type': 'sub', 'topic': topic});
    }
  }

  void unsubscribeTopic(String topic) {
    if (topic.isEmpty) return;
    final cur = _topicCounts[topic] ?? 0;
    if (cur <= 1) {
      if (_topicCounts.remove(topic) != null) {
        _sendJson({'type': 'unsub', 'topic': topic});
      }
    } else {
      _topicCounts[topic] = cur - 1;
    }
  }

  /// Hooks auth state and app lifecycle observers; safe to call more than once.
  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _wasSignedIn = Api.instance.signedIn;
    _lastToken = Api.instance.token;
    Api.instance.account.addListener(_onAuthChanged);
    if (_wasSignedIn) {
      unawaited(connect());
    }
  }

  void _onAuthChanged() {
    final nowIn = Api.instance.signedIn;
    final nowToken = Api.instance.token;
    if (nowIn && (!_wasSignedIn || nowToken != _lastToken)) {
      _wasSignedIn = true;
      _lastToken = nowToken;
      _needsCatchupOnConnect = false;
      _suspendedForBackground = false;
      _recoveringFromPongTimeout = false;
      _attempt = 0;
      lastRemotePlaybackEvent.value = null;
      lastHandoffEvent.value = null;
      if (_connected || _connecting) {
        _resetSocketOnly();
      }
      if (!_shouldSuspendInBackground) {
        unawaited(connect());
      } else {
        _suspendedForBackground = true;
        _needsCatchupOnConnect = true;
      }
    } else if (!nowIn && _wasSignedIn) {
      _wasSignedIn = false;
      _lastToken = null;
      disconnect();
    }
  }

  void _suspendForBackground() {
    if (_suspendedForBackground) return;
    _suspendedForBackground = true;
    _wantConnected = false;
    _needsCatchupOnConnect = true;
    _resetSocketOnly();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _inBackground = true;
      if (_shouldSuspendInBackground) {
        _suspendForBackground();
      }
      return;
    }
    if (state != AppLifecycleState.resumed) return;
    _inBackground = false;
    final wasSuspended = _suspendedForBackground;
    _suspendedForBackground = false;
    if (!Api.instance.signedIn) return;
    _needsCatchupOnConnect = true;
    if (wasSuspended || (!_connected && !_connecting)) {
      _attempt = 0;
      _recoveringFromPongTimeout = false;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      unawaited(connect());
      return;
    }
    if (_connected) {
      // Probe an existing socket in case OS Doze severed it without FIN, and catch up missed state.
      _sendPing(watchPong: true);
      scheduleSync(Duration.zero, false);
      unawaited(refreshWaveState().catchError((_) {}));
    }
  }

  /// Desktop wake/tray/focus hook: ensures WebSocket & cloud sync catch up after
  /// minimizing to tray, losing focus, or waking Windows from sleep.
  void notifyForegroundActivity() {
    if (!Api.instance.signedIn) return;
    if (!_connected && !_connecting) {
      _needsCatchupOnConnect = true;
      _attempt = 0;
      _recoveringFromPongTimeout = false;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      unawaited(connect());
      return;
    }
    if (_connected) {
      final now = DateTime.now();
      if (now.difference(_lastRxAt) > const Duration(seconds: 20) &&
          now.difference(_lastForegroundProbeAt) > const Duration(seconds: 10)) {
        _lastForegroundProbeAt = now;
        _sendPing(watchPong: true);
        scheduleSync(Duration.zero, false);
        unawaited(checkNotifications(foreground: true).catchError((_) {}));
        unawaited(refreshWaveState().catchError((_) {}));
      }
    }
  }

  Future<void> connect() async {
    if (!Api.instance.signedIn) {
      disconnect();
      return;
    }
    if (_connecting || _connected) return;
    _wantConnected = true;
    _connecting = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final gen = ++_connGen;

    try {
      final handle = await ws_platform.openPlatformWs(
        apiBaseUrl: apiBase,
        token: Api.instance.token,
        fetchTicket: Api.instance.wsTicket,
        onMessage: (raw) {
          if (gen != _connGen) return;
          _onRawMessage(raw);
        },
        onClosed: ([err]) {
          if (gen != _connGen) return;
          _handleClosed(err);
        },
      );
      if (gen != _connGen || !_wantConnected || !Api.instance.signedIn) {
        unawaited(handle.close());
        return;
      }
      _handle = handle;
      _connecting = false;
      _connected = true;
      _lastRxAt = DateTime.now();
      _awaitingPong = false;
      _startHeartbeat();
      for (final topic in _topicCounts.keys) {
        _sendJson({'type': 'sub', 'topic': topic});
      }
      debugPrint('[ws] connected');
    } catch (e) {
      debugPrint('[ws] connect error: $e');
      if (gen != _connGen) return;
      _connecting = false;
      _connected = false;
      _handle = null;
      _needsCatchupOnConnect = true;
      if ('$e'.contains('401')) {
        unawaited(Api.instance.refreshMe().catchError((_) => <String, dynamic>{}));
      }
      if (_wantConnected && Api.instance.signedIn) {
        _scheduleReconnect();
      } else if (!Api.instance.signedIn) {
        disconnect();
      }
    }
  }

  /// Cleanly closes any active socket and stops reconnect/heartbeat timers (e.g. sign-out).
  void disconnect() {
    _wantConnected = false;
    _needsCatchupOnConnect = false;
    _suspendedForBackground = false;
    _recoveringFromPongTimeout = false;
    _attempt = 0;
    _resetSocketOnly();
    lastRemotePlaybackEvent.value = null;
    lastHandoffEvent.value = null;
  }

  void _resetSocketOnly() {
    _connGen++;
    _connecting = false;
    _connected = false;
    _awaitingPong = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pongWatchdog?.cancel();
    _pongWatchdog = null;
    final h = _handle;
    _handle = null;
    if (h != null) {
      unawaited(h.close());
    }
  }

  void _handleClosed([Object? err]) {
    debugPrint('[ws] closed: $err');
    _connected = false;
    _connecting = false;
    _awaitingPong = false;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pongWatchdog?.cancel();
    _pongWatchdog = null;
    _handle = null;
    _needsCatchupOnConnect = true;
    lastRemotePlaybackEvent.value = null;
    lastHandoffEvent.value = null;
    if (_wantConnected && Api.instance.signedIn) {
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    if (!_wantConnected || !Api.instance.signedIn) return;
    if (_shouldSuspendInBackground) {
      _suspendForBackground();
      return;
    }
    if (_reconnectTimer?.isActive ?? false) return;
    final sec = _backoffSecs[math.min(_attempt, _backoffSecs.length - 1)];
    _attempt++;
    _reconnectTimer = Timer(Duration(seconds: sec), () {
      _reconnectTimer = null;
      if (_shouldSuspendInBackground) {
        _suspendForBackground();
        return;
      }
      if (_wantConnected && Api.instance.signedIn) {
        unawaited(connect());
      }
    });
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      if (_shouldSuspendInBackground) {
        _suspendForBackground();
        return;
      }
      _sendPing(watchPong: true);
    });
  }

  void _sendPing({bool watchPong = false}) {
    final h = _handle;
    if (!_connected || h == null || !Api.instance.signedIn) return;
    if (_awaitingPong && DateTime.now().difference(_lastRxAt) >= _heartbeatInterval) {
      _forceReconnect();
      return;
    }
    _awaitingPong = true;
    try {
      h.send('{"type":"ping"}');
    } catch (_) {
      _forceReconnect();
      return;
    }
    if (watchPong) {
      _pongWatchdog?.cancel();
      _pongWatchdog = Timer(_pongTimeout, () {
        if (_connected && _awaitingPong) {
          _forceReconnect();
        }
      });
    }
  }

  void _forceReconnect() {
    if (!_wantConnected || !Api.instance.signedIn) return;
    if (_shouldSuspendInBackground) {
      _suspendForBackground();
      return;
    }
    _resetSocketOnly();
    _needsCatchupOnConnect = true;
    _recoveringFromPongTimeout = true;
    // Preserve exponential backoff `_attempt` so zombie sockets never spin at 0 ms.
    _scheduleReconnect();
  }

  void _onRawMessage(String raw) {
    _lastRxAt = DateTime.now();
    _awaitingPong = false;
    _pongWatchdog?.cancel();
    _pongWatchdog = null;

    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      msg = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }
    unawaited(_dispatchFrame(msg));
  }

  Future<void> _dispatchFrame(Map<String, dynamic> msg) async {
    try {
      final type = msg['type'] as String? ?? '';
      final origin = msg['origin'] as String?;

      switch (type) {
        case 'hello':
          if (!_recoveringFromPongTimeout) {
            _attempt = 0;
          }
          if (_needsCatchupOnConnect) {
            _needsCatchupOnConnect = false;
            scheduleSync(Duration.zero, false);
            unawaited(checkNotifications(foreground: true).catchError((_) {}));
            unawaited(refreshWaveState().catchError((_) {}));
            notificationsVersion.value++;
          }
          break;

        case 'pong':
          _attempt = 0;
          _recoveringFromPongTimeout = false;
          break;

        case 'sync_doc':
          if (origin == Api.clientId) return;
          debugPrint('[ws] rx sync_doc ${msg['key']} rev=${msg['rev']}');
          scheduleSync(Duration.zero, false);
          break;

        case 'resync':
          scheduleSync(Duration.zero, false);
          unawaited(checkNotifications(foreground: true).catchError((_) {}));
          unawaited(refreshWaveState().catchError((_) {}));
          notificationsVersion.value++;
          break;

        case 'wave_state':
          if (origin == Api.clientId) return;
          applyRemoteWaveState(msg);
          break;

        case 'notify':
          unawaited(checkNotifications(foreground: true).catchError((_) {}));
          notificationsVersion.value++;
          final kind = msg['kind'] as String?;
          if (kind == 'comment' || kind == 'comment_like') {
            invalidateProfileCache();
            lastCommentEvent.value = msg;
            commentsVersion.value++;
            runApplyingRemoteSync(() => profileVersion.value++);
          } else if (kind == 'friend_request' || kind == 'friend_accept') {
            invalidateProfileCache();
            runApplyingRemoteSync(() => profileVersion.value++);
          }
          break;

        case 'comments_changed':
          if (origin == Api.clientId) return;
          invalidateProfileCache();
          lastCommentEvent.value = msg;
          commentsVersion.value++;
          final targetPid = (msg['profile_id'] as num?)?.toInt();
          final myId = Api.instance.account.value?.id;
          if (targetPid == null || (myId != null && targetPid == myId)) {
            runApplyingRemoteSync(() => profileVersion.value++);
          }
          break;

        case 'playlist_likes_changed':
          if (origin == Api.clientId) return;
          lastPlaylistLikeEvent.value = msg;
          break;

        case 'profile_changed':
          if (origin == Api.clientId) return;
          invalidateProfileCache();
          final what = msg['what'] as String?;
          if (what == 'account' || what == 'avatar' || what == 'banner' || msg['user'] is Map) {
            await Api.instance.refreshMe().catchError((_) => <String, dynamic>{});
          }
          runApplyingRemoteSync(() => profileVersion.value++);
          break;

        case 'follows_changed':
          if (origin == Api.clientId) return;
          invalidateProfileCache();
          await applyRemoteFollowsSnapshot(msg).catchError((_) => false);
          runApplyingRemoteSync(() => profileVersion.value++);
          break;

        case 'friends_changed':
        case 'friend_presence':
          if (origin == Api.clientId) return;
          invalidateProfileCache();
          runApplyingRemoteSync(() => profileVersion.value++);
          break;

        case 'remote_playback':
          lastRemotePlaybackEvent.value = msg;
          break;

        case 'playback_handoff':
          lastHandoffEvent.value = msg;
          break;
      }
    } catch (_) {}
  }
}
