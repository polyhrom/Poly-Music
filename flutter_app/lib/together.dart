// «Слушать вместе»: friends in one room hear the same queue at the same moment.
//
// The server keeps the room's one true state (queue, index, playing, position at a
// server time, plus live chat messages). This phone long-polls it, follows every change
// (new queue, other track, pause, seek, drift past 2 s, chat), and sends what its user
// does — the audio handler reports each control through [RoomLink].
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import 'api.dart';
import 'art.dart';
import 'audio.dart' show RoomLink;
import 'confirm_dialog.dart';
import 'i18n.dart';
import 'main.dart' show audio;
import 'player_extras.dart' show PillSwitch;
import 'profile_model.dart' show ProfileUser;
import 'profile_view.dart' show relTime;
import 'settings_page.dart' show tick;
import 'social.dart' show loadFriends;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart' show favorites;

String _key(Track t) => '${t.source}:${t.id}';

Map<String, dynamic> roomTrackJson(Track t) => {
      'source': t.source,
      'id': t.id,
      'title': t.title,
      'artist': t.artist,
      'artwork': t.artwork,
      'duration': t.durationSec,
    };

String? _normAvatar(Object? raw) {
  if (raw is! String || raw.isEmpty) return null;
  return raw.startsWith('/') ? '$apiBase$raw' : raw;
}

class RoomChatMessage {
  const RoomChatMessage({
    required this.id,
    required this.userId,
    this.username,
    required this.handle,
    required this.name,
    this.avatarUrl,
    required this.text,
    required this.createdAt,
  });

  final int id;
  final int userId;
  final String? username;
  final String handle;
  final String name;
  final String? avatarUrl;
  final String text;
  final DateTime createdAt;

  factory RoomChatMessage.fromJson(Map<dynamic, dynamic> j) {
    final ts = (j['created_at'] as num?)?.toInt() ?? 0;
    final ms = ts > 0 && ts < 100000000000 ? ts * 1000 : ts;
    final rawUser = j['username'] is String && (j['username'] as String).isNotEmpty ? j['username'] as String : null;
    final uid = (j['user_id'] as num?)?.toInt() ?? 0;
    return RoomChatMessage(
      id: (j['id'] as num?)?.toInt() ?? 0,
      userId: uid,
      username: rawUser,
      handle: j['handle'] is String && (j['handle'] as String).isNotEmpty
          ? j['handle'] as String
          : (rawUser ?? (uid > 0 ? 'id:$uid' : '')),
      name: j['name'] is String && (j['name'] as String).isNotEmpty ? j['name'] as String : (rawUser ?? 'Poly Music'),
      avatarUrl: _normAvatar(j['avatar_url']),
      text: j['text'] is String ? j['text'] as String : '',
      createdAt: DateTime.fromMillisecondsSinceEpoch(ms),
    );
  }
}

class Together implements RoomLink {
  Together._();
  static final instance = Together._();

  /// The room as the server last described it; null = not in a room.
  final ValueNotifier<Map<String, dynamic>?> room = ValueNotifier(null);

  /// Unread in-lobby chat counter shown on the player's `togetherBtn` badge.
  final ValueNotifier<int> unreadChat = ValueNotifier<int>(0);

  bool get active => room.value != null;
  String? get code => room.value?['code'] as String?;
  bool get isHost {
    final me = Api.instance.account.value;
    if (me == null) return false;
    final host = room.value?['host'];
    if (host is! Map) return false;
    if (host['id'] != null && host['id'] == me.id) return true;
    return me.username != null && host['username'] == me.username;
  }

  int _version = 0;
  int _gen = 0;
  List<String> _queueKeys = const [];
  bool _chatVisible = false;
  int _lastSeenMsgId = 0;

  /// When the last state arrived here, to extrapolate the position while playing.
  DateTime _stateAt = DateTime.now();
  DateTime _applyingUntil = DateTime(0);
  Timer? _drift;
  bool _toppingUp = false;
  final Map<String, Track> _tracks = {};

  /// Applies run one after another (each awaits the player); a newer state wins.
  Future<void> _applying = Future.value();

  @override
  bool get applying => DateTime.now().isBefore(_applyingUntil);

