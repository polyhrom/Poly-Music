// Web / PWA implementation of [RustLibApi] (activated via `RustLib.initMock` on `kIsWeb`).
//
// In a browser, `poly_core` cannot open a local `127.0.0.1` TCP proxy, run native
// SQLite, or send cross-origin requests with custom `User-Agent` headers to
// YouTube / SoundCloud / Bandcamp. Instead, this implementation talks to
// `/api/music/*` on `music.polyhrome.online` and keeps the local library state
// (favorites, playlists, stats, history, settings) in browser storage using the
// exact same wire formats as `poly_core` so `sync.dart` works unchanged.
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import 'api.dart';
import 'art.dart' show sanitizeRemoteArtUrl;
import 'i18n.dart' show tr;
import 'lyric_hit.dart' show LyricsData, alignLyrics;
import 'src/rust/api/core.dart';
import 'src/rust/api/import.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/win_audio.dart';
import 'src/rust/frb_generated.dart';

class WebRustCore extends RustLibApi {
  static const _store = FlutterSecureStorage();
  static const _prefix = 'poly_web_setting_';
  static const _favKey = 'favorites_v1';
  static const _favOrderKey = 'fav_order_v1';
  static const _playlistsKey = 'flutter_playlists_v1';
  static const _statsKey = 'flutter_listens_v1';
  static const _historyKey = 'flutter_search_history_v1';
  static const _nopeKey = 'flutter_not_interested_v1';
  static const _followedKey = 'followed_artists_v1';
  static const _bannerKey = 'profile_banner_v1';

  final Map<String, String> _mem = {};
  final Map<String, (String, String)> _knownTrackIds = {};

  static String _metaKey(String title, String artist) =>
      '${artist.trim().toLowerCase()}|${title.trim().toLowerCase()}';

  void _rememberTrackMeta(String source, String id, String title, String artist) {
    if (source.isEmpty || id.isEmpty || title.isEmpty) return;
    if (_knownTrackIds.length >= 256) {
      _knownTrackIds.remove(_knownTrackIds.keys.first);
    }
    _knownTrackIds[_metaKey(title, artist)] = (source, id);
  }

  Future<String?> _get(String key) async {
    if (_mem.containsKey(key)) return _mem[key];
    try {
      final v = await _store.read(key: '$_prefix$key');
      if (v != null) _mem[key] = v;
      return v;
    } catch (_) {
      return _mem[key];
    }
  }

  Future<void> _set(String key, String value) async {
    _mem[key] = value;
    try {
      await _store.write(key: '$_prefix$key', value: value);
    } catch (_) {}
  }

  String _streamUrl(String source, String id, String title, String artist, double durationSec) {
    final ticket = Api.instance.streamTicket ?? '';
    return Uri.parse('$apiBase/api/music/stream').replace(queryParameters: {
      'source': source,
      'id': id,
      if (ticket.isNotEmpty) 't': ticket,
      if (title.isNotEmpty) 'title': title,
      if (artist.isNotEmpty) 'artist': artist,
      if (durationSec > 0) 'dur': durationSec.toString(),
    }).toString();
  }

