// Desktop «Уведомления» full view matching `V.notifs` in `server/src/desktop/views.js`:
// centered `maxWidth: 760` layout with «Последние события» and «Настройки уведомлений».
import 'dart:async';

import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;

import '../api.dart';
import '../art.dart';
import '../feedback_sheet.dart' show showDesktopFeedbackDialog;
import '../flow_surface.dart' show FlowTextVeil;
import '../i18n.dart';
import '../notifications.dart';
import '../profile_model.dart';
import '../profile_page.dart' show profileVersion;
import '../profile_view.dart' show relTime;
import '../settings_page.dart' show SettingsGroup, SettingsIcon, settingsDivider, tick;
import '../shared_playlist_page.dart';
import '../social.dart' show invalidateProfileCache, loadFriends, openUserProfile, parseProfileUser;
import '../together.dart' show joinRoom;
import '../ws_client.dart' show WsClient;
import 'desktop_motion.dart' show DesktopCascadeItem;
import 'desktop_theme_tokens.dart' show DesktopNavScope, DesktopTokens;

class DesktopNotificationsView extends StatefulWidget {
  const DesktopNotificationsView({super.key});

  @override
  State<DesktopNotificationsView> createState() =>
      _DesktopNotificationsViewState();
}

class _DesktopNotificationsViewState extends State<DesktopNotificationsView> {
  List<_DesktopNotifRowData>? _items;
  NotifyPrefs? _prefs;
  final Set<int> _friendIds = <int>{};
  final Set<int> _acceptedIds = <int>{};
  final Set<int> _busyIds = <int>{};
  bool _savingPref = false;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    unreadNotifications.value = 0;
    WsClient.instance.notificationsVersion.addListener(_onWsNotifications);
    unawaited(_loadAll());
  }

  @override
  void dispose() {
    WsClient.instance.notificationsVersion.removeListener(_onWsNotifications);
    super.dispose();
  }

  void _onWsNotifications() {
    if (!mounted) return;
    unawaited(_loadAll());
  }

  Future<void> _loadAll() async {
    if (!Api.instance.signedIn) {
      if (mounted) {
        setState(() {
          _items = const [];
          _prefs = NotifyPrefs();
        });
      }
      return;
    }

    try {
      final res = await Future.wait([
        Api.instance.notifications(after: 0),
        loadNotifyPrefs().catchError((_) => NotifyPrefs()),
        loadFriends().catchError((_) => throw StateError('skip')),
      ], eagerError: false);

      final data = res[0] as Map<String, dynamic>;
      final prefs = res[1] as NotifyPrefs;
      try {
        final fr = res[2];
        _friendIds
          ..clear()
          ..addAll((fr as dynamic).friends.map<int>((ProfileUser u) => u.id));
      } catch (_) {}

      final rawItems = (data['items'] as List<dynamic>?) ?? const [];
      final parsed = <_DesktopNotifRowData>[];
      for (final raw in rawItems.reversed) {
        if (raw is! Map<String, dynamic>) continue;
        final actorMap = (raw['actor'] as Map<String, dynamic>?) ?? const {};
        final actor = parseProfileUser(actorMap);
        final ts = (raw['at'] as num?)?.toInt() ??
            (raw['created_at'] as num?)?.toInt();
        DateTime? at;
        if (ts != null && ts > 0) {
          at = DateTime.fromMillisecondsSinceEpoch(
            ts < 100000000000 ? ts * 1000 : ts,
          );
        }
        parsed.add(
          _DesktopNotifRowData(
            id: (raw['id'] as num?)?.toInt() ?? 0,
            kind: raw['kind'] as String? ?? '',
            actor: actor,
            text: raw['text'] as String? ?? '',
            ref: raw['ref'] as String?,
            at: at,
          ),
        );
      }

      if (!mounted) return;
      setState(() {
        _items = parsed;
        _prefs = prefs;
        _error = false;
      });

      final latestId = (data['latest_id'] as num?)?.toInt();
      unreadNotifications.value = 0;
      unawaited(
        Api.instance
            .markNotificationsRead(seenId: latestId)
            .catchError((_) => <String, dynamic>{}),
      );
    } catch (_) {
      if (mounted) {
        setState(() {
          _items ??= const [];
          _prefs ??= NotifyPrefs();
          _error = true;
        });
      }
    }
  }

  Future<void> _accept(_DesktopNotifRowData n) async {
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
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            e is ApiException && e.message != 'network'
                ? e.message
                : tr('Не получилось — проверь интернет'),
          ),
        ),
      );
    }
  }

  Future<void> _togglePref(String key, bool value) async {
    final p = _prefs;
    if (p == null || _savingPref || !Api.instance.signedIn) return;
    tick();
    final old = switch (key) {
      'friends' => p.friends,
      'comments' => p.comments,
      'comment_likes' => p.commentLikes,
      'playlist_likes' => p.playlistLikes,
      'lobby_invite_notify' => p.lobbyInviteNotify,
      _ => false,
    };

    void setLocal(bool val) {
      switch (key) {
        case 'friends':
          p.friends = val;
        case 'comments':
          p.comments = val;
        case 'comment_likes':
          p.commentLikes = val;
        case 'playlist_likes':
          p.playlistLikes = val;
        case 'lobby_invite_notify':
          p.lobbyInviteNotify = val;
      }
    }

    setState(() => setLocal(value));
    _savingPref = true;
    try {
      final saved = await patchNotifyPrefs({key: value});
      if (mounted) setState(() => _prefs = saved);
    } catch (_) {
      if (mounted) {
        setState(() => setLocal(old));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось сохранить'))),
        );
      }
    } finally {
      _savingPref = false;
    }
  }

  int? _ticketId(String? ref) {
    if (ref == null || !ref.startsWith('ticket:')) return null;
    return int.tryParse(ref.substring('ticket:'.length));
  }

  String _subtitle(_DesktopNotifRowData n) => switch (n.kind) {
        'friend_request' => tr('хочет добавить вас в друзья'),
        'friend_accept' => tr('принял(а) заявку в друзья'),
        'comment' => n.text.isNotEmpty
            ? '${tr('прокомментировал(а)')}: «${n.text}»'
            : tr('оставил(а) комментарий'),
        'comment_like' => tr('оценил(а) ваш комментарий'),
        'listen_invite' => tr('зовёт слушать вместе'),
        'playlist_like' => tr('оценил(а) ваш плейлист'),
        'system_reply' =>
          n.text.isNotEmpty ? n.text : tr('Ответ по вашему обращению'),
        _ => n.text,
      };

  void _openItem(_DesktopNotifRowData n) {
    tick();
    switch (n.kind) {
      case 'listen_invite':
        if (n.ref != null && n.ref!.isNotEmpty) {
          joinRoom(context, n.ref!);
        }
      case 'playlist_like':
        if (n.ref != null && n.ref!.isNotEmpty) {
          final nav = DesktopNavScope.peek(context);
          if (nav != null) {
            nav.openSharedPlaylistView(n.ref!);
          } else {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SharedPlaylistPage(code: n.ref!),
              ),
            );
          }
        }
      case 'system_reply':
        showDesktopFeedbackDialog(
          context,
          initialKind: 'my',
          initialTicketId: _ticketId(n.ref),
        );
      default:
        if (n.actor.handle.isNotEmpty) {
          openUserProfile(context, n.actor.handle, initial: n.actor);
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context);
    final items = _items;
    final prefs = _prefs;

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 900.0;
        final hPad = (w * 0.032).clamp(20.0, 48.0);
        final showPrefs = Api.instance.signedIn && prefs != null;
        final twoCol = showPrefs && w >= 920;

        final eventsSection = DesktopCascadeItem(
          index: 1,
          child: _buildEventsSection(context, cs, items),
        );

        final prefsSection = showPrefs
            ? DesktopCascadeItem(
                index: 2,
                child: SettingsGroup(
                  title: tr('Настройки уведомлений'),
                  rows: [
                    SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.person_add_rounded),
                      title: Text(tr('Заявки в друзья')),
                      value: prefs.friends,
                      onChanged: (v) => _togglePref('friends', v),
                    ),
                    settingsDivider(cs),
                    SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.headphones_rounded),
                      title: Text(tr('Приглашения в лобби')),
                      subtitle: Text(
                        tr('Уведомлять, когда друг зовёт «Слушать вместе»'),
                      ),
                      value: prefs.lobbyInviteNotify,
                      onChanged: (v) => _togglePref('lobby_invite_notify', v),
                    ),
                    settingsDivider(cs),
                    SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.forum_rounded),
                      title: Text(tr('Комментарии в профиле')),
                      value: prefs.comments,
                      onChanged: (v) => _togglePref('comments', v),
                    ),
                    settingsDivider(cs),
                    SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.favorite_rounded),
                      title: Text(tr('Лайки комментариев')),
                      value: prefs.commentLikes,
                      onChanged: (v) => _togglePref('comment_likes', v),
                    ),
                    settingsDivider(cs),
                    SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.queue_music_rounded),
                      title: Text(tr('Лайки плейлистов')),
                      value: prefs.playlistLikes,
                      onChanged: (v) => _togglePref('playlist_likes', v),
                    ),
                  ],
                ),
              )
            : null;

        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 36),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DesktopCascadeItem(
                index: 0,
                child: Row(
                  children: [
                    Expanded(
                      child: FlowTextVeil(
                        padX: 24,
                        padY: 12,
                        child: Text(
                          tr('Уведомления'),
                          style: t.textTheme.headlineMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.6,
                          ),
                        ),
                      ),
                    ),
                    IconButton.filledTonal(
                      tooltip: tr('Обновить'),
                      onPressed: _loadAll,
                      icon: const Icon(Icons.refresh_rounded, size: 20),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              if (twoCol)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 6, child: eventsSection),
                    const SizedBox(width: 24),
                    Expanded(flex: 4, child: prefsSection!),
                  ],
                )
              else ...[
                eventsSection,
                if (prefsSection != null) ...[
                  const SizedBox(height: 20),
                  prefsSection,
                ],
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildEventsSection(
    BuildContext context,
    ColorScheme cs,
    List<_DesktopNotifRowData>? items,
  ) {
    final panelColor = DesktopTokens.cardSurface(context);

    Widget body;
    if (!Api.instance.signedIn) {
      body = Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            Icon(Icons.notifications_none_rounded, color: cs.outline),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                tr('Войди в аккаунт, чтобы получать уведомления'),
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      );
    } else if (items == null) {
      body = const Padding(
        padding: EdgeInsets.all(28),
        child: Center(child: PolyLiquidLoader()),
      );
    } else if (items.isEmpty) {
      body = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
        child: Row(
          children: [
            Icon(Icons.notifications_none_rounded, color: cs.outline),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _error
                    ? tr('Не получилось — проверь интернет')
                    : tr('Пока новых уведомлений нет'),
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      );
    } else {
      body = Column(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) settingsDivider(cs),
            _buildNotifTile(context, cs, items[i]),
          ],
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          child: Text(
            tr('Последние события').toUpperCase(),
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.9,
              color: cs.primary,
            ),
          ),
        ),
        Material(
          color: panelColor,
          borderRadius: BorderRadius.circular(24),
          clipBehavior: Clip.antiAlias,
          child: body,
        ),
      ],
    );
  }

  Widget _buildNotifTile(
    BuildContext context,
    ColorScheme cs,
    _DesktopNotifRowData n,
  ) {
    final isSysReply = n.kind == 'system_reply';
    final u = n.actor;
    final accepted = _acceptedIds.contains(u.id) || _friendIds.contains(u.id);
    final busy = _busyIds.contains(u.id);
    final name = isSysReply
        ? tr('Команда Poly Music')
        : (u.name.isEmpty ? (u.username ?? 'Poly Music') : u.name);
    final sub = '${_subtitle(n)}${n.at != null ? ' · ${relTime(n.at!)}' : ''}';

    Widget? trailing;
    if (n.kind == 'friend_request' && !accepted) {
      trailing = busy
          ? const SizedBox.square(
              dimension: 20,
              child: PolyLiquidLoader(strokeWidth: 2),
            )
          : FilledButton.tonalIcon(
              onPressed: () => _accept(n),
              icon: const Icon(Icons.check_rounded, size: 17),
              label: Text(tr('Принять')),
            );
    } else if (n.kind == 'friend_request' && accepted) {
      trailing = Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: cs.secondaryContainer,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          '✓ ${tr('В друзьях')}',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: cs.onSecondaryContainer,
          ),
        ),
      );
    } else if (n.kind == 'listen_invite' && (n.ref ?? '').isNotEmpty) {
      trailing = FilledButton.icon(
        onPressed: () => joinRoom(context, n.ref!),
        icon: const Icon(Icons.headphones_rounded, size: 17),
        label: Text(tr('Войти')),
      );
    } else if (isSysReply) {
      trailing = FilledButton.tonalIcon(
        onPressed: () => showDesktopFeedbackDialog(
          context,
          initialKind: 'my',
          initialTicketId: _ticketId(n.ref),
        ),
        icon: const Icon(Icons.inbox_rounded, size: 17),
        label: Text(tr('Мои обращения')),
      );
    }

    return ListTile(
      tileColor: Colors.transparent,
      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
      leading: isSysReply
          ? CircleAvatar(
              radius: 20,
              backgroundColor: cs.primaryContainer,
              foregroundColor: cs.onPrimaryContainer,
              child: const Icon(Icons.support_agent_rounded, size: 20),
            )
          : CircleAvatar(
              radius: 20,
              backgroundColor: cs.primaryContainer,
              foregroundColor: cs.onPrimaryContainer,
              foregroundImage:
                  u.avatarUrl != null ? artProvider(u.avatarUrl!, size: 40) : null,
              child: Text(
                (u.name.isEmpty ? '?' : u.name).characters.first.toUpperCase(),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
      title: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14.5),
      ),
      subtitle: Text(
        sub,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
      ),
      trailing: trailing,
      onTap: () => _openItem(n),
    );
  }
}

class _DesktopNotifRowData {
  _DesktopNotifRowData({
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