  List<RoomChatMessage> messagesOf([Map<String, dynamic>? s]) {
    final src = s ?? room.value;
    final raw = src?['messages'];
    if (raw is! List) return const [];
    return [
      for (final m in raw)
        if (m is Map) RoomChatMessage.fromJson(m),
    ];
  }

  int _maxMsgId(Map<String, dynamic>? s) {
    var best = 0;
    final raw = s?['messages'];
    if (raw is List) {
      for (final m in raw) {
        if (m is Map) {
          final id = (m['id'] as num?)?.toInt() ?? 0;
          if (id > best) best = id;
        }
      }
    }
    return best;
  }

  void setChatVisible(bool visible) {
    _chatVisible = visible;
    if (visible) {
      final hi = _maxMsgId(room.value);
      if (hi > _lastSeenMsgId) _lastSeenMsgId = hi;
      if (unreadChat.value != 0) unreadChat.value = 0;
    }
  }

  // ── entering / leaving

  /// Creates a new room with what is playing now, or an empty queue if nothing is playing yet.
  Future<void> create() async {
    final q = [for (final t in audio.queueFromWindow) if (t.source != 'local') t];
    final cur = audio.player.currentIndex ?? 0;
    final s = await Api.instance.roomCreate({
      'queue': [for (final t in q.take(500)) roomTrackJson(t)],
      'index': q.isEmpty ? 0 : cur.clamp(0, max(0, q.length - 1)),
      'position_ms': q.isEmpty ? 0 : audio.player.position.inMilliseconds,
      'playing': q.isNotEmpty && audio.player.playing,
    });
    _enter(s);
  }

  Future<void> start() => create();

  Future<void> join(String code) async => _enter(await Api.instance.roomJoin(code));

  Future<void> leave() async {
    final c = code;
    _exit();
    if (c != null) await Api.instance.roomLeave(c).catchError((_) => <String, dynamic>{});
  }

  Future<void> invite(String username) async {
    final c = code;
    if (c != null) await Api.instance.roomInvite(c, username);
  }

  void _enter(Map<String, dynamic> s) {
    _exit();
    audio.room = this;
    _queueKeys = const [];
    _version = 0;
    _lastSeenMsgId = _maxMsgId(s);
    unreadChat.value = 0;
    _apply(s);
    _drift = Timer.periodic(const Duration(seconds: 5), (_) => _fixDrift());
    _loop(++_gen);
  }

  void _exit() {
    _gen++;
    _drift?.cancel();
    audio.room = null;
    _chatVisible = false;
    _lastSeenMsgId = 0;
    unreadChat.value = 0;
    room.value = null;
  }

  // ── following the room

  Future<void> _loop(int gen) async {
    var fails = 0;
    while (gen == _gen) {
      final c = code;
      if (c == null) return;
      try {
        final s = await Api.instance.roomPoll(c, _version).timeout(const Duration(seconds: 40));
        if (gen != _gen) return;
        fails = 0;
        _apply(s);
      } on ApiException catch (e) {
        if (gen != _gen) return;
        if (e.code == 'not_found') {
          _exit(); // closed by the host, or we were away too long
          _closed?.call();
          return;
        }
        fails++;
        await Future.delayed(Duration(seconds: min(fails * 2, 10)));
      } catch (_) {
        if (gen != _gen) return;
        fails++;
        await Future.delayed(Duration(seconds: min(fails * 2, 10)));
      }
    }
  }

  /// Shown when the room ends under us (set by the UI to a snackbar).
  VoidCallback? _closed;
  set onClosed(VoidCallback? f) => _closed = f;

  List<String> _rawKeys(Map<String, dynamic>? s) {
    final raw = s?['queue'];
    if (raw is! List) return const [];
    return [
      for (final j in raw)
        if (j is Map) '${j['source']}:${j['id']}',
    ];
  }

  void _updateUnreadChat(Map<String, dynamic> s) {
    final raw = s['messages'];
    if (raw is! List || raw.isEmpty) return;
    if (_chatVisible) {
      final hi = _maxMsgId(s);
      if (hi > _lastSeenMsgId) _lastSeenMsgId = hi;
      if (unreadChat.value != 0) unreadChat.value = 0;
      return;
    }
    final myId = Api.instance.account.value?.id ?? 0;
    var added = 0;
    var maxId = _lastSeenMsgId;
    for (final m in raw) {
      if (m is! Map) continue;
      final id = (m['id'] as num?)?.toInt() ?? 0;
      if (id <= _lastSeenMsgId) continue;
      if (id > maxId) maxId = id;
      final uid = (m['user_id'] as num?)?.toInt() ?? 0;
      if (myId <= 0 || uid != myId) added++;
    }
    _lastSeenMsgId = maxId;
    if (added > 0) unreadChat.value += added;
  }