  Track _trackFromJson(Map<String, dynamic> j) {
    final source = (j['source'] as String?) ?? 'soundcloud';
    final id = (j['id'] as String?) ?? '';
    final title = (j['title'] as String?) ?? '';
    final artist = (j['artist'] as String?) ?? '';
    final artwork = j['artwork'] as String?;
    final dur = (j['duration_sec'] as num?)?.toDouble() ?? 0.0;
    _rememberTrackMeta(source, id, title, artist);
    return Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: dur,
      url: _streamUrl(source, id, title, artist, dur),
    );
  }

  String _encTrack(Track t) => [
        t.source,
        t.id,
        t.title,
        t.artist,
        t.artwork ?? '',
        t.durationSec.toString(),
      ].map((f) => f.replaceAll(RegExp(r'[\x1f\x1e\r\n]'), ' ')).join('\x1f');

  Track? _decTrack(String s) {
    final f = s.split('\x1f');
    if (f.length < 6) return null;
    final dur = double.tryParse(f[5]) ?? 0.0;
    _rememberTrackMeta(f[0], f[1], f[2], f[3]);
    return Track(
      source: f[0],
      id: f[1],
      title: f[2],
      artist: f[3],
      artwork: f[4].isEmpty ? null : f[4],
      durationSec: dur > 0 ? dur : 0.0,
      url: _streamUrl(f[0], f[1], f[2], f[3], dur > 0 ? dur : 0.0),
    );
  }

  Future<Map<String, dynamic>> _apiGet(String path, [Map<String, String>? params]) async {
    final uri = Uri.parse('$apiBase$path').replace(queryParameters: params);
    final res = await http
        .get(uri, headers: Api.instance.authHeaders)
        .timeout(const Duration(seconds: 20));
    if (res.statusCode >= 400) {
      throw Exception('HTTP ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  List<PlaylistInfo> _parsePlaylists(String raw) {
    final out = <PlaylistInfo>[];
    for (final line in raw.split('\n')) {
      if (line.trim().isEmpty) continue;
      final parts = line.split('\x1e');
      if (parts.length < 2) continue;
      final tracks = <Track>[];
      for (final item in parts.skip(2)) {
        final t = _decTrack(item);
        if (t != null) tracks.add(t);
      }
      out.add(PlaylistInfo(id: parts[0], name: parts[1], tracks: tracks));
    }
    return out;
  }

  String _playlistsRaw(List<PlaylistInfo> list) => [
        for (final p in list)
          [
            p.id,
            p.name.replaceAll(RegExp(r'[\x1f\x1e\r\n]'), ' '),
            for (final t in p.tracks) _encTrack(t),
          ].join('\x1e')
      ].join('\n');

  // ── Lifecycle & Proxy

  @override
  Future<void> crateApiSimpleInitApp() async {}

  // No APK updates on the web.
  @override
  Future<void> crateApiUpdateApplyApkPatch({required String old, required String patch, required String out}) =>
      Future.error(UnsupportedError('APK patches are Android-only'));

  @override
  String crateApiSimpleGreet({required String name}) => 'Hello, $name!';

  @override
  Future<int> crateApiCoreStart() async => 0;

  @override
  Future<void> crateApiLibraryInitLibrary({required String dataDir}) async {}

  @override
  Future<void> crateApiCoreSetOfflineDir({required String dir}) async {}

  // ── Search, Wave, Related, Artist, Lyrics, Snippet

  @override
  Future<List<Track>> crateApiCoreSearch({required String query}) =>
      crateApiCoreSearchIn(query: query, source: 'all');

  @override
  Future<List<Track>> crateApiCoreSearchIn({
    required String query,
    required String source,
  }) async {
    await Api.instance.ensureStreamTicket();
    final r = await _apiGet('/api/music/search', {'q': query, 'source': source});
    final list = [
      for (final item in (r['tracks'] as List? ?? const []))
        _trackFromJson(item as Map<String, dynamic>),
    ];
    if (list.isEmpty) throw Exception('ничего не нашлось');
    return list;
  }

  @override
  Future<List<String>> crateApiCoreSuggest({required String prefix}) async {
    final r = await _apiGet('/api/music/suggest', {'q': prefix});
    return [for (final s in (r['suggestions'] as List? ?? const [])) '$s'];
  }

  @override
  Future<List<Track>> crateApiCoreTrending() async {
    await Api.instance.ensureStreamTicket();
    final r = await _apiGet('/api/music/trending');
    return [
      for (final item in (r['tracks'] as List? ?? const []))
        _trackFromJson(item as Map<String, dynamic>),
    ];
  }

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async {
    await Api.instance.ensureStreamTicket();
    final r = await _apiGet('/api/music/wave');
    return [
      for (final item in (r['tracks'] as List? ?? const []))
        _trackFromJson(item as Map<String, dynamic>),
    ];
  }

  @override
  Future<List<Track>> crateApiCoreRelated({
    required String source,
    required String id,
  }) async {
    await Api.instance.ensureStreamTicket();
    final r = await _apiGet('/api/music/related', {'source': source, 'id': id});
    return [
      for (final item in (r['tracks'] as List? ?? const []))
        _trackFromJson(item as Map<String, dynamic>),
    ];
  }

  @override
  Future<Artist> crateApiCoreArtist({
    required String source,
    required String name,
    String? seedId,
  }) async {
    await Api.instance.ensureStreamTicket();
    final r = await _apiGet('/api/music/artist', {
      'source': source,
      'name': name,
      'seed': ?seedId,
    });
    return Artist(
      name: (r['name'] as String?) ?? name,
      avatar: r['avatar'] as String?,
      followers: r['followers'] as String?,
      tracks: [
        for (final item in (r['tracks'] as List? ?? const []))
          _trackFromJson(item as Map<String, dynamic>),
      ],
    );
  }

  Future<LyricsData?> fetchWebLyrics({
    required String title,
    required String artist,
    required double durationSec,
    String source = '',
    String id = '',
    bool refresh = false,
    int alt = 0,
  }) async {
    final known = (source.isEmpty || id.isEmpty) ? _knownTrackIds[_metaKey(title, artist)] : null;
    final resolvedSource = source.isNotEmpty ? source : (known?.$1 ?? '');
    final resolvedId = id.isNotEmpty ? id : (known?.$2 ?? '');
    final durStr = durationSec > 0 ? '${durationSec.round()}' : null;
    final r = await _apiGet('/api/music/lyrics', {
      'title': title,
      'artist': artist,
      'source': resolvedSource,
      'id': resolvedId,
      'duration': ?durStr,
      'dur': ?durStr,
      if (refresh) 'refresh': '1',
      if (alt > 0) 'alt': '$alt',
    });
    final l = r['lyrics'];
    if (l is! Map<String, dynamic>) return null;
    final parsed = LyricsData.fromJson(l);
    if (parsed.isEmpty) return null;
    final aligned = alignLyrics(
      parsed,
      Track(
        source: resolvedSource,
        id: resolvedId,
        title: title,
        artist: artist,
        durationSec: durationSec,
        url: '',
      ),
    );
    return aligned.isEmpty ? null : aligned;
  }

  @override
  Future<SongLyrics?> crateApiLibraryLyrics({
    required String title,
    required String artist,
    required double durationSec,
  }) =>
      fetchWebLyrics(
        title: title,
        artist: artist,
        durationSec: durationSec,
      );

  @override
  Future<Snippet?> crateApiCoreSnippet({
    required String source,
    required String id,
    required double durationSec,
  }) async =>
      null;

  static bool _isValidExternalId(String id) {
    if (id.isEmpty || id.length > 512) return false;
    if (id.contains('..') ||
        id.contains('?') ||
        id.contains('#') ||
        id.contains(r'\') ||
        id.contains('@')) {
      return false;
    }
    for (final r in id.runes) {
      if (r <= 0x20 || r == 0x7F || (r >= 0x80 && r <= 0x9F)) return false;
    }
    if (id.startsWith('archive-flac:') || id.startsWith('archive:')) {
      final isFlac = id.startsWith('archive-flac:');
      final rest = id.substring(isFlac ? 13 : 8);
      final slash = rest.indexOf('/');
      if (slash <= 0 || slash >= rest.length - 1) return false;
      final ident = rest.substring(0, slash);
      final file = rest.substring(slash + 1);
      if (ident.length > 128 || !RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(ident)) {
        return false;
      }
      if (file.isEmpty || file.startsWith('/') || file.endsWith('/')) {
        return false;
      }
      final lastSeg = file.split('/').last.toLowerCase();
      return isFlac
          ? (lastSeg.endsWith('.flac') || lastSeg.endsWith('.wav'))
          : lastSeg.endsWith('.mp3');
    }
    if (id.startsWith('audius-flac:') || id.startsWith('audius:')) {
      final trackId = id.substring(id.indexOf(':') + 1);
      return trackId.isNotEmpty &&
          trackId.length <= 64 &&
          RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(trackId);
    }
    if (id.startsWith('hearthis-flac:') || id.startsWith('hearthis:')) {
      final rest = id.substring(id.indexOf(':') + 1);
      final slash = rest.indexOf('/');
      if (slash <= 0 || slash >= rest.length - 1) return false;
      final user = rest.substring(0, slash);
      final slug = rest.substring(slash + 1);
      if (slug.contains('/') || user.length > 128 || slug.length > 128) {
        return false;
      }
      return RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(user) &&
          RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(slug);
    }
    if (id.startsWith('piped:')) {
      final vid = id.substring(6);
      return vid.length >= 6 &&
          vid.length <= 20 &&
          RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(vid);
    }
    if (id.startsWith('bilibili:')) {
      final bvid = id.substring(9);
      return RegExp(r'^BV[A-Za-z0-9]{10}$').hasMatch(bvid);
    }
    return false;
  }

  static bool _isValidLinkTrackId(String source, String id) {
    if (id.isEmpty) return false;
    switch (source) {
      case 'youtube':
        return id.length >= 6 &&
            id.length <= 20 &&
            RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id);
      case 'soundcloud':
        if (id.length <= 20 && RegExp(r'^\d+$').hasMatch(id)) return true;
        final u = Uri.tryParse(id);
        if (u == null || u.scheme != 'https' || u.userInfo.isNotEmpty) {
          return false;
        }
        if (u.hasPort && u.port != 443) return false;
        final h = u.host.toLowerCase();
        return h == 'soundcloud.com' || h == 'm.soundcloud.com';
      case 'bandcamp':
        final u = Uri.tryParse(id);
        if (u == null || u.scheme != 'https' || u.userInfo.isNotEmpty) {
          return false;
        }
        if (u.hasPort && u.port != 443) return false;
        final h = u.host.toLowerCase();
        return h == 'bandcamp.com' || h.endsWith('.bandcamp.com');
      case 'spotify':
        return id.length == 22 && RegExp(r'^[A-Za-z0-9]{22}$').hasMatch(id);
      case 'external':
        return _isValidExternalId(id);
      default:
        return false;
    }
  }

  static String _clipMeta(String s) {
    final buf = StringBuffer();
    var count = 0;
    for (final r in s.runes) {
      if (r < 0x20 || r == 0x7F || (r >= 0x80 && r <= 0x9F)) continue;
      buf.writeCharCode(r);
      if (++count >= 200) break;
    }
    return buf.toString();
  }

  @override
  Future<Track> crateApiCoreTrackFromLink({
    required String source,
    required String id,
    required String title,
    required String artist,
    String? artwork,
  }) async {
    if (!_isValidLinkTrackId(source, id)) {
      throw ArgumentError('bad track link');
    }
    final safeArt = sanitizeRemoteArtUrl(artwork);
    final cleanTitle = _clipMeta(title);
    final cleanArtist = _clipMeta(artist);
    await Api.instance.ensureStreamTicket();
    return Track(
      source: source,
      id: id,
      title: cleanTitle,
      artist: cleanArtist,
      artwork: safeArt,
      durationSec: 0,
      url: _streamUrl(source, id, cleanTitle, cleanArtist, 0),
    );
  }

  // ── Favorites

  Future<List<Track>> _loadRawFavorites() async {
    await Api.instance.ensureStreamTicket();
    final raw = await _get(_favKey) ?? '';
    return [
      for (final line in raw.split('\n'))
        if (line.trim().isNotEmpty && _decTrack(line) != null) _decTrack(line)!,
    ];
  }

  Future<void> _saveRawFavorites(List<Track> list) =>
      _set(_favKey, [for (final t in list) _encTrack(t)].join('\n'));

  @override
  Future<List<Track>> crateApiLibraryFavorites() async {
    final list = await _loadRawFavorites();
    final order = await crateApiLibraryFavoritesOrder();
    final pos = {for (final (i, k) in order.indexed) k: i};
    list.sort((a, b) {
      final pa = pos['${a.source}:${a.id}'];
      final pb = pos['${b.source}:${b.id}'];
      if (pa == null && pb == null) return 0;
      if (pa == null) return -1;
      if (pb == null) return 1;
      return pa.compareTo(pb);
    });
    return list;
  }

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async {
    final list = await _loadRawFavorites();
    return list.any((t) => t.source == source && t.id == id);
  }

  @override
  Future<bool> crateApiLibraryToggleFavorite({required Track track}) async {
    final list = await _loadRawFavorites();
    final idx = list.indexWhere((t) => t.source == track.source && t.id == track.id);
    if (idx >= 0) {
      list.removeAt(idx);
      await _saveRawFavorites(list);
      return false;
    }
    list.insert(0, track);
    await _saveRawFavorites(list);
    return true;
  }

  @override
  Future<void> crateApiLibraryLikeTracks({required List<Track> tracks}) async {
    final list = await _loadRawFavorites();
    for (final t in tracks.reversed) {
      if (!list.any((x) => x.source == t.source && x.id == t.id)) {
        list.insert(0, t);
      }
    }
    await _saveRawFavorites(list);
  }

  @override
  Future<void> crateApiLibraryUnlikeTracks({required List<Track> tracks}) async {
    final list = await _loadRawFavorites();
    list.removeWhere((x) => tracks.any((t) => t.source == x.source && t.id == x.id));
    await _saveRawFavorites(list);
  }

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async {
    final raw = await _get(_favOrderKey) ?? '';
    return [for (final l in raw.split('\n')) if (l.isNotEmpty) l];
  }

  @override
  Future<void> crateApiLibrarySetFavoritesOrder({required List<String> order}) =>
      _set(_favOrderKey, order.join('\n'));

  @override
  Future<void> crateApiLibraryReorderFavorites({required List<Track> tracks}) =>
      crateApiLibrarySetFavoritesOrder(
        order: [for (final t in tracks) '${t.source}:${t.id}'],
      );

  // ── Playlists

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async {
    await Api.instance.ensureStreamTicket();
    return _parsePlaylists(await _get(_playlistsKey) ?? '');
  }

  Future<void> _savePlaylists(List<PlaylistInfo> list) =>
      _set(_playlistsKey, _playlistsRaw(list));

  @override
  Future<PlaylistInfo> crateApiLibraryCreatePlaylist({required String name}) async {
    final list = await crateApiLibraryPlaylists();
    final p = PlaylistInfo(
      id: 'p${DateTime.now().millisecondsSinceEpoch}',
      name: name.trim(),
      tracks: const [],
    );
    list.add(p);
    await _savePlaylists(list);
    return p;
  }

  @override
  Future<void> crateApiLibraryDeletePlaylist({required String id}) async {
    final list = await crateApiLibraryPlaylists();
    list.removeWhere((p) => p.id == id);
    await _savePlaylists(list);
  }

  @override
  Future<void> crateApiLibraryAddToPlaylist({
    required String id,
    required Track track,
  }) =>
      crateApiLibraryAddTracksToPlaylist(id: id, tracks: [track]);

  @override
  Future<void> crateApiLibraryAddTracksToPlaylist({
    required String id,
    required List<Track> tracks,
  }) async {
    final list = await crateApiLibraryPlaylists();
    final idx = list.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    final cur = List<Track>.of(list[idx].tracks);
    for (final t in tracks.reversed) {
      if (!cur.any((x) => x.source == t.source && x.id == t.id)) {
        cur.insert(0, t);
      }
    }
    list[idx] = PlaylistInfo(id: list[idx].id, name: list[idx].name, tracks: cur);
    await _savePlaylists(list);
  }

  @override
  Future<void> crateApiLibraryRemoveFromPlaylist({
    required String id,
    required String source,
    required String trackId,
  }) async {
    final list = await crateApiLibraryPlaylists();
    final idx = list.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    final cur = [
      for (final t in list[idx].tracks)
        if (!(t.source == source && t.id == trackId)) t,
    ];
    list[idx] = PlaylistInfo(id: list[idx].id, name: list[idx].name, tracks: cur);
    await _savePlaylists(list);
  }

  @override
  Future<void> crateApiLibraryReorderPlaylistTracks({
    required String id,
    required List<Track> tracks,
  }) async {
    final list = await crateApiLibraryPlaylists();
    final idx = list.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    list[idx] = PlaylistInfo(id: list[idx].id, name: list[idx].name, tracks: tracks);
    await _savePlaylists(list);
  }

  // ── Settings, Stats, History, Follows

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) => _get(key);

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) =>
      _set(key, value);

  @override
  Future<void> crateApiLibraryRecordListen({
    required String artist,
    required double seconds,
  }) async {
    final raw = await _get(_statsKey) ?? '';
    final lines = raw.split('\n');
    var plays = lines.isNotEmpty ? (int.tryParse(lines[0]) ?? 0) : 0;
    var secs = lines.length > 1 ? (double.tryParse(lines[1]) ?? 0.0) : 0.0;
    final artists = <String, int>{};
    for (final l in lines.skip(2)) {
      final tab = l.lastIndexOf('\t');
      if (tab > 0) {
        artists[l.substring(0, tab)] = int.tryParse(l.substring(tab + 1)) ?? 0;
      }
    }
    plays += 1;
    if (seconds > 0) secs += seconds;
    final clean = artist.trim().replaceAll(RegExp(r'[\t\r\n]'), ' ');
    if (clean.isNotEmpty) {
      artists[clean] = (artists[clean] ?? 0) + 1;
    }
    final buf = StringBuffer('$plays\n$secs');
    artists.forEach((a, n) => buf.write('\n$a\t$n'));
    await _set(_statsKey, buf.toString());
  }

  @override
  Future<Stats> crateApiLibraryStats() async {
    final raw = await _get(_statsKey) ?? '';
    final lines = raw.split('\n');
    final plays = lines.isNotEmpty ? (int.tryParse(lines[0]) ?? 0) : 0;
    final secs = lines.length > 1 ? (double.tryParse(lines[1]) ?? 0.0) : 0.0;
    String? top;
    var best = 0;
    for (final l in lines.skip(2)) {
      final tab = l.lastIndexOf('\t');
      if (tab > 0) {
        final n = int.tryParse(l.substring(tab + 1)) ?? 0;
        if (n > best) {
          best = n;
          top = l.substring(0, tab);
        }
      }
    }
    return Stats(plays: plays, hours: secs / 3600.0, topArtist: top);
  }

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({required int limit}) async {
    final raw = await _get(_statsKey) ?? '';
    final out = <(String, int)>[];
    for (final l in raw.split('\n').skip(2)) {
      final tab = l.lastIndexOf('\t');
      if (tab > 0) {
        out.add((l.substring(0, tab), int.tryParse(l.substring(tab + 1)) ?? 0));
      }
    }
    out.sort((a, b) => b.$2.compareTo(a.$2));
    return out.take(limit).toList();
  }

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async {
    final raw = await _get(_historyKey) ?? '';
    return [for (final l in raw.split('\n')) if (l.trim().isNotEmpty) l];
  }

  @override
  Future<void> crateApiLibraryRememberSearch({required String query}) async {
    final q = query.trim().replaceAll(RegExp(r'[\r\n]'), ' ');
    if (q.isEmpty) return;
    final h = await crateApiLibrarySearchHistory();
    h.removeWhere((x) => x.toLowerCase() == q.toLowerCase());
    h.insert(0, q);
    if (h.length > 15) h.removeRange(15, h.length);
    await _set(_historyKey, h.join('\n'));
  }

  @override
  Future<void> crateApiLibraryForgetSearch({required String query}) async {
    final h = await crateApiLibrarySearchHistory();
    h.removeWhere((x) => x == query);
    await _set(_historyKey, h.join('\n'));
  }

  @override
  Future<void> crateApiLibraryNotInterested({
    required String source,
    required String id,
  }) async {
    final raw = await _get(_nopeKey) ?? '';
    final set = {
      for (final l in raw.split('\n'))
        if (l.isNotEmpty) l,
      '$source:$id',
    };
    await _set(_nopeKey, set.join('\n'));
  }

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async {
    final raw = await _get(_followedKey) ?? '';
    final out = <FollowedArtist>[];
    for (final l in raw.split('\n')) {
      if (l.trim().isEmpty) continue;
      final parts = l.split('\x1f');
      if (parts.length >= 2) {
        out.add(FollowedArtist(
          source: parts[0],
          name: parts[1],
          avatar: parts.length > 2 && parts[2].isNotEmpty ? parts[2] : null,
        ));
      }
    }
    return out;
  }

  Future<void> _saveFollowed(List<FollowedArtist> list) async {
    String clean(String s) => s.replaceAll(RegExp(r'[\x1f\x1e\r\n]'), ' ');
    final lines = [
      for (final a in list)
        '${clean(a.source)}\x1f${clean(a.name)}\x1f${clean(a.avatar ?? '')}',
    ];
    await _set(_followedKey, lines.join('\n'));
  }

  @override
  Future<bool> crateApiLibraryFollowArtist({
    required String source,
    required String name,
    String? avatar,
  }) async {
    final list = await crateApiLibraryFollowed();
    if (!list.any((a) => a.source == source && a.name == name)) {
      list.add(FollowedArtist(source: source, name: name, avatar: avatar));
      await _saveFollowed(list);
    }
    return true;
  }

  @override
  Future<bool> crateApiLibraryUnfollowArtist({
    required String source,
    required String name,
  }) async {
    final list = await crateApiLibraryFollowed();
    final before = list.length;
    list.removeWhere((a) => a.source == source && a.name == name);
    await _saveFollowed(list);
    return list.length != before;
  }

  // ── Sync Export / Import / Merge

  @override
  Future<String> crateApiLibrarySyncExport({required String key}) async =>
      switch (key) {
        'favorites' => await _get(_favKey) ?? '',
        'playlists' => await _get(_playlistsKey) ?? '',
        'stats' => await _get(_statsKey) ?? '',
        'history' => await _get(_historyKey) ?? '',
        'nope' => await _get(_nopeKey) ?? '',
        'followed' => await _get(_followedKey) ?? '',
        'banner' => await _get(_bannerKey) ?? '',
        _ => '',
      };

  @override
  Future<void> crateApiLibrarySyncImport({
    required String key,
    required String value,
  }) async {
    switch (key) {
      case 'favorites':
        await _set(_favKey, value);
      case 'playlists':
        await _set(_playlistsKey, value);
      case 'stats':
        await _set(_statsKey, value);
      case 'history':
        await _set(_historyKey, value);
      case 'nope':
        await _set(_nopeKey, value);
      case 'followed':
        await _set(_followedKey, value);
      case 'banner':
        await _set(_bannerKey, value);
    }
  }

  @override
  Future<String> crateApiLibrarySyncMerge({
    required String key,
    required String local,
    required String remote,
  }) async {
    switch (key) {
      case 'favorites':
      case 'nope':
      case 'followed':
        final seen = <String>{};
        final out = <String>[];
        for (final l in [...remote.split('\n'), ...local.split('\n')]) {
          if (l.trim().isEmpty) continue;
          final id = switch (key) {
            'favorites' => l.split('\x1f').take(2).join(':'),
            'followed' => l.split('\x1f').take(2).join('\x1f'),
            _ => l,
          };
          if (seen.add(id)) out.add(l);
        }
        return out.join('\n');
      case 'playlists':
        final out = _parsePlaylists(remote);
        for (final p in _parsePlaylists(local)) {
          final idx = out.indexWhere((o) => o.id == p.id);
          if (idx < 0) {
            out.add(p);
          } else {
            final merged = List<Track>.of(out[idx].tracks);
            for (final t in p.tracks) {
              if (!merged.any((x) => x.source == t.source && x.id == t.id)) {
                merged.add(t);
              }
            }
            out[idx] = PlaylistInfo(id: out[idx].id, name: out[idx].name, tracks: merged);
          }
        }
        return _playlistsRaw(out);
      case 'history':
        final out = <String>[];
        for (final q in [...local.split('\n'), ...remote.split('\n')]) {
          if (q.trim().isEmpty) continue;
          if (!out.any((x) => x.toLowerCase() == q.toLowerCase())) out.add(q);
        }
        return out.take(15).join('\n');
      default:
        return remote;
    }
  }

  // ── Downloads / Cache / Local files (no-ops on Web)

  @override
  Future<bool> crateApiCoreIsDownloaded({required String source, required String id}) async => false;

  @override
  Future<void> crateApiCoreDownload({required String source, required String id}) async {}

  @override
  Future<void> crateApiCoreRemoveDownload({required String source, required String id}) async {}

  @override
  Future<(int, double)> crateApiCoreDownloadsSize() async => (0, 0.0);

  @override
  Future<void> crateApiCoreClearDownloads() async {}

  @override
  Future<void> crateApiCoreSetCacheEnabled({required bool on_}) async {}

  @override
  Future<void> crateApiCoreSetCacheLimitMb({required BigInt mb}) async {}

  @override
  Future<(int, double)> crateApiCoreCacheSize() async => (0, 0.0);

  @override
  Future<void> crateApiCoreClearCache() async {}

  @override
  Future<void> crateApiCoreSetStreamQuality({required int maxKbps}) async {}

  @override
  Future<void> crateApiLibraryRememberDownload({required Track track}) async {}

  @override
  Future<void> crateApiLibraryForgetDownload({required String source, required String id}) async {}

  @override
  Future<String> crateApiLibraryDownloadsExport() async => '';

  @override
  Future<Track> crateApiLibraryImportFile({required String srcPath, required String title}) async =>
      throw UnsupportedError('Local file import is not supported in browser mode');

  @override
  Future<List<Track>> crateApiLibraryImportedTracks() async => const [];

  @override
  Future<void> crateApiLibraryDeleteImported({required String id}) async {}

  // ── Playlist Import

  @override
  Future<ImportJob> crateApiImportImportJobDefault() async => const ImportJob(
        running: false,
        cancelled: false,
        name: '',
        playlistId: '',
        total: 0,
        done: 0,
        found: 0,
        notFound: [],
        failed: [],
        waiting: false,
      );

  @override
  Future<ImportJob?> crateApiImportImportStatus() async => null;

  @override
  Future<void> crateApiImportImportCancel() async {}

  @override
  Future<void> crateApiImportImportClear() async {}

  @override
  Future<ImportList> crateApiImportImportFetch({required String link}) async =>
      throw Exception(tr('Импорт по ссылке доступен в приложении'));

  @override
  Future<Track?> crateApiImportImportMatch({
    required String title,
    required String artist,
    required double durationSec,
  }) async {
    final list = await crateApiCoreSearch(query: '$artist $title');
    return list.isEmpty ? null : list.first;
  }

  @override
  Future<void> crateApiImportImportStart({
    required ImportList list,
    required String name,
    required bool like,
  }) async {}

  // ── Windows WASAPI Audio (no-ops / unsupported on Web & non-Windows mocks)

  static const _emptyWinDeckState = WinDeckState(
    playing: false,
    completed: false,
    loading: false,
    positionSec: 0.0,
    durationSec: 0.0,
  );

  @override
  Future<WinDeckState> crateApiWinAudioWinDeckStateDefault() async =>
      _emptyWinDeckState;

  @override
  Future<List<String>> crateApiWinAudioWinAudioListDevices() async => const [];

  @override
  Future<double> crateApiWinAudioWinAudioLoad({
    required int deck,
    required String urlOrPath,
    required double initialPosSec,
  }) =>
      Future.error(UnimplementedError('win_audio is Windows-only'));

  @override
  Future<void> crateApiWinAudioWinAudioPause({required int deck}) async {}

  @override
  Future<void> crateApiWinAudioWinAudioPlay({required int deck}) =>
      Future.error(UnimplementedError('win_audio is Windows-only'));

  @override
  Future<WinDeckState> crateApiWinAudioWinAudioPoll({required int deck}) async =>
      _emptyWinDeckState;

  @override
  Future<void> crateApiWinAudioWinAudioSeek({
    required int deck,
    required double positionSec,
  }) async {}

  @override
  Future<void> crateApiWinAudioWinAudioSetDevice({String? name}) async {}

  @override
  Future<void> crateApiWinAudioWinAudioSetEq({
    required int deck,
    required double bassDb,
    required double midDb,
    required double trebleDb,
  }) async {}

  @override
  Future<void> crateApiWinAudioWinAudioSetSpeed({
    required int deck,
    required double speed,
  }) async {}

  @override
  Future<void> crateApiWinAudioWinAudioSetVolume({
    required int deck,
    required double volume,
  }) async {}

  @override
  Future<void> crateApiWinAudioWinAudioStop({required int deck}) async {}
}
