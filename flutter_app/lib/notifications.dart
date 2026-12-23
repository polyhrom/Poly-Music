import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Int64List;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:workmanager/workmanager.dart';

import 'api.dart' show Api, ApiException, apiBase;
import 'art.dart' show artProvider;
import 'feedback_sheet.dart' show showFeedbackSheet;
import 'i18n.dart' show appLang, tr;
import 'main.dart' show rootContext;
import 'player_extras.dart' show PillSwitch;
import 'poly_minimal_icons.dart';
import 'poly_settings_controls.dart' show PolySettingsButton, PolySettingsSwitch;
import 'profile_model.dart' show ProfileUser;
import 'profile_page.dart' show profileVersion;
import 'profile_view.dart' show relTime;
import 'settings_page.dart' show SettingsGroup, SettingsIcon, hapticsOn, settingsDivider, tick;
import 'shared_playlist_page.dart' show SharedPlaylistPage;
import 'social.dart' show invalidateProfileCache, loadFriends, openUserProfile, parseProfileUser;
import 'src/rust/api/library.dart' show getSetting, setSetting;
import 'theme.dart' show isFlowSurfacePreset;
import 'together.dart' show joinRoom;
import 'updater.dart'
    show AppUpdater, autoUpdateOn, localAppBuild, resolvePlatformRelease;

const _store = FlutterSecureStorage();
const _lastIdKey = 'notif_last_id_v1';
const _updateSeenKey = 'notif_update_seen_v1';

bool _notifInited = false;
int? _lastNotifAccountId;
final Map<String, String> _notifMemKv = <String, String>{};

String _scopedLastIdKey() {
  final uid = Api.instance.account.value?.id;
  return (uid != null && uid > 0) ? '${_lastIdKey}_$uid' : _lastIdKey;
}

Future<String> _resolveScopedLastIdKey() async {
  final uid = Api.instance.account.value?.id;
  if (uid != null && uid > 0) return '${_lastIdKey}_$uid';
  // Background WorkManager / FCM isolate has no in-memory Api.account; read cached user uid.
  try {
    final rawUser = await _store.read(key: 'poly_session_v1.user');
    if (rawUser != null && rawUser.isNotEmpty) {
      final decoded = jsonDecode(rawUser);
      if (decoded is Map) {
        final cachedUid = (decoded['id'] as num?)?.toInt() ?? 0;
        if (cachedUid > 0) return '${_lastIdKey}_$cachedUid';
      }
    }
  } catch (_) {}
  return _lastIdKey;
}

Future<String?> _readNotifKv(String key, {required bool allowRustFallback}) async {
  try {
    final v = await _store.read(key: key);
    if (v != null && v.isNotEmpty) {
      _notifMemKv[key] = v;
      return v;
    }
  } catch (_) {}
  final mem = _notifMemKv[key];
  if (mem != null && mem.isNotEmpty) return mem;
  if (allowRustFallback && !kIsWeb) {
    try {
      final v = await getSetting(key: key);
      if (v != null && v.isNotEmpty) {
        _notifMemKv[key] = v;
        return v;
      }
    } catch (_) {}
  }
  return null;
}

Future<void> _writeNotifKv(
  String key,
  String value, {
  required bool allowRustFallback,
}) async {
  _notifMemKv[key] = value;
  try {
    await _store.write(key: key, value: value);
  } catch (_) {}
  if (allowRustFallback && !kIsWeb) {
    try {
      await setSetting(key: key, value: value);
    } catch (_) {}
  }
}

Future<void> _clearNotifAccountState(int? prevAccountId) async {
  _notifMemKv.clear();
  try {
    await _store.delete(key: _lastIdKey);
  } catch (_) {}
  if (!kIsWeb) {
    try {
      await setSetting(key: _lastIdKey, value: '');
    } catch (_) {}
  }
  if (prevAccountId != null && prevAccountId > 0) {
    final scoped = '${_lastIdKey}_$prevAccountId';
    try {
      await _store.delete(key: scoped);
    } catch (_) {}
    if (!kIsWeb) {
      try {
        await setSetting(key: scoped, value: '');
      } catch (_) {}
    }
  }
}

/// Unread server notification count shown on the Home bell badge (`1..99+`).
final ValueNotifier<int> unreadNotifications = ValueNotifier<int>(0);

final Int64List _lobbyInviteVibration = Int64List.fromList(const [0, 45, 60, 35]);

/// Crisp double-pulse haptic feedback on incoming «Слушать вместе» lobby invites.
void triggerLobbyInviteHaptic() {
  if (!hapticsOn.value) return;
  HapticFeedback.mediumImpact();
  Future.delayed(const Duration(milliseconds: 90), () {
    if (hapticsOn.value) HapticFeedback.lightImpact();
  });
}

class InviteExceptions {
  InviteExceptions({
    this.mode = 'disallow',
    List<int>? userIds,
  }) : userIds = userIds ?? <int>[];

  /// 'disallow' («Все друзья, кроме…») | 'allow' («Только выбранные друзья»)
  String mode;
  List<int> userIds;

  factory InviteExceptions.fromJson(Object? raw) {
    if (raw is! Map) return InviteExceptions();
    final m = raw['mode'] == 'allow' ? 'allow' : 'disallow';
    final seen = <int>{};
    final ids = <int>[];
    final list = raw['user_ids'];
    if (list is List) {
      for (final x in list) {
        if (x is num) {
          final id = x.toInt();
          if (id > 0 && seen.add(id)) ids.add(id);
        }
      }
    }
    return InviteExceptions(mode: m, userIds: ids);
  }

  Map<String, dynamic> toJson() => {
        'mode': mode,
        'user_ids': userIds,
      };
}

class NotifyPrefs {
  NotifyPrefs({
    this.friends = true,
    this.comments = true,
    this.commentLikes = true,
    this.playlistLikes = true,
    this.updates = true,
    this.lobbyInviteNotify = true,
    this.lobbyInvitePrivacy = 'friends',
    InviteExceptions? lobbyInviteExceptions,
  }) : lobbyInviteExceptions = lobbyInviteExceptions ?? InviteExceptions();