  bool _isPureNonPlaybackUpdate(Map<String, dynamic>? prev, Map<String, dynamic> next) {
    if (prev == null) return false;
    final prevKeys = _rawKeys(prev);
    final nextKeys = _rawKeys(next);
    if (prevKeys.length != nextKeys.length) return false;
    for (var i = 0; i < prevKeys.length; i++) {
      if (prevKeys[i] != nextKeys[i]) return false;
    }
    final nextIdx = (next['index'] as num?)?.toInt() ?? 0;
    final prevIdx = (prev['index'] as num?)?.toInt() ?? 0;
    if (nextIdx != prevIdx) return false;
    final nextPlaying = next['playing'] == true;
    final prevPlaying = prev['playing'] == true;
    if (nextPlaying != prevPlaying) return false;
    if (nextKeys.isEmpty) return true;
    if (audio.globalIndex != nextIdx || audio.player.playing != nextPlaying) return false;
    return (audio.player.position - _target(next)).inMilliseconds.abs() <= 2000;
  }

  void _apply(Map<String, dynamic> s) {
    final v = (s['version'] as num?)?.toInt() ?? 0;
    if (v < _version) return; // an older answer arriving late
    final prev = room.value;
    final same = v == _version && prev != null;
    _version = v;
    room.value = s;
    _stateAt = DateTime.now();
    _updateUnreadChat(s);
    if (same) return;
    if (_isPureNonPlaybackUpdate(prev, s)) return;
    _applying = _applying.then((_) => _follow(s)).catchError((_) {});
  }

  Future<List<Track>> _queueOf(Map<String, dynamic> s) async {
    final items = [for (final j in (s['queue'] as List? ?? const [])) if (j is Map) j];
    String k(Map j) => '${j['source']}:${j['id']}';
    // New tracks all at once (500 one-by-one bridge calls held up joining).
    await Future.wait([
      for (final j in items)
        if (!_tracks.containsKey(k(j)))
          trackFromLink(
            source: j['source'] as String? ?? '',
            id: j['id'] as String? ?? '',
            title: j['title'] as String? ?? '',
            artist: j['artist'] as String? ?? '',
            artwork: j['artwork'] as String?,
          ).then<void>((t) => _tracks[k(j)] = t, onError: (_) {}),
    ]);
    return [for (final j in items) if (_tracks[k(j)] != null) _tracks[k(j)]!];
  }

  Duration _target(Map<String, dynamic> s) {
    var ms = (s['position_ms'] as num?)?.toInt() ?? 0;
    if (s['playing'] == true) ms += DateTime.now().difference(_stateAt).inMilliseconds;
    return Duration(milliseconds: max(0, ms));
  }

  Future<void> _follow(Map<String, dynamic> s) async {
    if (audio.room != this || s != room.value) return; // left, or a newer state is queued
    final queue = await _queueOf(s);
    if (queue.isEmpty) {
      _queueKeys = const [];
      return;
    }
    final index = ((s['index'] as num?)?.toInt() ?? 0).clamp(0, queue.length - 1);
    final keys = [for (final t in queue) _key(t)];
    final p = audio.player;
    _applyingUntil = DateTime.now().add(const Duration(seconds: 3));
    final sameQueue = keys.length == _queueKeys.length && keys.indexed.every((e) => e.$2 == _queueKeys[e.$1]);
    if (!sameQueue) {
      _queueKeys = keys;
      final cur = audio.current;
      if (cur != null && index < queue.length && _key(cur) == _key(queue[index])) {
        await audio.syncRemoteQueue(queue, index);
        if ((p.position - _target(s)).inMilliseconds.abs() > 2000) {
          await p.seek(_target(s));
        }
      } else {
        await audio.playList(queue, index, remote: true);
        await p.seek(_target(s));
      }
    } else if (index != audio.globalIndex) {
      final local = index - audio.windowStart;
      if (local >= 0 && local < audio.tracks.length) {
        await p.seek(_target(s), index: local);
      } else {
        await audio.playList(queue, index, remote: true);
        await p.seek(_target(s));
      }
    } else if ((p.position - _target(s)).inMilliseconds.abs() > 2000) {
      await p.seek(_target(s));
    }
    if (s['playing'] == true && !p.playing) {
      unawaited(p.play());
    } else if (s['playing'] != true && p.playing) {
      await p.pause();
    }
    _applyingUntil = DateTime.now().add(const Duration(milliseconds: 800));
    // The host keeps the music going: similar tracks before the queue runs out.
    if (isHost && index >= queue.length - 3) unawaited(_topUp(queue.last));
  }

