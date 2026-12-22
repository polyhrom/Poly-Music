// Order and custom appearance of tiles in Медиатека → Плейлисты:
// drag to move, pin to keep a tile in its place, customize «Любимое» icon/palette/photo,
// and set custom gallery covers on playlists. Synced across phone & web via `tiles_layout`.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'src/rust/api/library.dart';

/// Tile id of «Любимое» (playlists have their own ids).
const favTileId = '__fav__';

/// Settings key holding the JSON synced as `tiles_layout` on `/api/sync`.
const tilesLayoutSyncKey = 'tiles_layout_v1';

class TileOrder {
  TileOrder._();
  static final instance = TileOrder._();

  static const validViews = <String>['grid', 'list'];

  static const validFavIcons = <String>[
    'favorite',
    'local_fire_department',
    'star',
    'auto_awesome',
    'bolt',
    'headphones',
    'album',
    'diamond',
  ];

  static const validFavStyles = <String>[
    'accent',
    'violet',
    'indigo',
    'ocean',
    'teal',
    'emerald',
    'lime',
    'amber',
    'sunset',
    'crimson',
    'rose',
    'obsidian',
  ];

  static final RegExp _hexStyleRe = RegExp(r'^#[0-9a-fA-F]{6}$');
  static const Set<String> _knownSyncKeys = {'order', 'pinned', 'fav', 'covers', 'view'};

  static bool isValidFavStyle(String? s) =>
      s != null && (validFavStyles.contains(s) || _hexStyleRe.hasMatch(s));

  static String normalizeFavStyle(String? s) {
    if (s == null) return 'accent';
    if (validFavStyles.contains(s)) return s;
    if (_hexStyleRe.hasMatch(s)) return s.toLowerCase();
    return 'accent';
  }

  List<String> order = [];
  Set<String> pinned = {};
  Map<String, int> counts = {};
  String favIcon = 'favorite';
  String favStyle = 'accent';
  String? favCover;
  Map<String, String> covers = {};
  String view = 'grid';
  Map<String, dynamic> _extraSyncFields = {};
  bool _loaded = false;

  bool get isListView => view == 'list';

