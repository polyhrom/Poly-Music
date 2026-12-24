// The active library already persists every edit in SQLite. Park the guest's
// documents only while an account needs the same tables.
import 'dart:convert';

import 'src/rust/api/core.dart' show Track;
import 'src/rust/api/library.dart';
import 'tile_order.dart' show tilesLayoutSyncKey;

const _guestKey = 'guest_library_v1';
const _active = 'active';
const _playlistsKey = 'flutter_playlists_v1';
const _layoutKeys = [
  'fav_order_v1',
  'tiles_order',
  'tiles_pinned',
  'tiles_counts',
  'tiles_fav',
  'tiles_covers',
  'tiles_view',
  tilesLayoutSyncKey,
];

Future<bool> guestLibraryActive() async =>
    await getSetting(key: _guestKey) == _active;

// The imported collection belongs to the device and can change during login.
// Keep its current record when switching libraries in either direction.
bool _imported(String line) => line.startsWith('imported\x1e');

Future<void> parkGuestLibrary() async {
  final tracks = await favorites();
  final raw = await getSetting(key: _playlistsKey) ?? '';
  // Cloud export deliberately strips local files. Keep them here, omitting
  // temporary playback URLs which the native core regenerates on read.
  final snapshot = {
    'favorites': [
      for (final t in tracks)
        [t.source, t.id, t.title, t.artist, t.artwork, t.durationSec],
    ],
    'playlists': raw.split('\n').where((s) => !_imported(s)).join('\n'),
    'layout': {for (final k in _layoutKeys) k: await getSetting(key: k) ?? ''},
  };
  await setSetting(key: _guestKey, value: jsonEncode(snapshot));
}

Future<bool> hasParkedGuestLibrary() async {
  final raw = await getSetting(key: _guestKey);
  return raw != null && raw.isNotEmpty && raw != _active;
}

Future<void> activateGuestLibrary() async {
  final raw = await getSetting(key: _guestKey);
  if (raw == _active) return;
  if (raw != null && raw.isNotEmpty) {
    final data = jsonDecode(raw) as Map<String, dynamic>;
    final imported = (await getSetting(key: _playlistsKey) ?? '')
        .split('\n')
        .where(_imported);
    await setSetting(
      key: _playlistsKey,
      value: [
        data['playlists'] as String,
        ...imported,
      ].where((s) => s.isNotEmpty).join('\n'),
    );
    await likeTracks(
      tracks: [
        for (final t in data['favorites'] as List)
          Track(
            source: t[0],
            id: t[1],
            title: t[2],
            artist: t[3],
            artwork: t[4],
            durationSec: (t[5] as num).toDouble(),
            url: '',
          ),
      ],
    );
    for (final key in _layoutKeys) {
      await setSetting(key: key, value: data['layout'][key] ?? '');
    }
  }
  await setSetting(key: _guestKey, value: _active);
}