  void _fixDrift() {
    final s = room.value;
    if (s == null || s['playing'] != true || applying) return;
    final p = audio.player;
    if (!p.playing) return;
    if ((p.position - _target(s)).inMilliseconds.abs() > 2000) {
      _applyingUntil = DateTime.now().add(const Duration(seconds: 1));
      p.seek(_target(s));
    }
  }

  Future<void> _topUp(Track last) async {
    if (_toppingUp) return;
    _toppingUp = true;
    try {
      final more = await related(source: last.source, id: last.id);
      final c = code;
      if (c != null && more.isNotEmpty) {
        _send({'action': 'add', 'tracks': [for (final t in more.take(20)) roomTrackJson(t)]});
      }
    } catch (_) {
    } finally {
      _toppingUp = false;
    }
  }

  // ── what this phone's user does

  void _send(Map<String, dynamic> body) {
    final c = code;
    if (c == null) return;
    Api.instance.roomAction(c, body).then(_apply, onError: (_) {});
  }

  @override
  Future<void> send(String action, [Map<String, dynamic> extra = const {}]) async {
    final c = code;
    if (c == null) return;
    try {
      final s = await Api.instance.roomAction(c, {'action': action, ...extra});
      _apply(s);
    } catch (_) {}
  }

  Future<void> sendChat(String text) async {
    final trimmed = text.trim();
    final c = code;
    if (c == null || trimmed.isEmpty) return;
    final s = await Api.instance.roomAction(c, {'action': 'chat', 'text': trimmed});
    _apply(s);
  }

  Future<void> addTracks(List<Track> list, {String position = 'end'}) async {
    final c = code;
    if (c == null) return;
    final payload = [for (final t in list) if (t.source != 'local') roomTrackJson(t)];
    if (payload.isEmpty) return;
    final s = await Api.instance.roomAction(c, {
      'action': 'add',
      'position': position,
      'tracks': payload,
    });
    _apply(s);
  }

  @override
  void local(String action, {int? positionMs, int? index}) =>
      _send({'action': action, 'position_ms': ?positionMs, 'index': ?index});

  @override
  void localQueue(List<Track> list, int index) {
    final playable = [for (final t in list) if (t.source != 'local') t];
    if (playable.isEmpty) return;
    // At most 500 around the chosen track.
    final i = playable.indexWhere((t) => _key(t) == _key(list[index]));
    final from = max(0, (i < 0 ? 0 : i) - 50);
    final part = playable.skip(from).take(500).toList();
    _queueKeys = [for (final t in part) _key(t)];
    _send({'action': 'set_queue', 'queue': [for (final t in part) roomTrackJson(t)], 'index': max(0, (i < 0 ? 0 : i) - from)});
  }

  @override
  void advanced(int from) => _send({'action': 'advance', 'from': from});
}

/// Opens the room sheet: create / queue & members / live chat / inline track search.
Future<void> showTogetherSheet(BuildContext context, {int initialTab = 0}) => showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 580),
      builder: (_) => _TogetherSheet(initialTab: initialTab),
    );

/// From a notification or a friend's profile.
Future<void> joinRoom(BuildContext context, String code) async {
  final m = ScaffoldMessenger.of(context);
  try {
    await Together.instance.join(code);
    m.showSnackBar(SnackBar(content: Text(tr('Вы слушаете вместе'))));
  } on ApiException catch (e) {
    m.showSnackBar(SnackBar(content: Text(e.code == 'room_full' ? tr('Комната заполнена') : tr('Комната уже закрыта'))));
  } catch (_) {
    m.showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
  }
}

class _TogetherSheet extends StatefulWidget {
  const _TogetherSheet({this.initialTab = 0});
  final int initialTab;

