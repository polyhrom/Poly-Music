// Pictures for artist names in the stats tiles: a followed artist's saved avatar,
// else their SoundCloud profile, looked up once and remembered (also «none»).
import 'dart:convert';

import 'src/rust/api/core.dart' show artist;
import 'src/rust/api/library.dart' show followed, getSetting, setSetting;

const _key = 'artist_avatars_v1';
Map<String, dynamic>? _saved;

Future<String?> lookupArtistAvatar(String name) async {
  try {
    for (final f in await followed()) {
      if (f.name.toLowerCase() == name.toLowerCase() && f.avatar != null) return f.avatar;
    }
  } catch (_) {}
  try {
    _saved ??= jsonDecode(await getSetting(key: _key) ?? '{}') as Map<String, dynamic>;
  } catch (_) {
    _saved = {};
  }
  if (_saved!.containsKey(name)) return _saved![name] as String?;
  // A network failure isn't remembered, so it's tried again next launch.
  final a = await artist(source: 'soundcloud', name: name).timeout(const Duration(seconds: 15));
  _saved![name] = a.avatar;
  await setSetting(key: _key, value: jsonEncode(_saved));
  return a.avatar;
}