  bool friends;
  bool comments;
  bool commentLikes;
  bool playlistLikes;
  bool updates;
  bool lobbyInviteNotify;
  String lobbyInvitePrivacy; // 'friends' | 'exceptions' | 'nobody'
  InviteExceptions lobbyInviteExceptions;

  factory NotifyPrefs.fromJson(Map<String, dynamic> j) => NotifyPrefs(
        friends: j['friends'] != false,
        comments: j['comments'] != false,
        commentLikes: j['comment_likes'] != false,
        playlistLikes: j['playlist_likes'] != false,
        updates: j['updates'] != false,
        lobbyInviteNotify: j['lobby_invite_notify'] != false,
        lobbyInvitePrivacy: const ['friends', 'exceptions', 'nobody'].contains(j['lobby_invite_privacy'])
            ? j['lobby_invite_privacy'] as String
            : 'friends',
        lobbyInviteExceptions: InviteExceptions.fromJson(j['lobby_invite_exceptions']),
      );

  Map<String, dynamic> toJson() => {
        'friends': friends,
        'comments': comments,
        'comment_likes': commentLikes,
        'playlist_likes': playlistLikes,
        'updates': updates,
        'lobby_invite_notify': lobbyInviteNotify,
        'lobby_invite_privacy': lobbyInvitePrivacy,
        'lobby_invite_exceptions': lobbyInviteExceptions.toJson(),
      };
}

Future<NotifyPrefs> loadNotifyPrefs() async {
  final r = await http.get(
    Uri.parse('$apiBase/api/notifications/prefs'),
    headers: Api.instance.authHeaders,
  ).timeout(const Duration(seconds: 15));
  if (r.statusCode != 200) return NotifyPrefs();
  return NotifyPrefs.fromJson(jsonDecode(r.body) as Map<String, dynamic>);
}

Future<NotifyPrefs> saveNotifyPrefs(NotifyPrefs p) async {
  final j = await Api.instance.putNotifyPrefs(p.toJson());
  return NotifyPrefs.fromJson(j);
}

Future<NotifyPrefs> patchNotifyPrefs(Map<String, dynamic> patch) async {
  final j = await Api.instance.putNotifyPrefs(patch);
  return NotifyPrefs.fromJson(j);
}

String lobbyInvitePrivacySubtitle(NotifyPrefs p) {
  switch (p.lobbyInvitePrivacy) {
    case 'nobody':
      return tr('Никто');
    case 'exceptions':
      final n = p.lobbyInviteExceptions.userIds.length;
      final label = p.lobbyInviteExceptions.mode == 'allow' ? tr('Только выбранные') : tr('Исключения');
      return '$label ($n)';
    default:
      return tr('Только друзья');
  }
}

final _plugin = FlutterLocalNotificationsPlugin();

Future<void> _show(
  String title,
  String body,
  int id,
  String channel,
  String channelName,
  String channelDesc,
  String payload, {
  Int64List? vibrationPattern,
}) async {
  if (kIsWeb) return;
  final isAndroid = defaultTargetPlatform == TargetPlatform.android;
  final isWindows = defaultTargetPlatform == TargetPlatform.windows;
  final isLinux = defaultTargetPlatform == TargetPlatform.linux;
  if (!isAndroid && !isWindows && !isLinux) return;
  try {
    await _plugin.show(
      id: id,
      title: title,
      body: body.isEmpty ? null : body,
      notificationDetails: NotificationDetails(
        android: isAndroid
            ? AndroidNotificationDetails(
                channel,
                channelName,
                channelDescription: channelDesc,
                importance: Importance.high,
                priority: Priority.high,
                enableVibration: true,
                vibrationPattern: vibrationPattern,
              )
            : null,
        windows: isWindows ? const WindowsNotificationDetails() : null,
        linux: isLinux ? const LinuxNotificationDetails() : null,
      ),
      payload: payload,
    );
  } catch (_) {}
}

String _notifTr(String ru, String en) => appLang.value == 'en' ? en : ru;

String _cleanSystemReplyText(String raw) => raw
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
    .replaceAll(RegExp(r'</?[a-zA-Z0-9]+(?:\s[^>]*)?>'), '')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&amp;', '&')
    .trim();

int? _parseTicketIdFromRef(String? ref) {
  if (ref == null || ref.isEmpty) return null;
  final parts = ref.split(':');
  if (parts.length >= 2 && (parts[0] == 'ticket' || parts[0] == 't')) {
    final id = int.tryParse(parts[1]);
    return (id != null && id > 0) ? id : null;
  }
  return null;
}

bool _tryRouteFeedbackPayload(String payload) {
  if (payload != 'feedback' && !payload.startsWith('ticket:')) return false;
  final tid = _parseTicketIdFromRef(payload);
  final ctx = rootContext;
  if (ctx != null && ctx.mounted) {
    showFeedbackSheet(ctx, initialKind: 'my', initialTicketId: tid);
  } else {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final readyCtx = rootContext;
      if (readyCtx != null && readyCtx.mounted) {
        showFeedbackSheet(readyCtx, initialKind: 'my', initialTicketId: tid);
      }
    });
  }
  return true;
}

/// A push the phone shows itself (server-sent text) — shown by us only while the app
/// is in front, where Android leaves it to the app.
Future<void> showPush(String title, String body, String payload) {
  if (payload.startsWith('r:')) {
    return _show(
      title,
      body,
      payload.hashCode & 0x7fff,
      'poly_lobby_invite_v1',
      'Приглашения в лобби',
      'Приглашения послушать музыку вместе',
      payload,
      vibrationPattern: _lobbyInviteVibration,
    );
  }
  if (payload == 'feedback' || payload.startsWith('ticket:')) {
    return _show(
      title,
      _cleanSystemReplyText(body),
      payload.hashCode & 0x7fff,
      'poly_support_v1',
      _notifTr('Обращения и поддержка', 'Support & feedback'),
      _notifTr('Ответы и статусы по баг-репортам и идеям', 'Replies and updates on bug reports and ideas'),
      payload,
    );
  }
  return _show(
    title,
    body,
    payload.hashCode & 0x7fff,
    'poly_social',
    'Друзья и комментарии',
    'Уведомления о друзьях и комментариях',
    payload,
  );
}

void Function(String payload)? _onOpen;
String? _pendingOpen;

