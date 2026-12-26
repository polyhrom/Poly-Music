// «Слушать вместе»: friends in one room hear the same queue at the same moment.
//
// The server keeps the room's one true state (queue, index, playing, position at a
// server time, plus live chat messages). This phone long-polls it, follows every change
// (new queue, other track, pause, seek, drift past 2 s, chat), and sends what its user
// does — the audio handler reports each control through [RoomLink].
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;

import 'api.dart';
import 'art.dart';
import 'audio.dart' show RoomLink;
import 'confirm_dialog.dart';
import 'flow_surface.dart' show FlowTrackRowHighlight;
import 'i18n.dart';
import 'main.dart' show audio;
import 'player_extras.dart' show PillSwitch;
import 'poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import 'profile_model.dart' show ProfileUser;
import 'profile_view.dart' show relTime;
import 'settings_page.dart' show tick;
import 'social.dart' show loadFriends;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart' show favorites;
import 'theme.dart' show isFlowSurfacePreset;

String _key(Track t) => '${t.source}:${t.id}';

Map<String, dynamic> roomTrackJson(Track t) => {
      'source': t.source,
      'id': t.id,
      'title': t.title,
      'artist': t.artist,
      'artwork': sanitizeRemoteArtUrl(t.artwork),
      'duration': t.durationSec,
    };

