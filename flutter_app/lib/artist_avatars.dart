// Pictures for artist names across Player, Stats, and Week pages:
// 1. Checks followed artists first (ignoring default placeholder silhouettes).
// 2. Checks persisted cache (`artist_avatars_v1`, auto-healing stale null/placeholder entries).
// 3. Looks up the track's own source (with optional `seedId`) first, then falls back
//    across YouTube / SoundCloud / Spotify so YouTube/Spotify artists never get stuck
//    with SoundCloud's generic `default_avatar_large.png` grey silhouette.
// 4. Notifies listeners via [artistAvatarVersion] whenever a real photo is cached
//    (including from ArtistPage) so the player thumbnail updates immediately.
import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueNotifier;

import 'search_source_preset.dart'
    show loadArtistWithServerFallback, normalizeArtistSource;
import 'src/rust/api/library.dart' show followed, getSetting, setSetting;

const _key = 'artist_avatars_v1';
Map<String, dynamic>? _saved;
final Map<String, String> _memAvatars = <String, String>{};
final Set<String> _sessionMisses = <String>{};

/// Incremented whenever any real artist avatar is discovered or remembered.
final ValueNotifier<int> artistAvatarVersion = ValueNotifier<int>(0);

String _normKey(String name) => name.trim().toLowerCase();

/// Returns true for empty URLs or known provider generic silhouette placeholders
/// (e.g. SoundCloud `default_avatar_large.png`, Deezer empty hash, etc.).
bool isPlaceholderArtistAvatarUrl(String? raw) {
  if (raw == null) return true;
  final s = raw.trim();
  if (s.isEmpty) return true;
  final low = s.toLowerCase();
  return low.contains('default_avatar') ||
      low.contains('default_badge') ||
      low.contains('/images/default_') ||
      low.contains('default-user') ||
      low.contains('yt_default_avatar') ||
      low.contains('/images/artist//') ||
      low.contains('d41d8cd98f00b204e9800998ecf8427e') ||
      low.contains('blank.gif') ||
      low.contains('no_avatar') ||
      low.contains('no-avatar');
}

String? _validUrl(String? raw) {
  if (isPlaceholderArtistAvatarUrl(raw)) return null;
  return raw!.trim();
}

void clearArtistAvatarsCache() {
  _saved = null;
  _memAvatars.clear();
  _sessionMisses.clear();
}

/// Synchronously returns an already-known non-placeholder artist avatar if cached in memory.
String? peekCachedArtistAvatar(String name) {
  final k = _normKey(name);
  if (k.isEmpty) return null;
  final mem = _validUrl(_memAvatars[k]);
  if (mem != null) return mem;
  final saved = _saved;
  if (saved != null) {
    final direct = _validUrl(saved[name] as String?) ?? _validUrl(saved[k] as String?);
    if (direct != null) {
      _memAvatars[k] = direct;
      return direct;
    }
  }
  return null;
}

/// Persists a real (non-placeholder) artist avatar discovered by ArtistPage or lookup
/// and notifies open UI listeners (e.g. fullscreen player thumbnail) immediately.
Future<void> rememberArtistAvatar(String name, String? url) async {
  final k = _normKey(name);
  final clean = _validUrl(url);
  if (k.isEmpty || clean == null) return;
  final changed = _memAvatars[k] != clean;
  _memAvatars[k] = clean;
  _sessionMisses.remove(k);
  try {
    _saved ??=
        jsonDecode(await getSetting(key: _key) ?? '{}') as Map<String, dynamic>;
  } catch (_) {
    _saved = {};
  }
  if (_saved![k] != clean || _saved![name] != clean) {
    _saved![k] = clean;
    _saved![name] = clean;
    try {
      await setSetting(key: _key, value: jsonEncode(_saved));
    } catch (_) {}
  }
  if (changed) {
    artistAvatarVersion.value++;
  }
}

Future<String?> lookupArtistAvatar(
  String name, {
  String? source,
  String? seedId,
}) async {
  final trimmed = name.trim();
  final k = _normKey(trimmed);
  if (k.isEmpty) return null;

  final mem = _validUrl(_memAvatars[k]);
  if (mem != null) return mem;

  String? followedSource;
  try {
    for (final f in await followed()) {
      if (_normKey(f.name) == k) {
        final fav = _validUrl(f.avatar);
        if (fav != null) {
          _memAvatars[k] = fav;
          return fav;
        }
        followedSource ??= f.source;
      }
    }
  } catch (_) {}

  try {
    _saved ??=
        jsonDecode(await getSetting(key: _key) ?? '{}') as Map<String, dynamic>;
  } catch (_) {
    _saved = {};
  }

  final cached =
      _validUrl(_saved![k] as String?) ?? _validUrl(_saved![trimmed] as String?);
  if (cached != null) {
    _memAvatars[k] = cached;
    return cached;
  }

  // Build ordered source chain: prefer the track's own source (with seedId),
  // then fall back across other providers if the primary returns null/placeholder.
  final primary = normalizeArtistSource(
    source ?? followedSource,
    fallback: 'youtube',
  );
  final missKey = '$k|$primary|${seedId ?? ''}';
  if (_sessionMisses.contains(missKey)) return null;

  final sources = <String>[
    primary,
    if (primary != 'youtube') 'youtube',
    if (primary != 'soundcloud') 'soundcloud',
    if (primary != 'spotify') 'spotify',
  ];

  for (var i = 0; i < sources.length; i++) {
    final src = sources[i];
    try {
      final a = await loadArtistWithServerFallback(
        source: src,
        name: trimmed,
        seedId: i == 0 ? seedId : null,
      ).timeout(const Duration(seconds: 12));
      final found = _validUrl(a.avatar);
      if (found != null) {
        await rememberArtistAvatar(trimmed, found);
        return found;
      }
    } catch (_) {
      // Try next source on transient failure.
    }
  }

  // Only suppress retries in memory for this session; never poison disk cache with null/placeholder.
  _sessionMisses.add(missKey);
  return null;
}
