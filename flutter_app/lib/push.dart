// Push wake-ups (Firebase Cloud Messaging). The server sends a silent data message
// the moment something happens (friend request, comment, like…); it wakes the app
// even when it is closed and runs the usual [checkNotifications], so texts,
// preferences and dedupe stay as they are. The 15-min WorkManager check and the
// in-app polling remain as a fallback (no Google services, push off on the server).
import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart' show FlutterError, TargetPlatform, defaultTargetPlatform, kDebugMode, kIsWeb;
import 'package:http/http.dart' as http;

import 'api.dart' show Api, apiBase;
import 'notifications.dart' show checkNotifications, initBackgroundNotifications, openNotificationPayload, showPush;

/// Runs in a background isolate when a push arrives with the app not in front.
@pragma('vm:entry-point')
Future<void> _onBackgroundPush(RemoteMessage m) async {
  await Firebase.initializeApp();
  await initBackgroundNotifications();
  // A notification push is already on screen (Android showed it): just move the mark.
  await checkNotifications(silent: m.notification != null);
}

String? _sent; // the token the server already has for the current account

Future<void> _register(String? token) async {
  if (token == null || token.isEmpty || !Api.instance.signedIn) return;
  if (_sent == '$token|${Api.instance.account.value?.id}') return;
  try {
    final r = await http
        .post(Uri.parse('$apiBase/api/push/token'),
            headers: {'Content-Type': 'application/json', ...Api.instance.authHeaders}, body: jsonEncode({'token': token}))
        .timeout(const Duration(seconds: 15));
    if (r.statusCode == 200) _sent = '$token|${Api.instance.account.value?.id}';
  } catch (_) {}
}

Future<void> initPush() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  try {
    await Firebase.initializeApp();
    _initCrashReports();
    FirebaseMessaging.onBackgroundMessage(_onBackgroundPush);
    final fm = FirebaseMessaging.instance;
    // In front: the same check (it shows the system notification as usual).
    FirebaseMessaging.onMessage.listen((m) {
      final n = m.notification;
      if (n != null) showPush(n.title ?? '', n.body ?? '', m.data['payload'] as String? ?? '');
      checkNotifications(silent: n != null, foreground: true);
    });
    // A tap on a push notification (app in the background, or started by the tap).
    FirebaseMessaging.onMessageOpenedApp.listen((m) => openNotificationPayload(m.data['payload'] as String? ?? ''));
    fm.getInitialMessage().then((m) {
      if (m != null) openNotificationPayload(m.data['payload'] as String? ?? '');
    });
    // ignore: deprecated_member_use
    fm.onTokenRefresh.listen(_register);
    // Signed in now or later (login, account switch): tell the server this device.
    // ignore: deprecated_member_use
    Future<void> sync() async => _register(await fm.getToken());
    Api.instance.account.addListener(() => unawaited(sync()));
    await sync();
  } catch (_) {
    // No Google Play services / Firebase unreachable: polling still works.
  }
}

/// Crashlytics: uncaught Flutter and Dart errors (Rust core errors arrive as Dart
/// exceptions) plus native crashes, tagged with the account so a report can be
/// matched to a friend's complaint. Off in debug builds.
void _initCrashReports() {
  final c = FirebaseCrashlytics.instance;
  c.setCrashlyticsCollectionEnabled(!kDebugMode);
  FlutterError.onError = c.recordFlutterFatalError;
  PlatformDispatcher.instance.onError = (e, st) {
    c.recordError(e, st, fatal: true);
    return true;
  };
  void tag() {
    final a = Api.instance.account.value;
    c.setUserIdentifier(a == null ? '' : a.username ?? 'id${a.id}');
  }

  Api.instance.account.addListener(tag);
  tag();
}