/// A tapped push notification: route it like a tapped local one (kept until the app is ready).
void openNotificationPayload(String payload) {
  if (payload.isEmpty) return;
  if (_onOpen != null && _tryRouteFeedbackPayload(payload)) return;
  final f = _onOpen;
  if (f == null) {
    _pendingOpen = payload;
  } else {
    f(payload);
  }
}

/// [silent]: only move the «seen» mark (the pushes were already shown by the phone).
Future<void> checkNotifications({String? token, bool silent = false, bool foreground = false}) async {
  try {
    if (kIsWeb) {
      if (!Api.instance.signedIn) {
        unreadNotifications.value = 0;
        return;
      }
      final data = await Api.instance.notifications(after: 0);
      final unread = (data['unread_count'] as num?)?.toInt();
      if (unread != null) unreadNotifications.value = unread;
      return;
    }

    final apiTok = Api.instance.token;
    final hasInProcessSession = apiTok != null && apiTok.isNotEmpty;
    token ??= hasInProcessSession ? apiTok : null;
    if (token == null || token.isEmpty) {
      // Background WorkManager isolate has no in-memory Api session; read secure store there.
      try {
        token = await _store.read(key: 'poly_session_v1');
      } catch (_) {}
    }
    if (token == null || token.isEmpty) {
      unreadNotifications.value = 0;
      return;
    }

    final headers = {
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
    };

    final lastIdKey = await _resolveScopedLastIdKey();
    final allowRustFallback = foreground || hasInProcessSession;
    final lastRaw = await _readNotifKv(lastIdKey, allowRustFallback: allowRustFallback);
    final after = lastRaw == null ? 0 : int.tryParse(lastRaw) ?? 0;
    final firstRun = lastRaw == null;

    final r = await http.get(
      Uri.parse('$apiBase/api/notifications?after=$after'),
      headers: headers,
    ).timeout(const Duration(seconds: 15));
    if (r.statusCode != 200) return;

    final data = jsonDecode(r.body) as Map<String, dynamic>;
    final latestId = (data['latest_id'] as num?)?.toInt() ?? 0;
    final unread = (data['unread_count'] as num?)?.toInt();
    if (unread != null) unreadNotifications.value = unread;
    final prefs = NotifyPrefs.fromJson((data['prefs'] as Map<String, dynamic>?) ?? {});

    if (firstRun) {
      await _writeNotifKv(lastIdKey, latestId.toString(), allowRustFallback: allowRustFallback);
      return;
    }

    final items = (data['items'] as List<dynamic>?) ?? [];
    var vibratedInvite = false;
    for (final item in items) {
      final m = item as Map<String, dynamic>;
      final id = (m['id'] as num).toInt();
      final kind = m['kind'] as String? ?? '';
      if (kind == 'listen_invite' && !prefs.lobbyInviteNotify) continue;
      if (foreground && !vibratedInvite && kind == 'listen_invite' && prefs.lobbyInviteNotify) {
        vibratedInvite = true;
        triggerLobbyInviteHaptic();
      }
      final actor = (m['actor'] as Map<String, dynamic>?) ?? {};
      final rawUser = actor['username'] as String?;
      final actorId = (actor['id'] as num?)?.toInt() ?? 0;
      final actorHandle = (rawUser != null && rawUser.isNotEmpty)
          ? rawUser
          : ((actor['handle'] as String?) ?? (actorId > 0 ? 'id:$actorId' : ''));
      final actorName = (actor['name'] as String?) ?? rawUser ?? '';
      final ref = m['ref'] as String?;
      final text = m['text'] as String? ?? '';
      // Already on the phone as a push notification (or just catching up the mark).
      if (silent || m['pushed'] == true) continue;

      String title, body, payload;
      var channel = 'poly_social';
      var channelName = 'Друзья и комментарии';
      var channelDesc = 'Уведомления о друзьях и комментариях';
      Int64List? vib;
      switch (kind) {
        case 'friend_request':
          title = '$actorName хочет добавить тебя в друзья';
          body = 'Открой профиль, чтобы принять';
          payload = 'u:$actorHandle';
          break;
        case 'friend_accept':
          title = '$actorName теперь в друзьях';
          body = '';
          payload = 'u:$actorHandle';
          break;
        case 'comment':
          title = '$actorName оставил(а) комментарий в профиле';
          body = text;
          payload = 'u:$actorHandle';
          break;
        case 'comment_like':
          title = '$actorName нравится твой комментарий';
          body = text;
          payload = 'u:$actorHandle';
          break;
        case 'listen_invite':
          title = '$actorName зовёт слушать вместе';
          body = 'Нажми, чтобы присоединиться';
          payload = 'r:$ref';
          channel = 'poly_lobby_invite_v1';
          channelName = 'Приглашения в лобби';
          channelDesc = 'Приглашения послушать музыку вместе';
          vib = _lobbyInviteVibration;
          break;
        case 'playlist_like':
          title = '$actorName нравится твой плейлист';
          body = text;
          payload = 'p:$ref';
          break;
        case 'system_reply':
          final cleaned = _cleanSystemReplyText(text);
          final tid = _parseTicketIdFromRef(ref);
          title = tid != null
              ? _notifTr('Ответ команды Poly Music · #$tid', 'Reply from Poly Music · #$tid')
              : _notifTr('Ответ команды Poly Music', 'Reply from Poly Music');
          body = cleaned.isEmpty
              ? _notifTr('Обновлён статус вашего обращения', 'Your ticket status was updated')
              : cleaned;
          payload = (ref != null && ref.startsWith('ticket:')) ? ref : 'feedback';
          channel = 'poly_support_v1';
          channelName = _notifTr('Обращения и поддержка', 'Support & feedback');
          channelDesc = _notifTr(
            'Ответы и статусы по баг-репортам и идеям',
            'Replies and updates on bug reports and ideas',
          );
          break;
        default:
          continue;
      }

      await _show(title, body, id % 100000, channel, channelName, channelDesc, payload, vibrationPattern: vib);
      if (foreground) {
        final ctx = rootContext;
        if (ctx != null && ctx.mounted) {
          final msg = body.trim().isEmpty ? title : '$title: $body';
          ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
            SnackBar(
              content: Text(msg, maxLines: 2, overflow: TextOverflow.ellipsis),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 3),
            ),
          );
        }
      }
    }

    await _writeNotifKv(lastIdKey, latestId.toString(), allowRustFallback: allowRustFallback);

    if (prefs.updates) {
      try {
        final vr = await http.get(
          Uri.parse('$apiBase/api/app/version'),
          headers: headers,
        ).timeout(const Duration(seconds: 15));
        if (vr.statusCode == 200) {
          final v = jsonDecode(vr.body) as Map<String, dynamic>;
          final rel = resolvePlatformRelease(v);
          final info = await PackageInfo.fromPlatform();

          if (rel != null && rel.buildNumber > localAppBuild(info.buildNumber)) {
            if (foreground && autoUpdateOn.value) {
              unawaited(
                AppUpdater.instance.checkForUpdates(
                  silent: true,
                  allowBackgroundDownload: true,
                ),
              );
            }
            final seen = await _readNotifKv(_updateSeenKey, allowRustFallback: allowRustFallback);
            if (seen != rel.versionCode.toString()) {
              await _show(
                'Вышла Poly Music ${rel.versionName}',
                rel.notes.isEmpty ? 'Открой настройки, чтобы обновить' : rel.notes,
                900001,
                'poly_updates',
                'Обновления',
                'Уведомления о новых версиях',
                'update',
              );
              await _writeNotifKv(
                _updateSeenKey,
                rel.versionCode.toString(),
                allowRustFallback: allowRustFallback,
              );
            }
          }
        }
      } catch (_) {}
    }
  } catch (_) {}
}

