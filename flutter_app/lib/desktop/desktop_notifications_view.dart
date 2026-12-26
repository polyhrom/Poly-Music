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
import '../poly_settings_controls.dart' show PolySettingsSwitch;
import '../profile_model.dart';
import '../profile_page.dart' show profileVersion;
import '../profile_view.dart' show relTime;
import '../settings_page.dart' show tick;
import '../shared_playlist_page.dart';
import '../social.dart' show Friends, invalidateProfileCache, loadFriends, openUserProfile, parseProfileUser;
import '../together.dart' show Together, joinRoom;
import '../ws_client.dart' show WsClient;
import 'desktop_motion.dart' show DesktopCascadeItem;
import 'desktop_theme_tokens.dart' show DesktopNavScope, DesktopNavTab;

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
  final Set<String> _savingPrefKeys = <String>{};
  int _loadSeq = 0;
  bool _joiningRoom = false;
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
    final epoch = Api.instance.sessionGeneration;
    final seq = ++_loadSeq;
    if (!Api.instance.signedIn) {
      if (mounted) {
        setState(() {
          _items = const [];
          _prefs = NotifyPrefs();
          _error = false;
        });
      }
      return;
    }

    try {
      final res = await Future.wait<Object?>([
        Api.instance.notifications(after: 0),
        loadNotifyPrefs().then<NotifyPrefs?>((p) => p).catchError((_) => null),
        loadFriends().then<Object?>((f) => f).catchError((_) => null),
      ]);
      if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
        return;
      }

      final data = res[0] as Map<String, dynamic>;
      final prefs = (res[1] as NotifyPrefs?) ?? _prefs ?? NotifyPrefs();
      final fr = res[2];
      if (fr is Friends) {
        _friendIds
          ..clear()
          ..addAll(fr.friends.map((u) => u.id));
      }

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

      if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
        return;
      }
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
      if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
        return;
      }
      setState(() {
        _items ??= const [];
        _prefs ??= NotifyPrefs();
        _error = true;
      });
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
            e is ApiException && e.code != 'network'
                ? e.message
                : tr('Не получилось — проверь интернет'),
          ),
        ),
      );
    }
  }

  Future<void> _togglePref(String key, bool value) async {
    final p = _prefs;
    if (p == null || _savingPrefKeys.contains(key) || !Api.instance.signedIn) {
      return;
    }
    tick();
    final epoch = Api.instance.sessionGeneration;
    final old = switch (key) {
      'friends' => p.friends,
      'comments' => p.comments,
      'comment_likes' => p.commentLikes,
      'playlist_likes' => p.playlistLikes,
      'lobby_invite_notify' => p.lobbyInviteNotify,
      _ => false,
    };

    void setLocal(NotifyPrefs target, bool val) {
      switch (key) {
        case 'friends':
          target.friends = val;
        case 'comments':
          target.comments = val;
        case 'comment_likes':
          target.commentLikes = val;
        case 'playlist_likes':
          target.playlistLikes = val;
        case 'lobby_invite_notify':
          target.lobbyInviteNotify = val;
      }
    }

    setState(() {
      setLocal(p, value);
      _savingPrefKeys.add(key);
    });
    try {
      final saved = await patchNotifyPrefs({key: value});
      if (mounted && epoch == Api.instance.sessionGeneration) {
        setState(() => _prefs = saved);
      }
    } catch (_) {
      if (mounted && epoch == Api.instance.sessionGeneration) {
        setState(() {
          final cur = _prefs;
          if (cur != null) setLocal(cur, old);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось сохранить'))),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _savingPrefKeys.remove(key));
      } else {
        _savingPrefKeys.remove(key);
      }
    }
  }

  String _cleanSystemReplyText(String raw) => raw
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</?[a-zA-Z0-9]+(?:\s[^>]*)?>'), '')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&')
      .trim();

  int? _ticketId(String? ref) {
    if (ref == null || ref.isEmpty) return null;
    final parts = ref.split(':');
    if (parts.length >= 2 && (parts[0] == 'ticket' || parts[0] == 't')) {
      final id = int.tryParse(parts[1]);
      return (id != null && id > 0) ? id : null;
    }
    return null;
  }

  Future<void> _joinInvite(String rawRef) async {
    final code = rawRef.trim();
    if (code.isEmpty || _joiningRoom) return;
    _joiningRoom = true;
    try {
      await joinRoom(context, code);
      if (mounted && Together.instance.active) {
        DesktopNavScope.peek(context)?.selectTab(DesktopNavTab.together);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
        );
      }
    } finally {
      _joiningRoom = false;
    }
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
        'system_reply' => () {
            final cleaned = _cleanSystemReplyText(n.text);
            return cleaned.isNotEmpty
                ? cleaned
                : tr('Ответ по вашему обращению');
          }(),
        _ => n.text,
      };

  void _openItem(_DesktopNotifRowData n) {
    tick();
    switch (n.kind) {
      case 'listen_invite':
        final ref = n.ref?.trim() ?? '';
        if (ref.isNotEmpty) {
          unawaited(_joinInvite(ref));
        }
      case 'playlist_like':
        final ref = n.ref?.trim() ?? '';
        if (ref.isNotEmpty) {
          final nav = DesktopNavScope.peek(context);
          if (nav != null) {
            nav.openSharedPlaylistView(ref);
          } else {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SharedPlaylistPage(code: ref),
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

  Widget _notifButton(
    BuildContext context, {
    required String label,
    required VoidCallback? onTap,
    IconData? icon,
    bool primary = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final bg = primary
        ? ink
        : (isDark
            ? const Color(0xFF0A0B0E)
            : const Color(0xFF141416).withValues(alpha: 0.055));
    final fg = primary
        ? (isDark ? const Color(0xFF000000) : const Color(0xFFFFFFFF))
        : ink.withValues(alpha: 0.90);
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: primary
                ? null
                : Border.all(
                    color: ink.withValues(alpha: isDark ? 0.12 : 0.10),
                    width: 1,
                  ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 15, color: fg),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.2,
                  fontWeight: FontWeight.w600,
                  color: onTap == null ? fg.withValues(alpha: 0.45) : fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _prefRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          SizedBox(
            width: 22,
            height: 22,
            child: Center(child: Icon(icon, size: 17, color: ink2)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13.4,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
                if (subtitle != null && subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 11.8, color: ink2),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          PolySettingsSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.105);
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
          child: _buildEventsSection(context, items),
        );

        final prefsSection = showPrefs
            ? DesktopCascadeItem(
                index: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        tr('Настройки уведомлений').toUpperCase(),
                        style: TextStyle(
                          fontSize: 10.2,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.3,
                          color: ink3,
                        ),
                      ),
                    ),
                    Divider(height: 1, thickness: 1, color: hairline),
                    _prefRow(
                      context,
                      icon: Icons.person_add_rounded,
                      title: tr('Заявки в друзья'),
                      value: prefs.friends,
                      onChanged: (v) => _togglePref('friends', v),
                    ),
                    Divider(height: 1, thickness: 1, color: hairline),
                    _prefRow(
                      context,
                      icon: Icons.headphones_rounded,
                      title: tr('Приглашения в лобби'),
                      subtitle: tr(
                        'Уведомлять, когда друг зовёт «Слушать вместе»',
                      ),
                      value: prefs.lobbyInviteNotify,
                      onChanged: (v) => _togglePref('lobby_invite_notify', v),
                    ),
                    Divider(height: 1, thickness: 1, color: hairline),
                    _prefRow(
                      context,
                      icon: Icons.forum_rounded,
                      title: tr('Комментарии в профиле'),
                      value: prefs.comments,
                      onChanged: (v) => _togglePref('comments', v),
                    ),
                    Divider(height: 1, thickness: 1, color: hairline),
                    _prefRow(
                      context,
                      icon: Icons.favorite_rounded,
                      title: tr('Лайки комментариев'),
                      value: prefs.commentLikes,
                      onChanged: (v) => _togglePref('comment_likes', v),
                    ),
                    Divider(height: 1, thickness: 1, color: hairline),
                    _prefRow(
                      context,
                      icon: Icons.queue_music_rounded,
                      title: tr('Лайки плейлистов'),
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
                            color: ink,
                          ),
                        ),
                      ),
                    ),
                    Tooltip(
                      message: tr('Обновить'),
                      child: Material(
                        color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                        shape: CircleBorder(
                          side: BorderSide(
                            color: ink.withValues(alpha: 0.12),
                            width: 1,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _loadAll,
                          child: SizedBox.square(
                            dimension: 34,
                            child: Center(
                              child: Icon(
                                Icons.refresh_rounded,
                                size: 17,
                                color: ink.withValues(alpha: 0.84),
                              ),
                            ),
                          ),
                        ),
                      ),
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
                    const SizedBox(width: 28),
                    Expanded(flex: 4, child: prefsSection!),
                  ],
                )
              else ...[
                eventsSection,
                if (prefsSection != null) ...[
                  const SizedBox(height: 24),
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
    List<_DesktopNotifRowData>? items,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.105);

    Widget body;
    if (!Api.instance.signedIn) {
      body = Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Row(
          children: [
            Icon(Icons.notifications_none_rounded, size: 19, color: ink3),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                tr('Войди в аккаунт, чтобы получать уведомления'),
                style: TextStyle(fontSize: 13, color: ink2),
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
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Row(
          children: [
            Icon(Icons.notifications_none_rounded, size: 19, color: ink3),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _error
                    ? tr('Не получилось — проверь интернет')
                    : tr('Пока новых уведомлений нет'),
                style: TextStyle(fontSize: 13, color: ink2),
              ),
            ),
          ],
        ),
      );
    } else {
      body = Column(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: hairline),
            _buildNotifTile(context, items[i]),
          ],
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            tr('Последние события').toUpperCase(),
            style: TextStyle(
              fontSize: 10.2,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.3,
              color: ink3,
            ),
          ),
        ),
        Divider(height: 1, thickness: 1, color: hairline),
        body,
      ],
    );
  }

  Widget _buildNotifAvatar(
    BuildContext context, {
    required bool isSysReply,
    required ProfileUser u,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final bg = ink.withValues(alpha: isDark ? 0.08 : 0.07);
    final border = ink.withValues(alpha: isDark ? 0.12 : 0.10);
    if (isSysReply) {
      return Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: bg,
          shape: BoxShape.circle,
          border: Border.all(color: border, width: 1),
        ),
        alignment: Alignment.center,
        child: Icon(Icons.support_agent_rounded, size: 19, color: ink),
      );
    }
    final trimmed = u.name.trim();
    final letter = trimmed.isEmpty ? '?' : trimmed.characters.first.toUpperCase();
    final fallback = ColoredBox(
      color: bg,
      child: Center(
        child: Text(
          letter,
          style: TextStyle(
            fontWeight: FontWeight.w700,
            fontSize: 15,
            color: ink,
          ),
        ),
      ),
    );
    final hasArt = u.avatarUrl != null && u.avatarUrl!.isNotEmpty;
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: border, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: ClipOval(
        child: hasArt
            ? Image(
                image: artProvider(u.avatarUrl!, size: 40),
                width: 40,
                height: 40,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => fallback,
              )
            : fallback,
      ),
    );
  }

  Widget _buildNotifTile(
    BuildContext context,
    _DesktopNotifRowData n,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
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
          : _notifButton(
              context,
              label: tr('Принять'),
              icon: Icons.check_rounded,
              primary: true,
              onTap: () => _accept(n),
            );
    } else if (n.kind == 'friend_request' && accepted) {
      trailing = Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: isDark ? 0.07 : 0.06),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: ink.withValues(alpha: isDark ? 0.14 : 0.12),
            width: 1,
          ),
        ),
        child: Text(
          '✓ ${tr('В друзьях')}',
          style: TextStyle(
            fontSize: 11.8,
            fontWeight: FontWeight.w600,
            color: ink.withValues(alpha: 0.86),
          ),
        ),
      );
    } else if (n.kind == 'listen_invite' && (n.ref ?? '').trim().isNotEmpty) {
      trailing = _notifButton(
        context,
        label: tr('Войти'),
        icon: Icons.headphones_rounded,
        primary: true,
        onTap: () => unawaited(_joinInvite(n.ref!)),
      );
    } else if (isSysReply) {
      trailing = _notifButton(
        context,
        label: tr('Мои обращения'),
        icon: Icons.inbox_rounded,
        onTap: () => showDesktopFeedbackDialog(
          context,
          initialKind: 'my',
          initialTicketId: _ticketId(n.ref),
        ),
      );
    }

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openItem(n),
        borderRadius: BorderRadius.circular(8),
        hoverColor: ink.withValues(alpha: 0.035),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 11),
          child: Row(
            children: [
              _buildNotifAvatar(context, isSysReply: isSysReply, u: u),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                        color: ink,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      sub,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.4, color: ink2),
                    ),
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 12),
                trailing,
              ],
            ],
          ),
        ),
      ),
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
