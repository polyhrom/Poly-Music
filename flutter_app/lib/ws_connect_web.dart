// Web (Flutter Web) WebSocket transport using `package:web` and `?t=<ticket>`.
import 'dart:async';
import 'dart:js_interop';

// `package:web` is present in `.dart_tool/package_config.json` as a transitive dependency.
// ignore: depend_on_referenced_packages
import 'package:web/web.dart' as web;

Uri _buildWsUri(String apiBaseUrl, String ticket) {
  final base = Uri.parse(apiBaseUrl);
  final scheme = base.scheme == 'https' ? 'wss' : 'ws';
  final cleanPath = base.path.endsWith('/') ? base.path.substring(0, base.path.length - 1) : base.path;
  return base.replace(
    scheme: scheme,
    path: '$cleanPath/api/ws',
    queryParameters: {'t': ticket},
  );
}

/// Opens an authenticated `/api/ws?t=<ticket>` WebSocket via browser `WebSocket`.
Future<({void Function(String data) send, Future<void> Function() close})> openPlatformWs({
  required String apiBaseUrl,
  required String? token,
  required Future<String?> Function() fetchTicket,
  required void Function(String message) onMessage,
  required void Function([Object? error]) onClosed,
}) async {
  final ticket = await fetchTicket();
  if (ticket == null || ticket.isEmpty) {
    throw StateError('missing_ws_ticket');
  }
  final uri = _buildWsUri(apiBaseUrl, ticket);
  final socket = web.WebSocket(uri.toString());

  final ready = Completer<void>();
  var opened = false;
  var closed = false;

  void cleanupHandlers() {
    socket.onopen = null;
    socket.onmessage = null;
    socket.onerror = null;
    socket.onclose = null;
  }

  void finish([Object? error]) {
    if (closed) return;
    closed = true;
    cleanupHandlers();
    if (!ready.isCompleted) {
      ready.completeError(error ?? StateError('ws_closed_before_open'));
    } else {
      onClosed(error);
    }
  }

  socket.onopen = ((web.Event _) {
    if (closed || opened) return;
    opened = true;
    if (!ready.isCompleted) ready.complete();
  }).toJS;

  socket.onmessage = ((web.MessageEvent e) {
    if (closed) return;
    final data = e.data;
    if (data != null && data.isA<JSString>()) {
      onMessage((data as JSString).toDart);
    }
  }).toJS;

  socket.onerror = ((web.Event _) {
    if (!opened) {
      finish(StateError('ws_connect_error'));
    }
  }).toJS;

  socket.onclose = ((web.CloseEvent e) {
    finish(e.wasClean ? null : StateError('ws_closed_${e.code}'));
  }).toJS;

  try {
    await ready.future.timeout(const Duration(seconds: 12));
  } catch (e) {
    if (!closed) {
      closed = true;
      cleanupHandlers();
      try {
        socket.close();
      } catch (_) {}
    }
    rethrow;
  }

  return (
    send: (String data) {
      if (!closed && socket.readyState == web.WebSocket.OPEN) {
        socket.send(data.toJS);
      }
    },
    close: () async {
      if (closed) return;
      closed = true;
      cleanupHandlers();
      try {
        socket.close();
      } catch (_) {}
    },
  );
}