/// For a background isolate (WorkManager task, push wake-up): just enough to show.
Future<void> initBackgroundNotifications() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  await _plugin.initialize(
    settings: const InitializationSettings(
      android: AndroidInitializationSettings('@drawable/ic_star_mono'),
    ),
  );
}

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, input) async {
    await initBackgroundNotifications();
    await checkNotifications();
    return true;
  });
}

Timer? _pollTimer;

Future<void> initNotifications({required void Function(String payload) onOpen}) async {
  void dispatchOpen(String payload) {
    if (_tryRouteFeedbackPayload(payload)) return;
    onOpen(payload);
  }

  _onOpen = dispatchOpen;
  if (WidgetsBinding.instance.runtimeType.toString().contains('Test')) return;
  final pending = _pendingOpen;
  _pendingOpen = null;
  if (pending != null) Future.microtask(() => _onOpen?.call(pending));
  if (_notifInited) return;
  _notifInited = true;
  _lastNotifAccountId = Api.instance.account.value?.id;
  Api.instance.account.addListener(() {
    final nextId = Api.instance.account.value?.id;
    final prevId = _lastNotifAccountId;
    if (!Api.instance.signedIn) {
      unreadNotifications.value = 0;
      _lastNotifAccountId = null;
      unawaited(_clearNotifAccountState(prevId));
    } else {
      if (prevId != null && nextId != null && prevId != nextId) {
        _notifMemKv.clear();
      }
      _lastNotifAccountId = nextId;
      unawaited(checkNotifications(foreground: true));
    }
  });
  if (kIsWeb) {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (Api.instance.signedIn) checkNotifications(foreground: true);
    });
    if (Api.instance.signedIn) unawaited(checkNotifications(foreground: true));
    return;
  }
  final isAndroid = defaultTargetPlatform == TargetPlatform.android;
  final isWindows = defaultTargetPlatform == TargetPlatform.windows;
  final isLinux = defaultTargetPlatform == TargetPlatform.linux;
  if (isAndroid || isWindows || isLinux) {
    try {
      final initialized = await _plugin.initialize(
            settings: InitializationSettings(
              android: isAndroid
                  ? const AndroidInitializationSettings('@drawable/ic_star_mono')
                  : null,
              windows: isWindows
                  ? const WindowsInitializationSettings(
                      appName: 'Poly Music',
                      appUserModelId: 'com.polyhrom.poly_music',
                      guid: '7a4c2d81-5f3b-4c6e-9a12-8b3d4e5f6a7b',
                    )
                  : null,
              linux: isLinux
                  ? const LinuxInitializationSettings(
                      defaultActionName: 'Open notification',
                    )
                  : null,
            ),
            onDidReceiveNotificationResponse: (NotificationResponse r) {
              if (r.payload != null) _onOpen?.call(r.payload!);
            },
          ) ??
          false;
      if (initialized) {
        final launchDetails = await _plugin.getNotificationAppLaunchDetails();
        if (launchDetails != null && launchDetails.didNotificationLaunchApp) {
          final payload = launchDetails.notificationResponse?.payload;
          if (payload != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _onOpen?.call(payload);
            });
          }
        }
      }
    } catch (_) {}
  }

  if (isAndroid) {
    try {
      await _plugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
    } catch (_) {}

    try {
      await Workmanager().initialize(callbackDispatcher);
      await Workmanager().registerPeriodicTask(
        'poly-notify',
        'poly-notify',
        frequency: const Duration(minutes: 15),
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
      );
    } catch (_) {}
  }

  AppUpdater.instance.onBackgroundUpdateReady = (rel, {required bool installedInPlace}) {
    final title = installedInPlace
        ? _notifTr(
            'Обновление Poly Music ${rel.versionName} готово',
            'Poly Music ${rel.versionName} update ready',
          )
        : _notifTr(
            'Обновление Poly Music ${rel.versionName} загружено',
            'Poly Music ${rel.versionName} downloaded',
          );
    final body = installedInPlace
        ? _notifTr(
            'Перезапусти приложение, чтобы перейти на новую версию',
            'Restart the app to apply the new version',
          )
        : _notifTr(
            'Открой настройки и нажми «Установить»',
            'Open Settings and click Install',
          );
    unawaited(
      _show(
        title,
        body,
        900002,
        'poly_updates',
        'Обновления',
        'Уведомления о новых версиях',
        'update',
      ),
    );
  };
  AppUpdater.instance.startAutoCheckLoop();

  _pollTimer?.cancel();
  _pollTimer = Timer.periodic(const Duration(seconds: 20), (_) {
    if (Api.instance.signedIn) checkNotifications(foreground: true);
  });
  if (Api.instance.signedIn) checkNotifications(foreground: true);

  WidgetsBinding.instance.addObserver(_lifecycle);
}