  @override
  State<_TogetherSheet> createState() => _TogetherSheetState();
}

class _TogetherSheetState extends State<_TogetherSheet> {
  bool _busy = false;
  late int _tab = widget.initialTab.clamp(0, 2);
  final _invited = <String>{};
  late final Future<List<ProfileUser>> _friends = loadFriends().then((f) => f.friends, onError: (_) => <ProfileUser>[]);

  // Chat state
  final _chatCtrl = TextEditingController();
  final _chatScroll = ScrollController();
  bool _sendingChat = false;
  int _lastAutoScrolledMsgId = 0;

  // In-lobby search state
  final _searchCtrl = TextEditingController();
  Timer? _searchDebounce;
  bool _searching = false;
  List<Track>? _searchResults;
  late final Future<List<Track>> _likesFuture = favorites().catchError((_) => const <Track>[]);
  final Set<String> _addedKeys = {};

  @override
  void initState() {
    super.initState();
    Together.instance.setChatVisible(_tab == 1);
  }

  @override
  void dispose() {
    Together.instance.setChatVisible(false);
    _searchDebounce?.cancel();
    _chatCtrl.dispose();
    _chatScroll.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _selectTab(int idx) {
    tick();
    setState(() => _tab = idx);
    Together.instance.setChatVisible(idx == 1);
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
      }
    }
    if (mounted) setState(() => _busy = false);
  }

  void _onSearchChanged(String raw) {
    _searchDebounce?.cancel();
    final q = raw.trim();
    if (q.isEmpty) {
      setState(() {
        _searching = false;
        _searchResults = null;
      });
      return;
    }
    setState(() => _searching = true);
    _searchDebounce = Timer(const Duration(milliseconds: 320), () async {
      try {
        final found = await searchIn(query: q, source: 'all');
        if (!mounted || _searchCtrl.text.trim() != q) return;
        setState(() {
          _searching = false;
          _searchResults = found;
        });
      } catch (_) {
        if (!mounted || _searchCtrl.text.trim() != q) return;
        setState(() {
          _searching = false;
          _searchResults = const [];
        });
      }
    });
  }

  Future<void> _addTrackToRoom(Track t, String position) async {
    tick();
    final markKey = '${_key(t)}:$position';
    try {
      await Together.instance.addTracks([t], position: position);
      if (!mounted) return;
      setState(() => _addedKeys.add(markKey));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(milliseconds: 1400),
          content: Text(
            position == 'after_next'
                ? tr('Добавлено после следующего трека')
                : tr('Добавлено в конец очереди'),
          ),
        ),
      );
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
      }
    }
  }

  Future<void> _submitChat() async {
    final text = _chatCtrl.text.trim();
    if (text.isEmpty || _sendingChat) return;
    setState(() => _sendingChat = true);
    try {
      await Together.instance.sendChat(text);
      _chatCtrl.clear();
      _scrollChatToBottom();
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Не получилось отправить сообщение'))));
      }
    } finally {
      if (mounted) setState(() => _sendingChat = false);
    }
  }

  void _scrollChatToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScroll.hasClients) return;
      _chatScroll.animateTo(
        _chatScroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  Widget _avatar(BuildContext context, String? url, String name, {double r = 22}) {
    final cs = Theme.of(context).colorScheme;
    final solidBg = Color.alphaBlend(cs.primaryContainer.withValues(alpha: 1.0), cs.surface.withValues(alpha: 1.0));
    final norm = _normAvatar(url);
    return CircleAvatar(
      radius: r,
      backgroundColor: solidBg,
      foregroundImage: norm == null ? null : artProvider(norm, size: r * 2),
      child: Text(
        name.isEmpty ? '?' : name.characters.first.toUpperCase(),
        style: TextStyle(color: cs.onPrimaryContainer, fontWeight: FontWeight.w700),
      ),
    );
  }

  Future<void> _confirmLeave(Together tg) async {
    final closing = tg.isHost;
    if (!await showPolyConfirmDialog(
      context,
      title: closing ? tr('Закрыть комнату?') : tr('Выйти из комнаты?'),
      message: closing
          ? tr('Комната завершится для всех участников.')
          : tr('Ты отключишься от совместного прослушивания.'),
    )) {
      return;
    }
    if (!mounted || _busy) return;
    await _run(tg.leave);
  }

  Widget _buildQueueTab(BuildContext context, Map<String, dynamic> room, ScrollController sheetScroll) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final tg = Together.instance;
    final members = [for (final m in (room['members'] as List? ?? const [])) if (m is Map) m];
    final rawQueue = [for (final q in (room['queue'] as List? ?? const [])) if (q is Map) q];
    final curIdx = rawQueue.isEmpty ? 0 : ((room['index'] as num?)?.toInt() ?? 0).clamp(0, rawQueue.length - 1);

    return ListView(
      controller: sheetScroll,
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
      children: [
        Text(tr('Сейчас в комнате'), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
        const SizedBox(height: 10),
        SizedBox(
          height: 74,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              for (final m in members)
                Padding(
                  padding: const EdgeInsets.only(right: 14),
                  child: Column(
                    children: [
                      _avatar(context, m['avatar_url'] as String?, m['name'] as String? ?? ''),
                      const SizedBox(height: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 72),
                        child: Text(
                          m['name'] as String? ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text(tr('Позвать друзей'), style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        FutureBuilder<List<ProfileUser>>(
          future: _friends,
          builder: (context, snap) {
            final inRoomIds = {for (final m in members) if (m['id'] != null) m['id']};
            final inRoomUsers = {for (final m in members) if (m['username'] != null) m['username']};
            final list = [
              for (final u in snap.data ?? const <ProfileUser>[])
                if (u.handle.isNotEmpty &&
                    !inRoomIds.contains(u.id) &&
                    (u.username == null || !inRoomUsers.contains(u.username)))
                  u,
            ];
            if (snap.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.all(14),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            if (list.isEmpty) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  tr('Некого звать — добавь друзей в профиле'),
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              );
            }
            return Column(
              children: [
                for (final u in list.take(8))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    tileColor: Colors.transparent,
                    leading: _avatar(context, u.avatarUrl, u.name, r: 19),
                    title: Text(u.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: _invited.contains(u.handle)
                        ? Text(tr('Позван'), style: TextStyle(color: cs.primary, fontWeight: FontWeight.w700))
                        : FilledButton.tonal(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 14),
                            ),
                            onPressed: _busy
                                ? null
                                : () => _run(() async {
                                      await tg.invite(u.handle);
                                      _invited.add(u.handle);
                                    }),
                            child: Text(tr('Позвать')),
                          ),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: Text(
                tr('Очередь комнаты'),
                style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            TextButton.icon(
              onPressed: () => _selectTab(2),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(tr('Добавить трек')),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (rawQueue.isEmpty)
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(22),
            ),
            child: Column(
              children: [
                Icon(Icons.queue_music_rounded, size: 34, color: cs.onSurfaceVariant),
                const SizedBox(height: 8),
                Text(
                  tr('Очередь пока пуста — добавь первый трек для всех'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                FilledButton.tonalIcon(
                  onPressed: () => _selectTab(2),
                  icon: const Icon(Icons.search_rounded, size: 18),
                  label: Text(tr('Найти трек')),
                ),
              ],
            ),
          )
        else
          for (var qi = curIdx; qi < min(rawQueue.length, curIdx + 40); qi++)
            Builder(builder: (_) {
              final item = rawQueue[qi];
              final isCurrent = qi == curIdx;
              final art = item['artwork'] as String?;
              return Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Material(
                  color: isCurrent ? cs.secondaryContainer : cs.surfaceContainer,
                  borderRadius: BorderRadius.circular(18),
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    dense: true,
                    tileColor: Colors.transparent,
                    onTap: () {
                      tick();
                      tg.local('jump', index: qi);
                    },
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: SizedBox.square(
                        dimension: 44,
                        child: art == null || art.isEmpty
                            ? ColoredBox(
                                color: cs.surfaceContainerHigh,
                                child: Icon(Icons.music_note_rounded, color: cs.onSurfaceVariant),
                              )
                            : artImage(art),
                      ),
                    ),
                    title: Text(
                      item['title'] as String? ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w600,
                        color: isCurrent ? cs.onSecondaryContainer : cs.onSurface,
                      ),
                    ),
                    subtitle: Text(
                      item['artist'] as String? ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isCurrent ? cs.onSecondaryContainer.withValues(alpha: .8) : cs.onSurfaceVariant,
                      ),
                    ),
                    trailing: isCurrent
                        ? Icon(Icons.graphic_eq_rounded, size: 20, color: cs.primary)
                        : (qi == curIdx + 1
                            ? Text(
                                tr('След.'),
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.primary),
                              )
                            : null),
                  ),
                ),
              );
            }),
      ],
    );
  }

  Widget _buildChatTab(BuildContext context, Map<String, dynamic> room, ScrollController sheetScroll) {
    final cs = Theme.of(context).colorScheme;
    final tg = Together.instance;
    final msgs = tg.messagesOf(room);
    final myId = Api.instance.account.value?.id ?? 0;

    if (msgs.isNotEmpty && msgs.last.id != _lastAutoScrolledMsgId) {
      _lastAutoScrolledMsgId = msgs.last.id;
      _scrollChatToBottom();
    }

    return Column(
      children: [
        Expanded(
          child: msgs.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      tr('Напиши в чат — сообщение увидят все в комнате'),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              : ListView.builder(
                  controller: _chatScroll,
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  itemCount: msgs.length,
                  itemBuilder: (_, i) {
                    final m = msgs[i];
                    final mine = myId > 0 && m.userId == myId;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Row(
                        mainAxisAlignment: mine ? MainAxisAlignment.end : MainAxisAlignment.start,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          if (!mine) ...[
                            _avatar(context, m.avatarUrl, m.name, r: 15),
                            const SizedBox(width: 8),
                          ],
                          Flexible(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                              decoration: BoxDecoration(
                                color: mine ? cs.primaryContainer : cs.surfaceContainerHigh,
                                borderRadius: BorderRadius.only(
                                  topLeft: const Radius.circular(18),
                                  topRight: const Radius.circular(18),
                                  bottomLeft: Radius.circular(mine ? 18 : 6),
                                  bottomRight: Radius.circular(mine ? 6 : 18),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          mine ? tr('Ты') : m.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w800,
                                            color: mine ? cs.onPrimaryContainer : cs.primary,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        relTime(m.createdAt),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: (mine ? cs.onPrimaryContainer : cs.onSurfaceVariant)
                                              .withValues(alpha: .72),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    m.text,
                                    style: TextStyle(
                                      fontSize: 14,
                                      color: mine ? cs.onPrimaryContainer : cs.onSurface,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _chatCtrl,
                    maxLength: 500,
                    minLines: 1,
                    maxLines: 3,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _submitChat(),
                    decoration: InputDecoration(
                      counterText: '',
                      hintText: tr('Сообщение в комнату…'),
                      isDense: true,
                      filled: true,
                      fillColor: cs.surfaceContainerHigh,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  onPressed: _sendingChat ? null : _submitChat,
                  tooltip: tr('Отправить'),
                  icon: _sendingChat
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send_rounded, size: 20),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAddTrackTab(BuildContext context, ScrollController sheetScroll) {
    final cs = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 360;

    Widget buildTrackList(List<Track> tracks, {required bool isSuggestions}) {
      if (tracks.isEmpty) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              isSuggestions ? tr('Введи название трека или артиста выше') : tr('Ничего не найдено'),
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
          ),
        );
      }
      return ListView.builder(
        controller: sheetScroll,
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
        itemCount: tracks.length,
        itemBuilder: (_, idx) {
          final trk = tracks[idx];
          final afterAdded = _addedKeys.contains('${_key(trk)}:after_next');
          final endAdded = _addedKeys.contains('${_key(trk)}:end');
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Material(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(18),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: SizedBox.square(
                            dimension: 44,
                            child: trk.artwork == null
                                ? ColoredBox(
                                    color: cs.surfaceContainerHigh,
                                    child: Icon(Icons.music_note_rounded, color: cs.onSurfaceVariant),
                                  )
                                : artImage(trk.artwork!),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                trk.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                              ),
                              Text(
                                trk.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Flexible(
                          child: FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12),
                              textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                            ),
                            onPressed: () => _addTrackToRoom(trk, 'after_next'),
                            icon: Icon(afterAdded ? Icons.check_rounded : Icons.playlist_play_rounded, size: 17),
                            label: Text(tr('После след.'), maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12),
                              textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                            ),
                            onPressed: () => _addTrackToRoom(trk, 'end'),
                            icon: Icon(endAdded ? Icons.check_rounded : Icons.add_to_queue_rounded, size: 16),
                            label: Text(tr('В конец'), maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
          child: TextField(
            controller: _searchCtrl,
            onChanged: _onSearchChanged,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: tr('Найти трек для общей очереди…'),
              prefixIcon: const Icon(Icons.search_rounded),
              suffixIcon: _searchCtrl.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        _searchCtrl.clear();
                        _onSearchChanged('');
                      },
                    ),
              isDense: true,
              filled: true,
              fillColor: cs.surfaceContainerHigh,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide.none,
              ),
            ),
          ),
        ),
        Expanded(
          child: _searching
              ? const Center(child: CircularProgressIndicator())
              : _searchResults != null
                  ? buildTrackList(_searchResults!, isSuggestions: false)
                  : FutureBuilder<List<Track>>(
                      future: _likesFuture,
                      builder: (context, snap) {
                        if (snap.connectionState != ConnectionState.done) {
                          return const Center(child: CircularProgressIndicator());
                        }
                        return buildTrackList(
                          (snap.data ?? const <Track>[]).where((t) => t.source != 'local').take(30).toList(),
                          isSuggestions: true,
                        );
                      },
                    ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final tg = Together.instance;

    return ValueListenableBuilder<Map<String, dynamic>?>(
      valueListenable: tg.room,
      builder: (context, room, _) {
          if (room == null) {
          final isEn = appLang.value == 'en';
          Widget featurePill(IconData icon, String label) => Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.28),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 14, color: cs.primary),
                    const SizedBox(width: 5),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                  ],
                ),
              );

          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
              child: Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: cs.surfaceContainer,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.28),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 46,
                          height: 46,
                          decoration: BoxDecoration(
                            color: cs.primaryContainer,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Icon(
                            Icons.groups_rounded,
                            size: 25,
                            color: cs.onPrimaryContainer,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: ShapeDecoration(
                            color: cs.secondaryContainer,
                            shape: const StadiumBorder(),
                          ),
                          child: Text(
                            isEn ? 'LIVE PARTY' : 'СОВМЕСТНЫЙ ЭФИР',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.6,
                              color: cs.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      tr('Слушать вместе'),
                      style: t.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      tr('Создай комнату и позови друзей: у всех будет играть одно и то же в одну секунду, с общим чатом и очередью.'),
                      style: TextStyle(
                        color: cs.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        featurePill(
                          Icons.bolt_rounded,
                          isEn ? 'Sub-second sync' : 'Синхронно до секунды',
                        ),
                        featurePill(
                          Icons.queue_music_rounded,
                          isEn ? 'Shared queue' : 'Общая очередь',
                        ),
                        featurePill(
                          Icons.forum_outlined,
                          isEn ? 'Live room chat' : 'Живой чат',
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                        shape: const StadiumBorder(),
                      ),
                      onPressed: _busy ? null : () => _run(tg.create),
                      icon: _busy
                          ? SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: cs.onPrimary,
                              ),
                            )
                          : const Icon(Icons.groups_rounded),
                      label: Text(
                        tr('Создать комнату'),
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: DraggableScrollableSheet(
            initialChildSize: 0.80,
            minChildSize: 0.50,
            maxChildSize: 0.94,
            expand: false,
            builder: (context, sheetScroll) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 14, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          tr('Слушать вместе'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: t.textTheme.headlineSmall,
                        ),
                      ),
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                        ),
                        onPressed: _busy ? null : () => _confirmLeave(tg),
                        icon: const Icon(Icons.logout_rounded, size: 17),
                        label: Text(tg.isHost ? tr('Закрыть') : tr('Выйти')),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: ValueListenableBuilder<int>(
                    valueListenable: tg.unreadChat,
                    builder: (_, unread, _) => PillSwitch(
                      dense: true,
                      items: [
                        (Icons.queue_music_rounded, tr('Очередь')),
                        (Icons.chat_bubble_outline_rounded, unread > 0 ? '${tr('Чат')} ($unread)' : tr('Чат')),
                        (Icons.add_rounded, tr('+ Трек')),
                      ],
                      selected: _tab,
                      onChanged: _selectTab,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Expanded(
                  child: switch (_tab) {
                    1 => _buildChatTab(context, room, sheetScroll),
                    2 => _buildAddTrackTab(context, sheetScroll),
                    _ => _buildQueueTab(context, room, sheetScroll),
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