String? _normAvatar(Object? raw) {
  if (raw is! String || raw.isEmpty) return null;
  return sanitizeRemoteArtUrl(raw);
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

  /// Number of live members currently shown in the lobby.
  int get memberCount {
    final m = room.value?['members'];
    return m is List ? m.whereType<Map>().length : 0;
  }

  /// No single leader in the lobby: every participant has equal playback & queue
  /// control. Kept only as a deprecated compatibility flag (always false for UI).
  bool get isHost => false;

  /// Deterministic lowest-member-ID election so exactly one client runs background
  /// related-track top-up even after the original creator leaves.
  bool _shouldTopUp(Map<String, dynamic> s) {
    final me = Api.instance.account.value;
    if (me == null) return false;
    final raw = s['members'];
    if (raw is! List || raw.isEmpty) return true;
    int? minId;
    for (final m in raw) {
      if (m is Map) {
        final id = (m['id'] as num?)?.toInt();
        if (id != null && (minId == null || id < minId)) minId = id;
      }
    }
    return minId == null || minId == me.id;
  }

  int _version = 0;
  int _lastPlaybackRev = 0;
  int _lastSeekRev = 0;
  int _gen = 0;
  List<String> _queueKeys = const [];
  bool _chatVisible = false;
  int _lastSeenMsgId = 0;

  /// Estimated `server_ms - local_ms` clock offset (with half-RTT compensation).
  double? _clockOffsetMs;

  /// When the last state arrived here (fallback if `server_time`/`at` absent).
  DateTime _stateAt = DateTime.now();
  DateTime _applyingUntil = DateTime(0);
  Timer? _drift;
  bool _toppingUp = false;
  final Map<String, Track> _tracks = {};

  /// Coalescing latest-state-wins follow loop (never deadlocks or piles up stale steps).
  Map<String, dynamic>? _pendingFollow;
  bool _draining = false;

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
    final rawQ = audio.queueFromWindow;
    final rawCur = audio.player.currentIndex ?? 0;
    final curTrack = (rawCur >= 0 && rawCur < rawQ.length) ? rawQ[rawCur] : null;
    final q = [for (final t in rawQ) if (t.source != 'local') t];
    final capped = q.take(500).toList();
    final mapped = curTrack == null ? 0 : capped.indexWhere((t) => _key(t) == _key(curTrack));
    final t0 = DateTime.now();
    final s = await Api.instance.roomCreate({
      'queue': [for (final t in capped) roomTrackJson(t)],
      'index': capped.isEmpty ? 0 : (mapped < 0 ? 0 : mapped),
      'position_ms': capped.isEmpty ? 0 : audio.player.position.inMilliseconds,
      'playing': capped.isNotEmpty && audio.player.playing,
    });
    _updateClockOffset(s, t0);
    _enter(s);
  }

  Future<void> start() => create();

  Future<void> join(String code) async {
    final clean = code.trim().replaceFirst(RegExp(r'^#+'), '').toLowerCase();
    final t0 = DateTime.now();
    final s = await Api.instance.roomJoin(clean);
    _updateClockOffset(s, t0);
    _enter(s);
  }

  Future<void> leave() async {
    final c = code;
    _exit();
    if (c != null) await Api.instance.roomLeave(c).catchError((_) => <String, dynamic>{});
  }

  Future<void> invite(String username) async {
    final c = code;
    if (c != null) await Api.instance.roomInvite(c, username);
  }

  void _updateClockOffset(Map<String, dynamic> s, DateTime reqStart) {
    final serverMs = (s['server_time'] as num?)?.toInt() ?? (s['at'] as num?)?.toInt();
    if (serverMs == null || serverMs <= 0) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final rttMs = (nowMs - reqStart.millisecondsSinceEpoch).clamp(0, 4000);
    // Midpoint estimate of local clock when server stamped `server_time`
    final sample = serverMs - (nowMs - rttMs / 2.0);
    if (_clockOffsetMs == null) {
      _clockOffsetMs = sample;
    } else {
      // Smooth EMA (prefer tighter samples when RTT is small)
      final alpha = rttMs < 400 ? 0.35 : 0.15;
      _clockOffsetMs = _clockOffsetMs! * (1.0 - alpha) + sample * alpha;
    }
  }

  void _enter(Map<String, dynamic> s) {
    _exit();
    audio.room = this;
    _queueKeys = const [];
    _version = 0;
    _lastPlaybackRev = 0;
    _lastSeekRev = 0;
    _lastSeenMsgId = _maxMsgId(s);
    unreadChat.value = 0;
    final gen = ++_gen;
    _apply(s, expectedGen: gen, force: true);
    _drift = Timer.periodic(const Duration(seconds: 3), (_) => _fixDrift());
    _loop(gen);
  }

  void _exit() {
    _gen++;
    _version = 0;
    _lastPlaybackRev = 0;
    _lastSeekRev = 0;
    _pendingFollow = null;
    _clockOffsetMs = null;
    _drift?.cancel();
    audio.room = null;
    _chatVisible = false;
    _lastSeenMsgId = 0;
    _queueKeys = const [];
    _tracks.clear();
    unreadChat.value = 0;
    room.value = null;
  }

  // ── following the room

  Future<void> _loop(int gen) async {
    var fails = 0;
    while (gen == _gen) {
      final c = code;
      if (c == null) return;
      final t0 = DateTime.now();
      try {
        final s = await Api.instance.roomPoll(c, _version).timeout(const Duration(seconds: 40));
        if (gen != _gen) return;
        fails = 0;
        _updateClockOffset(s, t0);
        _apply(s, expectedGen: gen, expectedCode: c);
      } on ApiException catch (e) {
        if (gen != _gen) return;
        if (e.code == 'not_found') {
          _exit(); // room ended (empty or away too long)
          onClosed?.call();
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
  VoidCallback? onClosed;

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

  bool _isPureNonPlaybackUpdate(
    Map<String, dynamic>? prev,
    Map<String, dynamic> next, {
    required bool explicitSeek,
    required bool playbackChanged,
  }) {
    if (prev == null || explicitSeek || playbackChanged) return false;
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
    return (audio.player.position - _target(next)).inMilliseconds.abs() <= 900;
  }

  void _apply(
    Map<String, dynamic> s, {
    int? expectedGen,
    String? expectedCode,
    bool force = false,
  }) {
    if (expectedGen != null && expectedGen != _gen) return;
    if (expectedCode != null) {
      if (code != expectedCode) return;
      final incomingCode = s['code'];
      if (incomingCode is String && incomingCode != expectedCode) return;
    }
    final v = (s['version'] as num?)?.toInt() ?? 0;
    if (!force && v < _version) return; // an older answer arriving late
    final prev = room.value;
    final same = !force && v == _version && prev != null;
    final nextPlaybackRev = (s['playback_rev'] as num?)?.toInt() ?? 0;
    final nextSeekRev = (s['seek_rev'] as num?)?.toInt() ?? 0;
    final lastAction = (s['last_action'] as String?) ?? '';
    final actorId = (s['actor_id'] as num?)?.toInt();
    final myId = Api.instance.account.value?.id;
    final fromSelf = actorId != null && myId != null && actorId == myId;

    final explicitSeek = !force && (nextSeekRev > _lastSeekRev || lastAction == 'seek');
    final playbackChanged = force ||
        nextPlaybackRev > _lastPlaybackRev ||
        (prev != null &&
            ((prev['playing'] == true) != (s['playing'] == true) ||
                ((prev['index'] as num?)?.toInt() ?? 0) != ((s['index'] as num?)?.toInt() ?? 0)));

    _version = v;
    if (nextPlaybackRev > _lastPlaybackRev) _lastPlaybackRev = nextPlaybackRev;
    if (nextSeekRev > _lastSeekRev) _lastSeekRev = nextSeekRev;
    room.value = s;
    _stateAt = DateTime.now();
    _updateUnreadChat(s);
    if (same) {
      // 25s keepalive heartbeat: silently correct drift if playing
      _fixDrift();
      return;
    }

    // Ignore our own immediate play/pause/seek echo when local player already matches,
    // preventing scrub stutter or self-fighting during rapid drags.
    if (!force && fromSelf && (lastAction == 'seek' || lastAction == 'play' || lastAction == 'pause')) {
      final rawQ = _rawKeys(s);
      final targetIdx = rawQ.isEmpty ? 0 : ((s['index'] as num?)?.toInt() ?? 0).clamp(0, rawQ.length - 1);
      final sameQ = rawQ.length == _queueKeys.length && rawQ.indexed.every((e) => e.$2 == _queueKeys[e.$1]);
      if (sameQ &&
          audio.globalIndex == targetIdx &&
          audio.player.playing == (s['playing'] == true) &&
          (audio.player.position - _target(s)).inMilliseconds.abs() <= 1400) {
        return;
      }
    }

    if (!force &&
        _isPureNonPlaybackUpdate(
          prev,
          s,
          explicitSeek: explicitSeek,
          playbackChanged: playbackChanged,
        )) {
      return;
    }

    _pendingFollow = <String, dynamic>{
      'state': s,
      'gen': _gen,
      'explicitSeek': explicitSeek,
      'fromSelf': fromSelf,
    };
    if (!_draining) {
      unawaited(_drainFollowLoop());
    }
  }

  Future<void> _drainFollowLoop() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_pendingFollow != null) {
        final job = _pendingFollow!;
        _pendingFollow = null;
        final s = job['state'] as Map<String, dynamic>;
        final gen = job['gen'] as int;
        final explicitSeek = job['explicitSeek'] == true;
        final fromSelf = job['fromSelf'] == true;
        try {
          await _follow(s, gen, explicitSeek: explicitSeek, fromSelf: fromSelf);
        } catch (_) {}
      }
    } finally {
      _draining = false;
    }
  }

  Future<List<Track>> _queueOf(Map<String, dynamic> s) async {
    final items = [
      for (final j in (s['queue'] as List? ?? const []).take(500))
        if (j is Map) j,
    ];
    String k(Map j) => '${j['source']}:${j['id']}';
    // New tracks all at once (capped to 500 entries, artwork sanitized defense-in-depth).
    await Future.wait([
      for (final j in items)
        if (!_tracks.containsKey(k(j)))
          trackFromLink(
            source: j['source'] as String? ?? '',
            id: j['id'] as String? ?? '',
            title: j['title'] as String? ?? '',
            artist: j['artist'] as String? ?? '',
            artwork: sanitizeRemoteArtUrl(j['artwork'] as String?),
          ).then<void>((t) => _tracks[k(j)] = t, onError: (_) {}),
    ]);
    if (_tracks.length > 600) {
      final active = {for (final j in items) k(j)};
      _tracks.removeWhere((key, _) => !active.contains(key));
    }
    return [for (final j in items) if (_tracks[k(j)] != null) _tracks[k(j)]!];
  }

  Duration _target(Map<String, dynamic> s) {
    var ms = (s['position_ms'] as num?)?.toInt() ?? 0;
    if (s['playing'] == true) {
      final atMs = (s['at'] as num?)?.toInt() ?? (s['server_time'] as num?)?.toInt();
      if (atMs != null && atMs > 0 && _clockOffsetMs != null) {
        final serverNow = DateTime.now().millisecondsSinceEpoch + _clockOffsetMs!.round();
        ms += max(0, serverNow - atMs);
      } else {
        ms += max(0, DateTime.now().difference(_stateAt).inMilliseconds);
      }
    }
    return Duration(milliseconds: max(0, ms));
  }

  Future<void> _follow(
    Map<String, dynamic> s,
    int gen, {
    bool explicitSeek = false,
    bool fromSelf = false,
  }) async {
    bool stale() => gen != _gen || audio.room != this || !identical(s, room.value);
    if (stale()) return; // left, or a newer state is queued
    final queue = await _queueOf(s);
    if (stale()) return;
    if (queue.isEmpty) {
      _queueKeys = const [];
      return;
    }
    final index = ((s['index'] as num?)?.toInt() ?? 0).clamp(0, queue.length - 1);
    final keys = [for (final t in queue) _key(t)];
    final wantPlaying = s['playing'] == true;
    final p = audio.player;
    _applyingUntil = DateTime.now().add(const Duration(seconds: 2));
    final sameQueue = keys.length == _queueKeys.length && keys.indexed.every((e) => e.$2 == _queueKeys[e.$1]);

    // Seek threshold: tight 250ms for explicit remote seeks, 350ms on play/pause toggles,
    // 900ms for passive drift.
    final seekTolMs = (explicitSeek && !fromSelf) ? 250 : (wantPlaying != p.playing ? 350 : 900);

    if (!sameQueue) {
      _queueKeys = keys;
      final cur = audio.current;
      if (cur != null && index < queue.length && _key(cur) == _key(queue[index])) {
        await audio.syncRemoteQueue(queue, index);
        if (stale()) return;
        final tgt = _target(s);
        if ((p.position - tgt).inMilliseconds.abs() > seekTolMs) {
          await p.seek(tgt);
        }
      } else {
        // Load directly at the synced position & play state (never blocks on `_ap.play()`!)
        await audio.playList(
          queue,
          index,
          remote: true,
          autoPlay: wantPlaying,
          initialPosition: _target(s),
        );
        if (stale()) return;
      }
    } else if (index != audio.globalIndex) {
      final local = index - audio.windowStart;
      if (local >= 0 && local < audio.tracks.length) {
        await p.seek(_target(s), index: local);
      } else {
        await audio.playList(
          queue,
          index,
          remote: true,
          autoPlay: wantPlaying,
          initialPosition: _target(s),
        );
        if (stale()) return;
      }
    } else {
      final tgt = _target(s);
      if ((p.position - tgt).inMilliseconds.abs() > seekTolMs) {
        await p.seek(tgt);
      }
    }
    if (stale()) return;
    if (wantPlaying && !p.playing) {
      final tgt = _target(s);
      if ((p.position - tgt).inMilliseconds.abs() > 350) {
        await p.seek(tgt);
      }
      if (stale()) return;
      unawaited(p.play());
    } else if (!wantPlaying && p.playing) {
      await p.pause();
      if (stale()) return;
      final tgt = _target(s);
      if ((p.position - tgt).inMilliseconds.abs() > 250) {
        await p.seek(tgt);
      }
    }
    if (stale()) return;
    _applyingUntil = DateTime.now().add(const Duration(milliseconds: 500));
    // One deterministically elected peer keeps related tracks flowing near queue end.
    if (_shouldTopUp(s) && index >= queue.length - 3) unawaited(_topUp(queue.last));
  }

  void _fixDrift() {
    final s = room.value;
    if (s == null || s['playing'] != true || applying || _draining) return;
    final p = audio.player;
    if (!p.playing) return;
    final tgt = _target(s);
    if ((p.position - tgt).inMilliseconds.abs() > 900) {
      _applyingUntil = DateTime.now().add(const Duration(milliseconds: 700));
      p.seek(tgt);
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
    final gen = _gen;
    final t0 = DateTime.now();
    Api.instance.roomAction(c, body).then(
      (s) {
        _updateClockOffset(s, t0);
        _apply(s, expectedGen: gen, expectedCode: c);
      },
      onError: (_) {},
    );
  }

  @override
  Future<void> send(String action, [Map<String, dynamic> extra = const {}]) async {
    final c = code;
    if (c == null) return;
    final gen = _gen;
    final t0 = DateTime.now();
    try {
      final s = await Api.instance.roomAction(c, {'action': action, ...extra});
      _updateClockOffset(s, t0);
      _apply(s, expectedGen: gen, expectedCode: c);
    } catch (_) {}
  }

  Future<void> sendChat(String text) async {
    final trimmed = text.trim();
    final c = code;
    if (c == null || trimmed.isEmpty) return;
    final gen = _gen;
    final s = await Api.instance.roomAction(c, {'action': 'chat', 'text': trimmed});
    _apply(s, expectedGen: gen, expectedCode: c);
  }

  Future<void> addTracks(List<Track> list, {String position = 'end'}) async {
    final c = code;
    if (c == null) return;
    final gen = _gen;
    final payload = [for (final t in list) if (t.source != 'local') roomTrackJson(t)];
    if (payload.isEmpty) return;
    final s = await Api.instance.roomAction(c, {
      'action': 'add',
      'position': position,
      'tracks': payload,
    });
    _apply(s, expectedGen: gen, expectedCode: c);
  }

  @override
  void local(String action, {int? positionMs, int? index}) =>
      _send({'action': action, 'position_ms': ?positionMs, 'index': ?index});

  @override
  void localQueue(List<Track> list, int index) {
    if (list.isEmpty) return;
    final safeIndex = index.clamp(0, list.length - 1);
    final playable = [for (final t in list) if (t.source != 'local') t];
    if (playable.isEmpty) return;
    // At most 500 around the chosen track.
    final i = playable.indexWhere((t) => _key(t) == _key(list[safeIndex]));
    final from = max(0, (i < 0 ? 0 : i) - 50);
    final part = playable.skip(from).take(500).toList();
    _queueKeys = [for (final t in part) _key(t)];
    _send({'action': 'set_queue', 'queue': [for (final t in part) roomTrackJson(t)], 'index': max(0, (i < 0 ? 0 : i) - from)});
  }

  @override
  void advanced(int from) => _send({'action': 'advance', 'from': from});
}

/// Opens the room sheet: create / queue & members / live chat / inline track search.
Future<void> showTogetherSheet(BuildContext context, {int initialTab = 0}) {
  final isFlow = isFlowSurfacePreset();
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
  return showModalBottomSheet(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: isFlow ? flowBg : null,
    shape: isFlow
        ? RoundedRectangleBorder(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            side: BorderSide(
              color: flowInk.withValues(alpha: isDark ? 0.14 : 0.12),
              width: 1,
            ),
          )
        : null,
    constraints: const BoxConstraints(maxWidth: 580),
    builder: (_) => _TogetherSheet(initialTab: initialTab),
  );
}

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
      if (!mounted) return;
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
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final norm = _normAvatar(url);
    if (isFlow) {
      final fallbackBg = isDark ? const Color(0xFF121215) : const Color(0xFFE4E2DC);
      final letter = name.isEmpty ? '?' : name.characters.first.toUpperCase();
      return Container(
        width: r * 2,
        height: r * 2,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: fallbackBg,
          border: Border.all(
            color: ink.withValues(alpha: isDark ? 0.18 : 0.14),
            width: 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: norm != null
            ? Image(
                image: artProvider(norm, size: r * 2),
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Center(
                  child: Text(
                    letter,
                    style: TextStyle(
                      fontSize: r * 0.86,
                      fontWeight: FontWeight.w700,
                      color: ink,
                    ),
                  ),
                ),
              )
            : Center(
                child: Text(
                  letter,
                  style: TextStyle(
                    fontSize: r * 0.86,
                    fontWeight: FontWeight.w700,
                    color: ink,
                  ),
                ),
              ),
      );
    }
    final solidBg = Color.alphaBlend(cs.primaryContainer.withValues(alpha: 1.0), cs.surface.withValues(alpha: 1.0));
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
    final isLast = tg.memberCount <= 1;
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Выйти из комнаты?'),
      message: isLast
          ? tr('Ты последний участник — после выхода комната закроется.')
          : tr('Ты отключишься, но комната останется открытой для остальных.'),
    )) {
      return;
    }
    if (!mounted || _busy) return;
    await _run(tg.leave);
  }

  Widget _buildQueueTab(BuildContext context, Map<String, dynamic> room, ScrollController sheetScroll) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = t.brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.16 : 0.18);
    final subtle = ink.withValues(alpha: isDark ? 0.036 : 0.032);
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final tg = Together.instance;
    final members = [for (final m in (room['members'] as List? ?? const [])) if (m is Map) m];
    final rawQueue = [for (final q in (room['queue'] as List? ?? const [])) if (q is Map) q];
    final curIdx = rawQueue.isEmpty ? 0 : ((room['index'] as num?)?.toInt() ?? 0).clamp(0, rawQueue.length - 1);

    return ListView(
      controller: sheetScroll,
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
      children: [
        Text(
          isFlow ? '${tr('Сейчас в комнате').toUpperCase()} · ${members.length}' : tr('Сейчас в комнате'),
          style: TextStyle(
            fontSize: isFlow ? 10.5 : 13,
            fontWeight: FontWeight.w700,
            letterSpacing: isFlow ? 1.1 : 0,
            color: isFlow ? ink3 : cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 10),
        if (isFlow)
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final m in members)
                Container(
                  height: 32,
                  padding: const EdgeInsets.fromLTRB(4, 3, 10, 3),
                  decoration: BoxDecoration(
                    color: subtle,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: hairline,
                      width: 1,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _avatar(context, m['avatar_url'] as String?, m['name'] as String? ?? '', r: 11),
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 110),
                        child: Text(
                          m['name'] as String? ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: ink,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          )
        else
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
        const SizedBox(height: 14),
        Text(
          isFlow ? tr('Позвать друзей').toUpperCase() : tr('Позвать друзей'),
          style: isFlow
              ? TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.1,
                  color: ink3,
                )
              : t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
        ),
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
                child: Center(child: PolyLiquidLoader()),
              );
            }
            if (list.isEmpty) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  tr('Некого звать — добавь друзей в профиле'),
                  style: TextStyle(color: isFlow ? ink2 : cs.onSurfaceVariant, fontSize: 12.5),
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
                    title: Text(
                      u.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: isFlow ? TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: ink) : null,
                    ),
                    trailing: _invited.contains(u.handle)
                        ? Text(
                            tr('Позван'),
                            style: TextStyle(
                              color: isFlow ? ink2 : cs.primary,
                              fontWeight: FontWeight.w700,
                              fontSize: 12,
                            ),
                          )
                        : (isFlow
                            ? Material(
                                color: subtle,
                                shape: StadiumBorder(side: BorderSide(color: hairlineStrong)),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: _busy
                                      ? null
                                      : () => _run(() async {
                                            await tg.invite(u.handle);
                                            _invited.add(u.handle);
                                          }),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                                    child: Text(
                                      tr('Позвать'),
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: ink,
                                      ),
                                    ),
                                  ),
                                ),
                              )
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
                              )),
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
                isFlow ? tr('Очередь комнаты').toUpperCase() : tr('Очередь комнаты'),
                style: isFlow
                    ? TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.1,
                        color: ink3,
                      )
                    : t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (isFlow)
              GestureDetector(
                onTap: () => _selectTab(2),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.add_rounded, size: 15, color: ink),
                      const SizedBox(width: 4),
                      Text(
                        tr('Добавить трек'),
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink),
                      ),
                    ],
                  ),
                ),
              )
            else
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
              color: isFlow ? subtle : cs.surfaceContainer,
              borderRadius: BorderRadius.circular(isFlow ? 14 : 22),
              border: isFlow ? Border.all(color: hairline) : null,
            ),
            child: Column(
              children: [
                if (isFlow)
                  PolyMinimalIcon(PolyIconKind.queue, size: 28, color: ink3)
                else
                  Icon(Icons.queue_music_rounded, size: 34, color: cs.onSurfaceVariant),
                const SizedBox(height: 8),
                Text(
                  tr('Очередь пока пуста — добавь первый трек для всех'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: isFlow ? ink2 : cs.onSurfaceVariant, fontSize: 13),
                ),
                const SizedBox(height: 12),
                if (isFlow)
                  Material(
                    color: ink,
                    shape: const StadiumBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () => _selectTab(2),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.search_rounded, size: 16, color: ctaFg),
                            const SizedBox(width: 6),
                            Text(
                              tr('Найти трек'),
                              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: ctaFg),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                else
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
              final art = sanitizeRemoteArtUrl(item['artwork'] as String?);
              if (isFlow) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: FlowTrackRowHighlight(
                    active: isCurrent,
                    hovered: false,
                    radius: 8,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () {
                        tick();
                        tg.local('jump', index: qi);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: SizedBox.square(
                                dimension: 40,
                                child: art == null || art.isEmpty
                                    ? ColoredBox(
                                        color: subtle,
                                        child: Icon(Icons.music_note_rounded, size: 18, color: ink3),
                                      )
                                    : artImage(art),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item['title'] as String? ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w600,
                                      color: ink,
                                    ),
                                  ),
                                  Text(
                                    item['artist'] as String? ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12, color: ink2),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (isCurrent)
                              Icon(Icons.graphic_eq_rounded, size: 18, color: ink)
                            else if (qi == curIdx + 1)
                              Text(
                                tr('След.'),
                                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: ink),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }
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
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.16 : 0.18);
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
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
                      style: TextStyle(color: isFlow ? ink2 : cs.onSurfaceVariant),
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
                                color: isFlow
                                    ? ink.withValues(alpha: mine ? (isDark ? 0.08 : 0.07) : (isDark ? 0.036 : 0.03))
                                    : (mine ? cs.primaryContainer : cs.surfaceContainerHigh),
                                border: isFlow
                                    ? Border.all(
                                        color: mine ? hairlineStrong : hairline,
                                        width: 1,
                                      )
                                    : null,
                                borderRadius: BorderRadius.only(
                                  topLeft: const Radius.circular(16),
                                  topRight: const Radius.circular(16),
                                  bottomLeft: Radius.circular(mine ? 16 : 6),
                                  bottomRight: Radius.circular(mine ? 6 : 16),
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
                                            fontWeight: FontWeight.w700,
                                            color: isFlow
                                                ? (mine ? ink : ink2)
                                                : (mine ? cs.onPrimaryContainer : cs.primary),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        relTime(m.createdAt),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: isFlow
                                              ? ink3
                                              : (mine ? cs.onPrimaryContainer : cs.onSurfaceVariant)
                                                  .withValues(alpha: .72),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    m.text,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      color: isFlow
                                          ? ink
                                          : (mine ? cs.onPrimaryContainer : cs.onSurface),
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
                    style: isFlow ? TextStyle(fontSize: 13.5, color: ink) : null,
                    decoration: InputDecoration(
                      counterText: '',
                      hintText: tr('Сообщение в комнату…'),
                      hintStyle: isFlow ? TextStyle(color: ink3, fontSize: 13) : null,
                      isDense: true,
                      filled: true,
                      fillColor: isFlow ? ink.withValues(alpha: isDark ? 0.045 : 0.04) : cs.surfaceContainerHigh,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: isFlow ? BorderSide(color: hairline) : BorderSide.none,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: isFlow ? BorderSide(color: hairline) : BorderSide.none,
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: isFlow ? BorderSide(color: hairlineStrong) : BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (isFlow)
                  Material(
                    color: ink,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: _sendingChat ? null : _submitChat,
                      child: SizedBox(
                        width: 40,
                        height: 40,
                        child: Center(
                          child: _sendingChat
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: PolyLiquidLoader(strokeWidth: 2, color: ctaFg),
                                )
                              : Icon(Icons.arrow_forward_rounded, size: 19, color: ctaFg),
                        ),
                      ),
                    ),
                  )
                else
                  IconButton.filled(
                    onPressed: _sendingChat ? null : _submitChat,
                    tooltip: tr('Отправить'),
                    icon: _sendingChat
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: PolyLiquidLoader(strokeWidth: 2),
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
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.16 : 0.18);
    final subtle = ink.withValues(alpha: isDark ? 0.036 : 0.032);
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final compact = MediaQuery.sizeOf(context).width < 360;

    Widget buildTrackList(List<Track> tracks, {required bool isSuggestions}) {
      if (tracks.isEmpty) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              isSuggestions ? tr('Введи название трека или артиста выше') : tr('Ничего не найдено'),
              textAlign: TextAlign.center,
              style: TextStyle(color: isFlow ? ink2 : cs.onSurfaceVariant),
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
              color: isFlow ? subtle : cs.surfaceContainer,
              shape: isFlow
                  ? RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                      side: BorderSide(color: hairline, width: 1),
                    )
                  : RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(isFlow ? 7 : 10),
                          child: SizedBox.square(
                            dimension: 44,
                            child: trk.artwork == null
                                ? ColoredBox(
                                    color: isFlow ? subtle : cs.surfaceContainerHigh,
                                    child: Icon(Icons.music_note_rounded, color: isFlow ? ink3 : cs.onSurfaceVariant),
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
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 14,
                                  color: isFlow ? ink : null,
                                ),
                              ),
                              Text(
                                trk.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: isFlow ? ink2 : cs.onSurfaceVariant),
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
                        if (isFlow) ...[
                          Flexible(
                            child: Material(
                              color: afterAdded ? ink : ink.withValues(alpha: isDark ? 0.08 : 0.07),
                              shape: StadiumBorder(side: BorderSide(color: hairlineStrong)),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: () => _addTrackToRoom(trk, 'after_next'),
                                child: Padding(
                                  padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        afterAdded ? Icons.check_rounded : Icons.playlist_play_rounded,
                                        size: 16,
                                        color: afterAdded ? ctaFg : ink,
                                      ),
                                      const SizedBox(width: 5),
                                      Flexible(
                                        child: Text(
                                          tr('После след.'),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: afterAdded ? ctaFg : ink,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Material(
                              color: endAdded ? ink : Colors.transparent,
                              shape: StadiumBorder(side: BorderSide(color: hairlineStrong)),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: () => _addTrackToRoom(trk, 'end'),
                                child: Padding(
                                  padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        endAdded ? Icons.check_rounded : Icons.add_to_queue_rounded,
                                        size: 15,
                                        color: endAdded ? ctaFg : ink,
                                      ),
                                      const SizedBox(width: 5),
                                      Flexible(
                                        child: Text(
                                          tr('В конец'),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: endAdded ? ctaFg : ink,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ] else ...[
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
            style: isFlow ? TextStyle(fontSize: 13.5, color: ink) : null,
            decoration: InputDecoration(
              hintText: tr('Найти трек для общей очереди…'),
              hintStyle: isFlow ? TextStyle(color: ink3, fontSize: 13) : null,
              prefixIcon: Icon(Icons.search_rounded, color: isFlow ? ink2 : null),
              suffixIcon: _searchCtrl.text.isEmpty
                  ? null
                  : IconButton(
                      icon: Icon(Icons.close_rounded, size: 18, color: isFlow ? ink2 : null),
                      onPressed: () {
                        _searchCtrl.clear();
                        _onSearchChanged('');
                      },
                    ),
              isDense: true,
              filled: true,
              fillColor: isFlow ? ink.withValues(alpha: isDark ? 0.045 : 0.04) : cs.surfaceContainerHigh,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: isFlow ? BorderSide(color: hairline) : BorderSide.none,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: isFlow ? BorderSide(color: hairline) : BorderSide.none,
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: isFlow ? BorderSide(color: hairlineStrong) : BorderSide.none,
              ),
            ),
          ),
        ),
        Expanded(
          child: _searching
              ? const Center(child: PolyLiquidLoader())
              : _searchResults != null
                  ? buildTrackList(_searchResults!, isSuggestions: false)
                  : FutureBuilder<List<Track>>(
                      future: _likesFuture,
                      builder: (context, snap) {
                        if (snap.connectionState != ConnectionState.done) {
                          return const Center(child: PolyLiquidLoader());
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
    final tg = Together.instance;

    return ValueListenableBuilder<Map<String, dynamic>?>(
      valueListenable: tg.room,
      builder: (context, room, _) {
        if (room == null) {
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
              child: TogetherLobbyHero(
                busy: _busy,
                onCreate: () => _run(tg.create),
                onJoinCode: (code) => _run(() => tg.join(code)),
              ),
            ),
          );
        }

        final isFlow = isFlowSurfacePreset();
        final isDark = t.brightness == Brightness.dark;
        final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
        final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
        final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
        final hairlineStrong = ink.withValues(alpha: isDark ? 0.16 : 0.18);
        final subtle = ink.withValues(alpha: isDark ? 0.036 : 0.032);
        final roomCode = (room['code'] as String?) ?? '';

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
                if (isFlow) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                      decoration: BoxDecoration(
                        color: subtle,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: hairlineStrong, width: 1),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: const BoxDecoration(
                              color: Color(0xFF7FDCA4),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  roomCode.isNotEmpty
                                      ? '${tr('Комната')} #$roomCode'
                                      : tr('Слушать вместе'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.2,
                                    color: ink,
                                  ),
                                ),
                                Text(
                                  tr('Общий эфир с друзьями'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11.5, color: ink2),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Material(
                            color: Colors.transparent,
                            shape: StadiumBorder(side: BorderSide(color: hairlineStrong)),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: _busy ? null : () => _confirmLeave(tg),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.logout_rounded, size: 14, color: ink),
                                    const SizedBox(width: 5),
                                    Text(
                                      tr('Выйти'),
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: ink,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: ValueListenableBuilder<int>(
                      valueListenable: tg.unreadChat,
                      builder: (_, unread, _) {
                        Widget flowTab(String label, int idx) {
                          final active = _tab == idx;
                          return InkWell(
                            onTap: () => _selectTab(idx),
                            splashFactory: NoSplash.splashFactory,
                            highlightColor: Colors.transparent,
                            child: Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    label,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                                      color: active ? ink : ink2,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  AnimatedContainer(
                                    duration: const Duration(milliseconds: 180),
                                    curve: Curves.easeOutCubic,
                                    height: 2,
                                    width: active ? 28 : 0,
                                    decoration: BoxDecoration(
                                      color: ink,
                                      borderRadius: BorderRadius.circular(2),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }

                        return Container(
                          decoration: BoxDecoration(
                            border: Border(bottom: BorderSide(color: hairline, width: 1)),
                          ),
                          child: Row(
                            children: [
                              flowTab(tr('Очередь'), 0),
                              const SizedBox(width: 18),
                              flowTab(unread > 0 ? '${tr('Чат')} ($unread)' : tr('Чат'), 1),
                              const SizedBox(width: 18),
                              flowTab(tr('+ Трек'), 2),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ] else ...[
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
                          label: Text(tr('Выйти')),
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
                ],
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

/// Strictly monochrome tucked top-right halftone dot-matrix accent for
/// «Слушать вместе» (ZERO rainbow gradients, ZERO frame edges).
class _TogetherMonoDotMatrixPainter extends CustomPainter {
  const _TogetherMonoDotMatrixPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 1) return;
    const cell = 7.2;
    final cols = (size.width / cell).ceil();
    final rows = (size.height / cell).ceil();
    final baseInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final paint = Paint()..style = PaintingStyle.fill;
    final safeLeft = (225.0 / size.width).clamp(0.46, 0.62);

    for (var r = 0; r < rows; r++) {
      final ny = (r + 0.5) / max(1, rows);
      final topFade = ((ny - 0.03) / 0.14).clamp(0.0, 1.0);
      final botFade = (1.0 - ((ny - 0.56) / 0.24).clamp(0.0, 1.0));
      final vFade = topFade * botFade;
      if (vFade <= 0.01) continue;

      for (var c = 0; c < cols; c++) {
        final nx = (c + 0.5) / max(1, cols);
        final leftFade = ((nx - safeLeft) / 0.16).clamp(0.0, 1.0);
        final rightFade = (1.0 - ((nx - 0.88) / 0.12).clamp(0.0, 1.0));
        final hFade = leftFade * rightFade;
        if (hFade <= 0.01) continue;

        final spineX = 0.84 + 0.04 * sin((ny - 0.30) * 7.0) - (ny - 0.30) * 0.16;
        final dx = (nx - spineX) / 0.15;
        final dy = (ny - 0.30) / 0.24;
        final v = (exp(-(dx * dx + dy * dy) * 1.45) * vFade * hFade).clamp(0.0, 1.0);
        if (v < 0.04) continue;

        final norm = ((v - 0.04) / 0.65).clamp(0.0, 1.0);
        final side = cell * (0.20 + 0.56 * pow(norm, 0.82));
        final alpha = (((v - 0.03) / 0.22).clamp(0.0, 1.0) * (isDark ? 0.30 : 0.24))
            .clamp(0.0, 1.0);
        paint.color = baseInk.withValues(alpha: alpha);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset((c + 0.5) * cell, (r + 0.5) * cell),
              width: side,
              height: side,
            ),
            Radius.circular(side * 0.34),
          ),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _TogetherMonoDotMatrixPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

/// Spatial redesigned «Слушать вместе» lobby card shared by Mobile sheet,
/// Desktop standalone page, and Desktop modal dialog.
class TogetherLobbyHero extends StatefulWidget {
  const TogetherLobbyHero({
    super.key,
    required this.busy,
    required this.onCreate,
    this.onJoinCode,
    this.inDialog = false,
    this.onClose,
  });

  final bool busy;
  final VoidCallback onCreate;
  final ValueChanged<String>? onJoinCode;
  final bool inDialog;
  final VoidCallback? onClose;

  @override
  State<TogetherLobbyHero> createState() => _TogetherLobbyHeroState();
}

class _TogetherLobbyHeroState extends State<TogetherLobbyHero> {
  final TextEditingController _codeCtrl = TextEditingController();

  @override
  void dispose() {
    _codeCtrl.dispose();
    super.dispose();
  }

  void _submitCode() {
    final code = _codeCtrl.text.trim().replaceFirst(RegExp(r'^#+'), '').toUpperCase();
    if (code.isEmpty || widget.busy) return;
    widget.onJoinCode?.call(code);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final modalBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.52 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final subtleBg = ink.withValues(alpha: isDark ? 0.055 : 0.05);
    final inputBg = ink.withValues(alpha: isDark ? 0.045 : 0.04);
    final priBg = ink;
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);

    final content = Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: ColoredBox(
              color: modalBg,
              child: CustomPaint(
                painter: _TogetherMonoDotMatrixPainter(isDark: isDark),
              ),
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            widget.inDialog ? 26 : 22,
            widget.inDialog ? 22 : 20,
            widget.inDialog ? 26 : 22,
            widget.inDialog ? 24 : 22,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.onClose != null)
                Align(
                  alignment: Alignment.topRight,
                  child: Material(
                    color: subtleBg,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: widget.onClose,
                      child: SizedBox(
                        width: 30,
                        height: 30,
                        child: Icon(Icons.close_rounded, size: 15, color: ink2),
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: EdgeInsets.only(
                  top: widget.onClose != null ? 16 : 6,
                  bottom: 24,
                ),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 230),
                        child: Text(
                          tr('Слушать вместе'),
                          style: TextStyle(
                            fontSize: 30,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.85,
                            height: 1.06,
                            color: ink,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        tr('Общий эфир с друзьями'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: ink2,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 22),
                      // Compact sleek white pill CTA matching Home «Включить волну»
                      Container(
                        decoration: BoxDecoration(
                          color: priBg,
                          borderRadius: BorderRadius.circular(999),
                          boxShadow: [
                            BoxShadow(
                              color: ink.withValues(alpha: isDark ? 0.10 : 0.12),
                              blurRadius: 12,
                            ),
                          ],
                        ),
                        child: Material(
                          color: Colors.transparent,
                          borderRadius: BorderRadius.circular(999),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: widget.busy ? null : widget.onCreate,
                            borderRadius: BorderRadius.circular(999),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 11,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (widget.busy)
                                    SizedBox.square(
                                      dimension: 15,
                                      child: PolyLiquidLoader(
                                        strokeWidth: 2.0,
                                        color: priFg,
                                      ),
                                    )
                                  else
                                    Icon(
                                      Icons.sensors_rounded,
                                      size: 16,
                                      color: priFg,
                                    ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      tr('Создать комнату'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: -0.1,
                                        color: priFg,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              tr('Синхронно'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.2, color: ink3),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            child: Text('·', style: TextStyle(fontSize: 11.2, color: ink3)),
                          ),
                          Flexible(
                            child: Text(
                              tr('Очередь'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.2, color: ink3),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            child: Text('·', style: TextStyle(fontSize: 11.2, color: ink3)),
                          ),
                          Flexible(
                            child: Text(
                              tr('Живой чат'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.2, color: ink3),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              if (widget.onJoinCode != null) ...[
                Divider(height: 1, thickness: 1, color: hairline),
                const SizedBox(height: 16),
                Text(
                  tr('Или подключиться по коду'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: ink3,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 15),
                        decoration: BoxDecoration(
                          color: inputBg,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: hairline, width: 1),
                        ),
                        child: Row(
                          children: [
                            Text(
                              '#',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: ink3,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: TextField(
                                controller: _codeCtrl,
                                enabled: !widget.busy,
                                textCapitalization: TextCapitalization.characters,
                                textInputAction: TextInputAction.go,
                                onSubmitted: (_) => _submitCode(),
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: ink,
                                ),
                                decoration: InputDecoration(
                                  hintText: tr('Введите код комнаты'),
                                  hintStyle: TextStyle(
                                    fontSize: 12.6,
                                    color: ink3,
                                  ),
                                  isDense: true,
                                  border: InputBorder.none,
                                  contentPadding: EdgeInsets.zero,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Material(
                      color: subtleBg,
                      borderRadius: BorderRadius.circular(999),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: widget.busy ? null : _submitCode,
                        borderRadius: BorderRadius.circular(999),
                        hoverColor: ink.withValues(alpha: 0.10),
                        child: SizedBox(
                          height: 40,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 18),
                            child: Center(
                              child: Text(
                                tr('Войти'),
                                style: TextStyle(
                                  fontSize: 12.8,
                                  fontWeight: FontWeight.w600,
                                  color: ink.withValues(alpha: 0.88),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );

    if (widget.inDialog) {
      return content;
    }

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: modalBg,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: hairline, width: 1),
      ),
      child: content,
    );
  }
}
