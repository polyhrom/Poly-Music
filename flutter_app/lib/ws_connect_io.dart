// Native (Android / desktop / VM tests) WebSocket transport using `dart:io`.
import 'dart:async';
import 'dart:io';

Uri _buildWsUri(String apiBaseUrl) {
  final base = Uri.parse(apiBaseUrl);
  final scheme = base.scheme == 'https' ? 'wss' : 'ws';
  final cleanPath = base.path.endsWith('/') ? base.path.substring(0, base.path.length - 1) : base.path;
  return base.replace(scheme: scheme, path: '$cleanPath/api/ws', queryParameters: null);
}

/// Opens an authenticated `/api/ws` WebSocket using `Authorization: Bearer <token>`.
Future<({void Function(String data) send, Future<void> Function() close})> openPlatformWs({
  required String apiBaseUrl,
  required String? token,
  required Future<String?> Function() fetchTicket,
  required void Function(String message) onMessage,
  required void Function([Object? error]) onClosed,
}) async {
  if (token == null || token.isEmpty) {
    throw StateError('missing_token');
  }
  final uri = _buildWsUri(apiBaseUrl);
  var timedOut = false;
  final connectFuture = WebSocket.connect(
    uri.toString(),
    headers: {'Authorization': 'Bearer $token'},
  );
  unawaited(connectFuture.then(
    (lateWs) {
      if (timedOut) {
        unawaited(
          lateWs.close(WebSocketStatus.goingAway, 'timeout').catchError((_) {}),
        );
      }
    },
    onError: (_) {},
  ));
  final WebSocket ws;
  try {
    ws = await connectFuture.timeout(const Duration(seconds: 12));
  } on TimeoutException {
    timedOut = true;
    rethrow;
  }

  var closed = false;
  late final StreamSubscription<dynamic> sub;

  void finish([Object? error]) {
    if (closed) return;
    closed = true;
    onClosed(error);
  }

  sub = ws.listen(
    (dynamic data) {
      if (closed) return;
      if (data is String) {
        onMessage(data);
      }
    },
    onError: (Object error) => finish(error),
    onDone: () => finish(),
    cancelOnError: true,
  );

  return (
    send: (String data) {
      if (!closed && ws.readyState == WebSocket.open) {
        ws.add(data);
      }
    },
    close: () async {
      if (closed) return;
      closed = true;
      try {
        await sub.cancel();
      } catch (_) {}
      try {
        await ws.close(WebSocketStatus.normalClosure, 'bye').timeout(const Duration(seconds: 2));
      } catch (_) {}
    },
  );
}