final _lifecycle = _AppLifecycleListener();

class _AppLifecycleListener extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (Api.instance.signedIn) checkNotifications(foreground: true);
    }
  }
}

class NotificationSettingsPage extends StatefulWidget {
  const NotificationSettingsPage({super.key});

  @override
  State<NotificationSettingsPage> createState() => _NotificationSettingsPageState();
}

class _NotificationSettingsPageState extends State<NotificationSettingsPage> {
  NotifyPrefs? _prefs;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!Api.instance.signedIn) {
      setState(() => _prefs = null);
      return;
    }
    try {
      final p = await loadNotifyPrefs();
      if (mounted) setState(() => _prefs = p);
    } catch (_) {
      if (mounted) setState(() => _prefs = NotifyPrefs());
    }
  }

  Future<void> _toggle(String key, bool value) async {
    final p = _prefs;
    if (p == null || _saving) return;

    final old = switch (key) {
      'friends' => p.friends,
      'comments' => p.comments,
      'comment_likes' => p.commentLikes,
      'playlist_likes' => p.playlistLikes,
      'lobby_invite_notify' => p.lobbyInviteNotify,
      'updates' => p.updates,
      _ => false,
    };

    setState(() {
      switch (key) {
        case 'friends':
          p.friends = value;
          break;
        case 'comments':
          p.comments = value;
          break;
        case 'comment_likes':
          p.commentLikes = value;
          break;
        case 'playlist_likes':
          p.playlistLikes = value;
          break;
        case 'lobby_invite_notify':
          p.lobbyInviteNotify = value;
          break;
        case 'updates':
          p.updates = value;
          break;
      }
    });

    _saving = true;
    try {
      final saved = await patchNotifyPrefs({key: value});
      if (mounted) setState(() => _prefs = saved);
    } catch (_) {
      if (mounted) {
        setState(() {
          switch (key) {
            case 'friends':
              p.friends = old;
              break;
            case 'comments':
              p.comments = old;
              break;
            case 'comment_likes':
              p.commentLikes = old;
              break;
            case 'playlist_likes':
              p.playlistLikes = old;
              break;
            case 'lobby_invite_notify':
              p.lobbyInviteNotify = old;
              break;
            case 'updates':
              p.updates = old;
              break;
          }
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось сохранить'))),
        );
      }
    } finally {
      _saving = false;
    }
  }

  Widget _switchRow({
    required IconData icon,
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return ListTile(
      tileColor: Colors.transparent,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      leading: SettingsIcon(icon),
      title: Text(title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
      subtitle: subtitle == null ? null : Text(subtitle, style: const TextStyle(fontSize: 12)),
      trailing: PolySettingsSwitch(
        value: value,
        onChanged: (v) {
          tick();
          onChanged(v);
        },
      ),
      onTap: () {
        tick();
        onChanged(!value);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flow = isFlowSurfacePreset();
    final bg = flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null;

    if (!Api.instance.signedIn) {
      return Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          title: Text(tr('Уведомления')),
        ),
        body: Center(child: Text(tr('Войди в аккаунт, чтобы получать уведомления'))),
      );
    }

    if (_prefs == null) {
      return Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          title: Text(tr('Уведомления')),
        ),
        body: const Center(child: PolyLiquidLoader()),
      );
    }

    final p = _prefs!;

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        title: Text(tr('Уведомления')),
        actions: [
          IconButton(
            tooltip: tr('Все уведомления'),
            icon: PolyMinimalIcon(
              PolyIconKind.bell,
              size: 19,
              color: isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012),
            ),
            onPressed: () => showNotificationsSheet(context),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
        children: [
          SettingsGroup(
            title: tr('Оповещения'),
            rows: [
              _switchRow(
                icon: Icons.person_add_rounded,
                title: tr('Заявки в друзья'),
                subtitle: tr('Новые заявки и принятые'),
                value: p.friends,
                onChanged: (v) => _toggle('friends', v),
              ),
              settingsDivider(cs),
              _switchRow(
                icon: Icons.group_rounded,
                title: tr('Приглашения в лобби'),
                subtitle: tr('Уведомления о приглашениях в общее лобби'),
                value: p.lobbyInviteNotify,
                onChanged: (v) => _toggle('lobby_invite_notify', v),
              ),
              settingsDivider(cs),
              _switchRow(
                icon: Icons.forum_rounded,
                title: tr('Комментарии в профиле'),
                value: p.comments,
                onChanged: (v) => _toggle('comments', v),
              ),
              settingsDivider(cs),
              _switchRow(
                icon: Icons.favorite_rounded,
                title: tr('Лайки комментариев'),
                subtitle: tr('Когда кому-то нравится твой комментарий'),
                value: p.commentLikes,
                onChanged: (v) => _toggle('comment_likes', v),
              ),
              settingsDivider(cs),
              _switchRow(
                icon: Icons.queue_music_rounded,
                title: tr('Лайки плейлистов'),
                value: p.playlistLikes,
                onChanged: (v) => _toggle('playlist_likes', v),
              ),
              settingsDivider(cs),
              _switchRow(
                icon: Icons.system_update_rounded,
                title: tr('Новые версии'),
                subtitle: tr('Когда выходит обновление приложения'),
                value: p.updates,
                onChanged: (v) => _toggle('updates', v),
              ),
            ],
          ),
          SettingsGroup(
            title: tr('Приватность лобби'),
            rows: [
              ListTile(
                tileColor: Colors.transparent,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                leading: const SettingsIcon(Icons.lock_person_rounded),
                title: Text(tr('Кто может звать в лобби'), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                subtitle: Text(lobbyInvitePrivacySubtitle(p), style: const TextStyle(fontSize: 12)),
                trailing: PolyMinimalIcon(
                  PolyIconKind.chevronRight,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
                onTap: () => showLobbyInvitePrivacySheet(
                  context,
                  prefs: p,
                  onSaved: (saved) {
                    if (mounted) setState(() => _prefs = saved);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              tr('Проверяется при открытии приложения и примерно раз в 15 минут в фоне'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

class _NotifItem {
  _NotifItem({
    required this.id,
    required this.kind,
    required this.actor,
    required this.text,
    required this.ref,
    required this.at,
  });

  final int id;
  final String kind;
  final ProfileUser actor;
  final String text;
  final String? ref;
  final DateTime? at;
}

Future<void> showNotificationsSheet(BuildContext context) {
  unreadNotifications.value = 0;
  if (Api.instance.signedIn) {
    unawaited(Api.instance.markNotificationsRead().catchError((_) => <String, dynamic>{}));
  }
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final flow = isFlowSurfacePreset();
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null,
    builder: (_) => const NotificationsSheet(),
  );
}

class NotificationsSheet extends StatefulWidget {
  const NotificationsSheet({super.key});

  @override
  State<NotificationsSheet> createState() => _NotificationsSheetState();
}

class _NotificationsSheetState extends State<NotificationsSheet> {
  List<_NotifItem>? _items;
  final Set<int> _friendIds = {};
  final Set<int> _acceptedIds = {};
  final Set<int> _busyIds = {};
  bool _error = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!Api.instance.signedIn) {
      setState(() => _items = const []);
      return;
    }
    try {
      final res = await Future.wait<dynamic>([
        Api.instance.notifications(after: 0),
        loadFriends().then<dynamic>((v) => v, onError: (_) => null),
      ], eagerError: false);
      final data = res[0] as Map<String, dynamic>;
      try {
        final fr = await loadFriends(cachedOnly: true);
        _friendIds.addAll(fr.friends.map((u) => u.id));
      } catch (_) {}
      try {
        final fr = res[1];
        if (fr != null) {
          _friendIds
            ..clear()
            ..addAll((fr as dynamic).friends.map<int>((ProfileUser u) => u.id));
        }
      } catch (_) {}
      final rawItems = (data['items'] as List<dynamic>?) ?? const [];
      final parsed = <_NotifItem>[];
      for (final raw in rawItems.reversed) {
        if (raw is! Map<String, dynamic>) continue;
        final actorMap = (raw['actor'] as Map<String, dynamic>?) ?? const {};
        final actor = parseProfileUser(actorMap);
        final ts = (raw['at'] as num?)?.toInt() ?? (raw['created_at'] as num?)?.toInt();
        DateTime? at;
        if (ts != null && ts > 0) {
          at = DateTime.fromMillisecondsSinceEpoch(ts < 100000000000 ? ts * 1000 : ts);
        }
        parsed.add(_NotifItem(
          id: (raw['id'] as num?)?.toInt() ?? 0,
          kind: raw['kind'] as String? ?? '',
          actor: actor,
          text: raw['text'] as String? ?? '',
          ref: raw['ref'] as String?,
          at: at,
        ));
      }
      if (!mounted) return;
      setState(() {
        _items = parsed;
        _error = false;
      });
      final latestId = (data['latest_id'] as num?)?.toInt();
      unreadNotifications.value = 0;
      if (Api.instance.signedIn) {
        unawaited(Api.instance.markNotificationsRead(seenId: latestId).catchError((_) => <String, dynamic>{}));
      }
      if (!kIsWeb && latestId != null && latestId > 0) {
        unawaited(
          _writeNotifKv(
            _scopedLastIdKey(),
            latestId.toString(),
            allowRustFallback: true,
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _items = const [];
          _error = true;
        });
      }
    }
  }

  Future<void> _accept(_NotifItem n) async {
    final u = n.actor;
    if (u.handle.isEmpty || _busyIds.contains(u.id)) return;
    tick();
    setState(() => _busyIds.add(u.id));
    try {
      await Api.instance.addFriend(u.handle);
      invalidateProfileCache();
      profileVersion.value++;
      if (!mounted) return;
      setState(() {
        _busyIds.remove(u.id);
        _acceptedIds.add(u.id);
        _friendIds.add(u.id);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove(u.id));
      final msg = e is ApiException && e.message != 'network' ? e.message : tr('Не получилось — проверь интернет');
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  String _subtitle(_NotifItem n) => switch (n.kind) {
        'friend_request' => tr('хочет добавить тебя в друзья'),
        'friend_accept' => tr('теперь у тебя в друзьях'),
        'comment' => n.text.isNotEmpty ? '«${n.text}»' : tr('оставил(а) комментарий в профиле'),
        'comment_like' => tr('оценил(а) твой комментарий'),
        'listen_invite' => tr('зовёт слушать вместе'),
        'playlist_like' => tr('оценил(а) твой плейлист'),
        'system_reply' => () {
          final cleaned = _cleanSystemReplyText(n.text);
          return cleaned.isEmpty
              ? _notifTr('Обновлён статус вашего обращения', 'Your ticket status was updated')
              : cleaned;
        }(),
        _ => n.text,
      };

  void _openItem(BuildContext sheetCtx, _NotifItem n) {
    switch (n.kind) {
      case 'listen_invite':
        if (n.ref != null && n.ref!.isNotEmpty) {
          Navigator.pop(sheetCtx);
          joinRoom(context, n.ref!);
        }
        break;
      case 'playlist_like':
        if (n.ref != null && n.ref!.isNotEmpty) {
          Navigator.of(context).push(MaterialPageRoute(builder: (_) => SharedPlaylistPage(code: n.ref!)));
        }
        break;
      case 'system_reply':
        final tid = _parseTicketIdFromRef(n.ref);
        final hostCtx = rootContext ?? Navigator.of(sheetCtx, rootNavigator: true).context;
        Navigator.pop(sheetCtx);
        if (hostCtx.mounted) {
          showFeedbackSheet(hostCtx, initialKind: 'my', initialTicketId: tid);
        }
        break;
      default:
        openUserProfile(context, n.actor.handle, initial: n.actor);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: appLang,
      builder: (context, _, _) {
        final cs = Theme.of(context).colorScheme;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final flow = isFlowSurfacePreset();
        final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
        final solidBg = flow
            ? ink.withValues(alpha: isDark ? 0.08 : 0.07)
            : Color.alphaBlend(cs.primaryContainer.withValues(alpha: 1.0), cs.surface.withValues(alpha: 1.0));
        final items = _items;

        return DraggableScrollableSheet(
          initialChildSize: 0.68,
          minChildSize: 0.45,
          maxChildSize: 0.92,
          expand: false,
          builder: (sheetCtx, ctrl) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                child: Row(
                  children: [
                    const SettingsIcon(Icons.notifications_rounded),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        tr('Уведомления'),
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: !Api.instance.signedIn
                    ? Center(child: Text(tr('Войди в аккаунт, чтобы получать уведомления'), style: TextStyle(color: cs.onSurfaceVariant)))
                    : items == null
                        ? const Center(child: PolyLiquidLoader())
                        : items.isEmpty
                            ? Center(
                                child: Text(
                                  _error ? tr('Не получилось — проверь интернет') : tr('Новых уведомлений пока нет'),
                                  style: TextStyle(color: cs.onSurfaceVariant),
                                ),
                              )
                            : ListView.separated(
                                controller: ctrl,
                                padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                                itemCount: items.length,
                                separatorBuilder: (_, _) => flow ? settingsDivider(cs) : const SizedBox(height: 6),
                                itemBuilder: (_, i) {
                                  final n = items[i];
                                  final isSystemReply = n.kind == 'system_reply';
                                  final ticketId = isSystemReply ? _parseTicketIdFromRef(n.ref) : null;
                                  final u = n.actor;
                                  final isAccepted = _acceptedIds.contains(u.id) || _friendIds.contains(u.id);
                                  final busy = _busyIds.contains(u.id);
                                  return Material(
                                    color: flow ? Colors.transparent : cs.surfaceContainer,
                                    borderRadius: BorderRadius.circular(flow ? 12 : 22),
                                    clipBehavior: Clip.antiAlias,
                                    child: ListTile(
                                      tileColor: Colors.transparent,
                                      contentPadding: EdgeInsets.symmetric(horizontal: flow ? 4 : 14, vertical: 4),
                                      leading: isSystemReply
                                          ? CircleAvatar(
                                              radius: 20,
                                              backgroundColor: flow ? solidBg : cs.primaryContainer,
                                              foregroundColor: flow ? ink : cs.onPrimaryContainer,
                                              child: const Icon(Icons.support_agent_rounded, size: 20),
                                            )
                                          : CircleAvatar(
                                              radius: 20,
                                              backgroundColor: solidBg,
                                              foregroundColor: flow ? ink : cs.onPrimaryContainer,
                                              foregroundImage: u.avatarUrl != null ? artProvider(u.avatarUrl!, size: 44) : null,
                                              child: Text(
                                                (u.name.isEmpty ? '?' : u.name).characters.first.toUpperCase(),
                                                style: const TextStyle(fontWeight: FontWeight.w700),
                                              ),
                                            ),
                                      title: Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              isSystemReply
                                                  ? _notifTr('Поддержка Poly Music', 'Poly Music Support')
                                                  : (u.name.isEmpty ? (u.username ?? 'Poly Music') : u.name),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5),
                                            ),
                                          ),
                                          if (ticketId != null) ...[
                                            const SizedBox(width: 6),
                                            Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                              decoration: ShapeDecoration(
                                                color: flow ? ink.withValues(alpha: 0.08) : cs.primary.withValues(alpha: 0.14),
                                                shape: const StadiumBorder(),
                                              ),
                                              child: Text(
                                                '#$ticketId',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w700,
                                                  color: flow ? ink : cs.primary,
                                                ),
                                              ),
                                            ),
                                          ],
                                          if (n.at != null) ...[
                                            const SizedBox(width: 6),
                                            Text(
                                              '· ${relTime(n.at!)}',
                                              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                                            ),
                                          ],
                                        ],
                                      ),
                                      subtitle: Text(
                                        _subtitle(n),
                                        maxLines: isSystemReply ? 3 : 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12.8, color: cs.onSurfaceVariant),
                                      ),
                                      trailing: isSystemReply
                                          ? Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant)
                                          : n.kind == 'friend_request'
                                              ? AnimatedSwitcher(
                                                  duration: const Duration(milliseconds: 220),
                                                  child: isAccepted
                                                      ? Container(
                                                          key: const ValueKey('accepted'),
                                                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                                                          decoration: ShapeDecoration(
                                                            color: flow ? ink.withValues(alpha: 0.07) : cs.secondaryContainer,
                                                            shape: const StadiumBorder(),
                                                          ),
                                                          child: Text(
                                                            '✓ ${tr('В друзьях')}',
                                                            style: TextStyle(
                                                              fontSize: 11.8,
                                                              fontWeight: FontWeight.w600,
                                                              color: flow ? ink : cs.onSecondaryContainer,
                                                            ),
                                                          ),
                                                        )
                                                      : busy
                                                          ? const SizedBox(
                                                              key: ValueKey('busy'),
                                                              width: 20,
                                                              height: 20,
                                                              child: PolyLiquidLoader(strokeWidth: 2),
                                                            )
                                                          : PolySettingsButton(
                                                              key: const ValueKey('accept'),
                                                              label: tr('Принять'),
                                                              primary: true,
                                                              height: 31,
                                                              onPressed: () => _accept(n),
                                                            ),
                                                )
                                              : null,
                                      onTap: () => _openItem(sheetCtx, n),
                                    ),
                                  );
                                },
                              ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Bottom sheet for choosing «Кто может звать в лобби»:
/// Только друзья (по умолчанию) / Исключения / Никто.
Future<void> showLobbyInvitePrivacySheet(
  BuildContext context, {
  required NotifyPrefs prefs,
  required ValueChanged<NotifyPrefs> onSaved,
}) async {
  if (!Api.instance.signedIn) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('Войди в аккаунт, чтобы настроить приватность лобби'))),
    );
    return;
  }
  final wide = MediaQuery.sizeOf(context).width >= 600;
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final flow = isFlowSurfacePreset();
  final messenger = ScaffoldMessenger.of(context);
  final picked = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null,
    constraints: wide ? const BoxConstraints(maxWidth: 520) : null,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheet) {
        var selected = prefs.lobbyInvitePrivacy;
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: RadioGroup<String>(
              groupValue: selected,
              onChanged: (v) {
                if (v != null) {
                  setSheet(() => selected = v);
                  Navigator.pop(ctx, v);
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    tr('Кто может звать в лобби'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 16),
                  RadioListTile<String>(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    title: Text(tr('Только друзья')),
                    subtitle: Text(tr('По умолчанию')),
                    value: 'friends',
                  ),
                  const SizedBox(height: 4),
                  RadioListTile<String>(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    title: Text(tr('Исключения')),
                    subtitle: Text(tr('Настроить список друзей')),
                    value: 'exceptions',
                  ),
                  const SizedBox(height: 4),
                  RadioListTile<String>(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    title: Text(tr('Никто')),
                    value: 'nobody',
                  ),
                  if (prefs.lobbyInvitePrivacy == 'exceptions') ...[
                    const SizedBox(height: 8),
                    FilledButton.tonalIcon(
                      onPressed: () => Navigator.pop(ctx, 'exceptions'),
                      icon: const Icon(Icons.tune_rounded, size: 18),
                      label: Text(tr('Изменить исключения')),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
  if (picked == null || !context.mounted) return;
  if (picked == 'exceptions') {
    await showLobbyInviteExceptionsSheet(context, prefs: prefs, onSaved: onSaved);
    return;
  }
  try {
    final saved = await patchNotifyPrefs({'lobby_invite_privacy': picked});
    onSaved(saved);
  } catch (_) {
    messenger.showSnackBar(SnackBar(content: Text(tr('Не получилось сохранить'))));
  }
}

/// Friend picker sheet for `lobby_invite_exceptions` (`disallow` vs `allow` + searchable friend list).
Future<void> showLobbyInviteExceptionsSheet(
  BuildContext context, {
  required NotifyPrefs prefs,
  required ValueChanged<NotifyPrefs> onSaved,
}) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final flow = isFlowSurfacePreset();
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (_) => _LobbyInviteExceptionsSheet(prefs: prefs, onSaved: onSaved),
  );
}

class _LobbyInviteExceptionsSheet extends StatefulWidget {
  const _LobbyInviteExceptionsSheet({required this.prefs, required this.onSaved});
  final NotifyPrefs prefs;
  final ValueChanged<NotifyPrefs> onSaved;

  @override
  State<_LobbyInviteExceptionsSheet> createState() => _LobbyInviteExceptionsSheetState();
}

class _LobbyInviteExceptionsSheetState extends State<_LobbyInviteExceptionsSheet> {
  late String _mode = widget.prefs.lobbyInviteExceptions.mode == 'allow' ? 'allow' : 'disallow';
  late final Set<int> _selected = Set<int>.of(widget.prefs.lobbyInviteExceptions.userIds);
  late final Future<List<ProfileUser>> _friendsF = loadFriends().then((f) => f.friends, onError: (_) => <ProfileUser>[]);
  String _query = '';
  bool _saving = false;

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final saved = await patchNotifyPrefs({
        'lobby_invite_privacy': 'exceptions',
        'lobby_invite_exceptions': {
          'mode': _mode,
          'user_ids': _selected.take(500).toList(),
        },
      });
      widget.onSaved(saved);
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Не получилось сохранить'))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final solidBg = Color.alphaBlend(cs.primaryContainer.withValues(alpha: 1.0), cs.surface.withValues(alpha: 1.0));
    final q = _query.trim().toLowerCase();

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: DraggableScrollableSheet(
        initialChildSize: 0.78,
        minChildSize: 0.5,
        maxChildSize: 0.94,
        expand: false,
        builder: (context, ctrl) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Text(
                tr('Исключения лобби'),
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: PillSwitch(
                dense: true,
                items: [
                  (null, tr('Все друзья, кроме…')),
                  (null, tr('Только выбранные')),
                ],
                selected: _mode == 'allow' ? 1 : 0,
                onChanged: (i) => setState(() => _mode = i == 1 ? 'allow' : 'disallow'),
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: tr('Найти друга'),
                  prefixIcon: const Icon(Icons.search_rounded),
                  isDense: true,
                  filled: true,
                  fillColor: isFlowSurfacePreset()
                      ? (Theme.of(context).brightness == Brightness.dark
                          ? Colors.white.withValues(alpha: 0.045)
                          : Colors.white)
                      : cs.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: isFlowSurfacePreset()
                        ? BorderSide(
                            color: (Theme.of(context).brightness == Brightness.dark
                                    ? Colors.white
                                    : const Color(0xFF101012))
                                .withValues(alpha: 0.14),
                          )
                        : BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: FutureBuilder<List<ProfileUser>>(
                future: _friendsF,
                builder: (context, snap) {
                  if (snap.connectionState != ConnectionState.done) {
                    return const Center(child: PolyLiquidLoader());
                  }
                  final all = snap.data ?? const <ProfileUser>[];
                  final filtered = q.isEmpty
                      ? all
                      : all
                          .where((u) =>
                              u.name.toLowerCase().contains(q) ||
                              (u.username?.toLowerCase().contains(q) ?? false))
                          .toList();
                  if (filtered.isEmpty) {
                    return Center(
                      child: Text(
                        all.isEmpty ? tr('Пока нет друзей') : tr('Ничего не найдено'),
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    );
                  }
                  return ListView.builder(
                    controller: ctrl,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: filtered.length,
                    itemBuilder: (_, idx) {
                      final u = filtered[idx];
                      final checked = _selected.contains(u.id);
                      return CheckboxListTile(
                        tileColor: Colors.transparent,
                        value: checked,
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            if (_selected.length < 500) _selected.add(u.id);
                          } else {
                            _selected.remove(u.id);
                          }
                        }),
                        secondary: CircleAvatar(
                          radius: 20,
                          backgroundColor: solidBg,
                          foregroundColor: cs.onPrimaryContainer,
                          foregroundImage: u.avatarUrl != null ? artProvider(u.avatarUrl!, size: 40) : null,
                          child: Text(
                            (u.name.isEmpty ? '?' : u.name).characters.first.toUpperCase(),
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                        title: Text(u.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: u.username != null && u.username!.isNotEmpty
                            ? Text('@${u.username}', maxLines: 1, overflow: TextOverflow.ellipsis)
                            : null,
                      );
                    },
                  );
                },
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: FilledButton(
                  onPressed: _saving ? null : _save,
                  child: Text(_saving ? tr('Сохранение…') : tr('Сохранить')),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
