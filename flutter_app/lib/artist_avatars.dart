// Pictures for artist names in the stats tiles: a followed artist's saved avatar,
// else their matching provider profile (preserving Spotify/YouTube/SoundCloud),
// looked up once and remembered (also «none»).
import 'dart:convert';

import 'search_source_preset.dart' show loadArtistWithServerFallback, normalizeArtistSource;
import 'src/rust/api/library.dart' show followed, getSetting, setSetting;

const _key = 'artist_avatars_v1';
Map<String, dynamic>? _saved;

void clearArtistAvatarsCache() {
  _saved = null;
}

Future<String?> lookupArtistAvatar(String name, {String? source}) async {
  String? followedSource;
  try {
    final needle = name.toLowerCase();
    for (final f in await followed()) {
      if (f.name.toLowerCase() == needle) {
        if (f.avatar != null && f.avatar!.isNotEmpty) return f.avatar;
        followedSource ??= f.source;
      }
    }
  } catch (_) {}
  try {
    _saved ??= jsonDecode(await getSetting(key: _key) ?? '{}') as Map<String, dynamic>;
  } catch (_) {
    _saved = {};
  }
  if (_saved!.containsKey(name)) return _saved![name] as String?;
  final effectiveSource = normalizeArtistSource(
    source ?? followedSource,
    fallback: 'soundcloud',
  );
  // A network failure isn't remembered, so it's tried again next launch.
  final a = await loadArtistWithServerFallback(
    source: effectiveSource,
    name: name,
  ).timeout(const Duration(seconds: 15));
  _saved![name] = a.avatar;
  await setSetting(key: _key, value: jsonEncode(_saved));
  return a.avatar;
}