  /// Hook wired by `sync.dart` so local edits push in the background.
  void Function()? onSyncRequested;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      order = List<String>.from(jsonDecode(await getSetting(key: 'tiles_order') ?? '[]') as List);
      pinned = Set<String>.from(jsonDecode(await getSetting(key: 'tiles_pinned') ?? '[]') as List);
      counts = Map<String, int>.from(jsonDecode(await getSetting(key: 'tiles_counts') ?? '{}') as Map);
    } catch (_) {}
    try {
      final rawFav = await getSetting(key: 'tiles_fav');
      if (rawFav != null && rawFav.isNotEmpty) {
        final m = jsonDecode(rawFav) as Map<String, dynamic>;
        final ic = m['icon'] as String?;
        final st = m['style'] as String?;
        final cv = m['cover'] as String?;
        if (ic != null && validFavIcons.contains(ic)) favIcon = ic;
        if (isValidFavStyle(st)) favStyle = normalizeFavStyle(st);
        favCover = (cv != null && cv.isNotEmpty) ? cv : null;
      }
    } catch (_) {}
    try {
      final rawCovers = await getSetting(key: 'tiles_covers');
      if (rawCovers != null && rawCovers.isNotEmpty) {
        final m = jsonDecode(rawCovers) as Map<String, dynamic>;
        covers = {
          for (final e in m.entries)
            if (e.value is String && (e.value as String).isNotEmpty) e.key: e.value as String,
        };
      }
    } catch (_) {}
    String? rawView;
    try {
      rawView = await getSetting(key: 'tiles_view');
      if (rawView == 'list' || rawView == 'grid') {
        view = rawView!;
      }
    } catch (_) {}
    try {
      final existingSync = await getSetting(key: tilesLayoutSyncKey);
      if (existingSync != null && existingSync.isNotEmpty) {
        final o = jsonDecode(existingSync) as Map<String, dynamic>;
        _extraSyncFields = {
          for (final e in o.entries)
            if (!_knownSyncKeys.contains(e.key)) e.key: e.value,
        };
        if ((rawView == null || rawView.isEmpty) && (o['view'] == 'list' || o['view'] == 'grid')) {
          view = o['view'] as String;
        }
      } else {
        if (pinned.isNotEmpty ||
            favCover != null ||
            covers.isNotEmpty ||
            favIcon != 'favorite' ||
            favStyle != 'accent' ||
            view != 'grid') {
          await setSetting(key: tilesLayoutSyncKey, value: exportSyncJson());
        }
      }
    } catch (_) {}
  }

  static bool _isRemoteUrl(String? u) =>
      u != null && (u.startsWith('https://') || u.startsWith('http://') || u.startsWith('/avatars/'));

  String exportSyncJson() {
    return jsonEncode({
      ..._extraSyncFields,
      'order': order,
      'pinned': pinned.toList(),
      'fav': {
        'icon': validFavIcons.contains(favIcon) ? favIcon : 'favorite',
        'style': normalizeFavStyle(favStyle),
        'cover': _isRemoteUrl(favCover) ? favCover : '',
      },
      'covers': {
        for (final e in covers.entries)
          if (_isRemoteUrl(e.value)) e.key: e.value,
      },
      'view': view == 'list' ? 'list' : 'grid',
    });
  }

  Future<void> importSyncJson(String raw) async {
    await load();
    if (raw.isEmpty) return;
    try {
      final o = jsonDecode(raw) as Map<String, dynamic>;
      _extraSyncFields = {
        for (final e in o.entries)
          if (!_knownSyncKeys.contains(e.key)) e.key: e.value,
      };
      if (o['order'] is List) {
        order = [for (final x in o['order'] as List) if (x is String && x.length < 64) x];
      }
      if (o['pinned'] is List) {
        pinned = {for (final x in o['pinned'] as List) if (x is String && x.length < 64) x};
      }
      if (o['fav'] is Map) {
        final fv = o['fav'] as Map;
        final ic = fv['icon'];
        final st = fv['style'];
        final cv = fv['cover'];
        favIcon = (ic is String && validFavIcons.contains(ic)) ? ic : 'favorite';
        favStyle = (st is String && isValidFavStyle(st)) ? normalizeFavStyle(st) : 'accent';
        if (cv is String && _isRemoteUrl(cv)) {
          favCover = cv;
        } else if (cv is String && cv.isEmpty && (favCover == null || _isRemoteUrl(favCover))) {
          favCover = null;
        }
      }
      if (o['covers'] is Map) {
        final nextCovers = <String, String>{
          // Keep any local-only file:// covers on this phone while replacing remote covers.
          for (final e in covers.entries)
            if (!_isRemoteUrl(e.value)) e.key: e.value,
        };
        for (final e in (o['covers'] as Map).entries) {
          if (e.key is String && e.value is String && _isRemoteUrl(e.value as String)) {
            nextCovers[e.key as String] = e.value as String;
          }
        }
        covers = nextCovers;
      }
      if (o['view'] == 'list' || o['view'] == 'grid') {
        view = o['view'] as String;
      }
      await _persistLocalOnly();
    } catch (_) {}
  }

  Future<void> _persistLocalOnly() async {
    await setSetting(key: 'tiles_order', value: jsonEncode(order));
    await setSetting(key: 'tiles_pinned', value: jsonEncode(pinned.toList()));
    await setSetting(key: 'tiles_counts', value: jsonEncode(counts));
    await setSetting(
      key: 'tiles_fav',
      value: jsonEncode({'icon': favIcon, 'style': favStyle, 'cover': favCover ?? ''}),
    );
    await setSetting(key: 'tiles_covers', value: jsonEncode(covers));
    await setSetting(key: 'tiles_view', value: view);
  }

  Future<void> save({bool sync = true}) async {
    await _persistLocalOnly();
    await setSetting(key: tilesLayoutSyncKey, value: exportSyncJson());
    if (sync) onSyncRequested?.call();
  }

  /// [now]: tile id → track count, in the engine's order. Returns the tile order to show.
  List<String> arrange(Map<String, int> now) {
    var orderOrPinChanged = false;
    var countsChanged = false;
    final next = order.where(now.containsKey).toList();
    if (next.length != order.length) orderOrPinChanged = true;
    final known = next.toSet();
    // New tiles, and unpinned ones that just got tracks, go to the front of the unpinned.
    final bump = <String>[
      for (final id in now.keys)
        if (!known.contains(id) || (!pinned.contains(id) && now[id]! > (counts[id] ?? now[id]!))) id,
    ];
    if (bump.isNotEmpty) {
      orderOrPinChanged = true;
      next.removeWhere(bump.contains);
      // Pinned tiles keep their indices, the unpinned fill the free slots in order.
      final pinnedAt = <int, String>{for (var i = 0; i < next.length; i++) if (pinned.contains(next[i])) i: next[i]};
      final loose = [...bump, ...next.where((id) => !pinned.contains(id))];
      final total = next.length + bump.length;
      next
        ..clear()
        ..addAll([for (var i = 0, j = 0; i < total; i++) pinnedAt[i] ?? loose[j++]]);
    }
    if (!_sameCounts(now)) countsChanged = true;
    counts = Map.of(now);
    order = next;
    final beforePinLen = pinned.length;
    pinned.removeWhere((id) => !now.containsKey(id));
    if (pinned.length != beforePinLen) orderOrPinChanged = true;
    if (orderOrPinChanged) {
      unawaited(_persistLocalOnly());
    } else if (countsChanged) {
      unawaited(setSetting(key: 'tiles_counts', value: jsonEncode(counts)));
    }
    return order;
  }

  bool _sameCounts(Map<String, int> now) =>
      now.length == counts.length && now.entries.every((e) => counts[e.key] == e.value);

  /// Drag: put [id] where [target] is.
  void move(String id, String target) {
    final from = order.indexOf(id), to = order.indexOf(target);
    if (from < 0 || to < 0 || from == to) return;
    order
      ..removeAt(from)
      ..insert(to, id);
  }

  bool isPinned(String id) => pinned.contains(id);

  Future<void> togglePin(String id) async {
    await load();
    if (!pinned.remove(id)) pinned.add(id);
    await save();
  }

  String? playlistCover(String id) {
    final u = covers[id];
    return (u != null && u.isNotEmpty) ? u : null;
  }

  Future<void> setPlaylistCover(String id, String? url) async {
    await load();
    if (url == null || url.isEmpty) {
      covers.remove(id);
    } else {
      covers[id] = url;
    }
    await save();
  }

  Future<void> setFavVisual({String? icon, String? style, String? cover, bool clearCover = false}) async {
    await load();
    if (icon != null && validFavIcons.contains(icon)) favIcon = icon;
    if (style != null && isValidFavStyle(style)) favStyle = normalizeFavStyle(style);
    if (clearCover) {
      favCover = null;
    } else if (cover != null) {
      favCover = cover.isEmpty ? null : cover;
    }
    await save();
  }

  Future<void> resetFavVisual() async {
    await load();
    favIcon = 'favorite';
    favStyle = 'accent';
    favCover = null;
    await save();
  }

  Future<void> removeTile(String id) async {
    await load();
    order.remove(id);
    pinned.remove(id);
    counts.remove(id);
    covers.remove(id);
    await save();
  }

  Future<void> setView(String next) async {
    await load();
    final norm = next == 'list' ? 'list' : 'grid';
    if (view == norm) return;
    view = norm;
    await save();
  }

  Future<void> toggleView() async {
    await load();
    await setView(isListView ? 'grid' : 'list');
  }

  /// Clears all account-scoped tile order, pins, covers, and sync cache both in
  /// memory and in local storage (called on sign-out / account switch).
  Future<void> resetAccountData() async {
    resetForTest();
    for (final k in const [
      'tiles_order',
      'tiles_pinned',
      'tiles_counts',
      'tiles_fav',
      'tiles_covers',
      'tiles_view',
      tilesLayoutSyncKey,
    ]) {
      try {
        await setSetting(key: k, value: '');
      } catch (_) {}
    }
  }

  @visibleForTesting
  void resetForTest() {
    order = [];
    pinned = {};
    counts = {};
    favIcon = 'favorite';
    favStyle = 'accent';
    favCover = null;
    covers = {};
    view = 'grid';
    _extraSyncFields = {};
    _loaded = false;
  }
}
