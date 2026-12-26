// Client-First Album Discovery & Assembly Engine (Variant A).
//
// Runs directly on the user's device (Android / Windows / Linux / macOS) with
// ZERO dependency on Poly Music's server:
// 1. Direct YouTube Music `next` -> `MPREb_` -> `browse` (for YouTube seeds)
// 2. Parallel YouTube Music Songs search + iTunes (US & RU) + Deezer discovery
// 3. YTM Albums `MPREb_` browse (fast native playable tracks, 1500ms head-start)
// 4. Direct iTunes `/lookup` & Deezer `/album/{id}` full tracklist assembly via
//    the on-device Rust `searchIn` + `trackFromLink` engine
// 5. Persistent on-disk JSON LRU cache (24h TTL) so previously opened albums
//    load in 0ms even completely offline.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'album_page.dart' show AlbumData;
import 'api.dart' show Api, apiBase;
import 'client_catalog_utils.dart';
import 'smart_wave.dart' show isValidCatalogTrackId;
import 'src/rust/api/core.dart' show Track, searchIn, trackFromLink;

typedef ClientAlbumTrackSearchFn = Future<List<Track>> Function(
  String query,
  String source,
);
typedef ClientAlbumTrackLinkFn = Future<Track> Function({
  required String source,
  required String id,
  required String title,
  required String artist,
  String? artwork,
});
typedef CustomAlbumResolveFn = Future<Map<String, dynamic>?> Function(
  Track seed,
);
typedef ArtistAlbumsFetcher = Future<List<ArtistAlbumSummary>> Function(
  String artistName,
);
typedef CatalogAlbumSummaryResolver = Future<AlbumData?> Function(
  ArtistAlbumSummary summary, {
  bool forceRefresh,
});

/// Optional test hooks so unit tests run 100% deterministically without live sockets.
@visibleForTesting
http.Client? debugClientAlbumHttp;

@visibleForTesting
ClientAlbumTrackSearchFn? debugClientAlbumSearch;

@visibleForTesting
ClientAlbumTrackLinkFn? debugClientAlbumTrackBuilder;

@visibleForTesting
CustomAlbumResolveFn? debugCustomAlbumResolver;

@visibleForTesting
ArtistAlbumsFetcher? debugArtistAlbumsFetcher;

@visibleForTesting
CatalogAlbumSummaryResolver? debugCatalogAlbumSummaryResolver;

@visibleForTesting
bool debugDisableClientAlbumDiskCache = false;

final http.Client _defaultAlbumHttp = http.Client();
http.Client get _albumHttp => debugClientAlbumHttp ?? _defaultAlbumHttp;

const _kYtmClientName = 'WEB_REMIX';
const _kYtmClientVersion = '1.20250101.01.00';
const _kAlbumCatalogTimeout = Duration(milliseconds: 3500);
const _kAlbumYtmTimeout = Duration(milliseconds: 3200);
const _kAlbumBridgeYtmBudget = Duration(milliseconds: 3200);
const _kAlbumTrackMatchTimeout = Duration(milliseconds: 2600);
const _kAlbumAssembleBudget = Duration(milliseconds: 7000);
const _kAlbumAssembleMaxTracks = 200;
const _kAlbumAssembleConcurrency = 4;
const _kAlbumDiskTtlMs = 24 * 3600 * 1000;
const _kAlbumDiskMaxEntries = 128;

String? _ytVisitorCache;
int _ytVisitorAtMs = 0;
const _kYtVisitorTtlMs = 6 * 3600 * 1000;

final LinkedHashMap<String, (Track, int)> _localTrackMatchCache =
    LinkedHashMap<String, (Track, int)>();
const _kMaxTrackMatchEntries = 1024;

@visibleForTesting
void clearClientAlbumResolverState() {
  _ytVisitorCache = null;
  _ytVisitorAtMs = 0;
  _localTrackMatchCache.clear();
  _artistAlbumsMemCache.clear();
  _diskAlbumCacheLoaded = false;
  _diskAlbumCacheLoading = null;
  _diskAlbumFlushTimer?.cancel();
  _diskAlbumFlushTimer = null;
  _diskAlbumPayloads.clear();
  _diskAlbumIndex.clear();
}

// ───────────────────────── Data Models

class ClientBridgeCandidate {
  ClientBridgeCandidate({
    required this.score,
    required this.artist,
    required this.albumTitle,
    this.itunesCollectionId,
    this.itunesCountry,
    this.deezerAlbumId,
    this.trackCount,
  });

  double score;
  String artist;
  String albumTitle;
  int? itunesCollectionId;
  String? itunesCountry;
  int? deezerAlbumId;
  int? trackCount;
}

class ClientCatalogTrack {
  const ClientCatalogTrack({
    required this.title,
    required this.artist,
    this.durationSec,
    this.catalogTrackId,
  });

  final String title;
  final String artist;
  final double? durationSec;
  final String? catalogTrackId;
}

class ClientCatalogAlbum {
  const ClientCatalogAlbum({
    required this.catalogSource,
    required this.catalogId,
    required this.title,
    required this.artist,
    this.artwork,
    this.year,
    required this.kind,
    required this.tracks,
  });

  final String catalogSource;
  final String catalogId;
  final String title;
  final String artist;
  final String? artwork;
  final int? year;
  final String kind;
  final List<ClientCatalogTrack> tracks;
}

// ───────────────────────── Disk Cache (24h TTL, 128 unique albums, deduplicated index)

const int _kAlbumDiskSchemaVersion = 3;

/// Canonical album payloads keyed once per album (`alb:<source>:<id>`), LRU-capped.
final LinkedHashMap<String, Map<String, dynamic>> _diskAlbumPayloads =
    LinkedHashMap<String, Map<String, dynamic>>();

/// Lightweight lookup index mapping seed/track keys -> canonical album key.
final Map<String, String> _diskAlbumIndex = <String, String>{};

bool _diskAlbumCacheLoaded = false;
Future<void>? _diskAlbumCacheLoading;
Timer? _diskAlbumFlushTimer;
Future<void> _diskAlbumFlushChain = Future<void>.value();
int _diskAlbumFlushSeq = 0;

Future<File?> _diskAlbumCacheFile() async {
  if (kIsWeb || debugDisableClientAlbumDiskCache) return null;
  try {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/poly_album_cache_v2.json');
  } catch (_) {
    return null;
  }
}

String _diskKeyForSeed(Track seed) {
  if (seed.source.isNotEmpty && seed.id.isNotEmpty) {
    return 'id:${seed.source}:${seed.id}';
  }
  final q = analyzeTrackQuery(seed.title, seed.artist);
  return 'at:${normName(q.artist)}|${normName(q.track)}';
}

String _diskAtKeyForSeed(Track seed) {
  final q = analyzeTrackQuery(seed.title, seed.artist);
  final nt = normName(q.track);
  if (nt.isEmpty) return '';
  return 'at:${normName(q.artist)}|$nt';
}

String _canonicalAlbumKeyFromMap(Map<String, dynamic> map, String fallbackKey) {
  final id = '${map['id'] ?? ''}'.trim();
  final src = '${map['source'] ?? ''}'.trim();
  if (id.isNotEmpty) return 'alb:$src:$id';
  final title = normName('${map['title'] ?? ''}');
  final artist = normName('${map['artist'] ?? ''}');
  if (title.isNotEmpty) return 'alb:$src:$artist|$title';
  return 'alb:$fallbackKey';
}

String _canonicalAlbumKey(AlbumData album, Track seed) {
  final id = album.id.trim();
  if (id.isNotEmpty) return 'alb:${album.source}:$id';
  final title = normName(album.title);
  final artist = normName(album.artist);
  if (title.isNotEmpty) return 'alb:${album.source}:$artist|$title';
  return 'alb:${_diskKeyForSeed(seed)}';
}

void _evictOldestAlbumsIfNeeded() {
  while (_diskAlbumPayloads.length > _kAlbumDiskMaxEntries) {
    final evicted = _diskAlbumPayloads.keys.first;
    _diskAlbumPayloads.remove(evicted);
    _diskAlbumIndex.removeWhere((_, target) => target == evicted);
  }
}

Future<void> _ensureDiskCacheLoaded() async {
  if (_diskAlbumCacheLoaded || kIsWeb || debugDisableClientAlbumDiskCache) {
    return;
  }
  if (_diskAlbumCacheLoading != null) {
    await _diskAlbumCacheLoading;
    return;
  }
  _diskAlbumCacheLoading = () async {
    try {
      final f = await _diskAlbumCacheFile();
      if (f != null && await f.exists()) {
        final decoded = jsonDecode(await f.readAsString());
        if (decoded is Map) {
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (decoded['v'] == _kAlbumDiskSchemaVersion &&
              decoded['albums'] is Map &&
              decoded['index'] is Map) {
            final albums = decoded['albums'] as Map;
            for (final e in albums.entries) {
              if (e.value is Map) {
                final map = Map<String, dynamic>.from(e.value as Map);
                final ts = (map['stored_at'] as num?)?.toInt() ?? 0;
                if (nowMs - ts <= _kAlbumDiskTtlMs) {
                  _diskAlbumPayloads['${e.key}'] = map;
                }
              }
            }
            final idx = decoded['index'] as Map;
            for (final e in idx.entries) {
              final target = '${e.value}';
              if (_diskAlbumPayloads.containsKey(target)) {
                _diskAlbumIndex['${e.key}'] = target;
              }
            }
          } else {
            // Migrate legacy v2 flat map by deduplicating identical album payloads.
            for (final e in decoded.entries) {
              if (e.value is Map) {
                final map = Map<String, dynamic>.from(e.value as Map);
                final ts = (map['stored_at'] as num?)?.toInt() ?? 0;
                if (nowMs - ts <= _kAlbumDiskTtlMs) {
                  final rawKey = '${e.key}';
                  final canon = _canonicalAlbumKeyFromMap(map, rawKey);
                  _diskAlbumPayloads[canon] = map;
                  _diskAlbumIndex[rawKey] = canon;
                }
              }
            }
          }
          _evictOldestAlbumsIfNeeded();
        }
      }
    } catch (_) {
      // Ignore corrupt cache file.
    } finally {
      _diskAlbumCacheLoaded = true;
      _diskAlbumCacheLoading = null;
    }
  }();
  await _diskAlbumCacheLoading;
}

void _scheduleDiskAlbumFlush() {
  if (kIsWeb || debugDisableClientAlbumDiskCache) return;
  _diskAlbumFlushTimer?.cancel();
  _diskAlbumFlushTimer = Timer(const Duration(milliseconds: 400), () {
    _diskAlbumFlushTimer = null;
    final encoded = jsonEncode(<String, dynamic>{
      'v': _kAlbumDiskSchemaVersion,
      'albums': _diskAlbumPayloads,
      'index': _diskAlbumIndex,
    });
    _diskAlbumFlushChain = _diskAlbumFlushChain.then((_) async {
      try {
        final f = await _diskAlbumCacheFile();
        if (f == null) return;
        await f.parent.create(recursive: true);
        final tmp = File('${f.path}.${_diskAlbumFlushSeq++}.tmp');
        try {
          await tmp.writeAsString(encoded, flush: true);
          if (Platform.isWindows && await f.exists()) await f.delete();
          await tmp.rename(f.path);
        } catch (_) {
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
        }
      } catch (_) {}
    });
  });
}

Future<Track?> _buildNativeTrack({
  required String source,
  required String id,
  required String title,
  required String artist,
  String? artwork,
  double durationSec = 0.0,
}) async {
  final normSource = source.trim();
  final normId = id.trim();
  if (normSource.isEmpty || normId.isEmpty) return null;
  if (normSource == 'catalog' && !isValidCatalogTrackId(normId)) return null;
  try {
    final builder = debugClientAlbumTrackBuilder ??
        ({
          required String source,
          required String id,
          required String title,
          required String artist,
          String? artwork,
        }) =>
            trackFromLink(
              source: source,
              id: id,
              title: title,
              artist: artist,
              artwork: artwork,
            );
    final built = await builder(
      source: normSource,
      id: normId,
      title: title,
      artist: artist,
      artwork: artwork,
    );
    return Track(
      source: built.source,
      id: built.id,
      title: built.title,
      artist: built.artist,
      artwork: built.artwork ?? artwork,
      durationSec: built.durationSec > 0 ? built.durationSec : durationSec,
      url: built.url,
    );
  } catch (_) {
    // Graceful fallback for validated `source == 'catalog'` tracks when running
    // against Dart test mocks (`WebRustCore`) or before native proxy start.
    if (normSource == 'catalog' && isValidCatalogTrackId(normId)) {
      final safeArt = (artwork != null && isAllowedCatalogArtUrl(artwork))
          ? artwork
          : null;
      final ticket = Api.instance.streamTicket ?? '';
      return Track(
        source: 'catalog',
        id: normId,
        title: title,
        artist: artist,
        artwork: safeArt,
        durationSec: durationSec > 0 ? durationSec : 0.0,
        url: Uri.parse('$apiBase/api/music/stream').replace(
          queryParameters: {
            'source': 'catalog',
            'id': normId,
            if (ticket.isNotEmpty) 't': ticket,
            if (title.isNotEmpty) 'title': title,
            if (artist.isNotEmpty) 'artist': artist,
            if (durationSec > 0) 'dur': durationSec.toString(),
          },
        ).toString(),
      );
    }
    return null;
  }
}

Future<AlbumData?> _readDiskAlbumCache(Track seed) async {
  await _ensureDiskCacheLoaded();
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final keys = <String>[
    _diskKeyForSeed(seed),
    _diskAtKeyForSeed(seed),
  ].where((k) => k.isNotEmpty);

  for (final k in keys) {
    final canonKey = _diskAlbumIndex[k];
    if (canonKey == null) continue;
    final entry = _diskAlbumPayloads[canonKey];
    if (entry == null) {
      _diskAlbumIndex.remove(k);
      continue;
    }
    final ts = (entry['stored_at'] as num?)?.toInt() ?? 0;
    if (nowMs - ts > _kAlbumDiskTtlMs) {
      _diskAlbumPayloads.remove(canonKey);
      _diskAlbumIndex.removeWhere((_, target) => target == canonKey);
      continue;
    }
    // Promote MRU.
    _diskAlbumPayloads.remove(canonKey);
    _diskAlbumPayloads[canonKey] = entry;

    final rawTracks = entry['tracks'];
    if (rawTracks is! List || rawTracks.isEmpty) continue;
    final built = await Future.wait<Track?>([
      for (final item in rawTracks)
        if (item is Map)
          _buildNativeTrack(
            source: '${item['source'] ?? ''}',
            id: '${item['id'] ?? ''}',
            title: '${item['title'] ?? ''}',
            artist: '${item['artist'] ?? ''}',
            artwork: item['artwork'] as String?,
            durationSec: (item['duration_sec'] as num?)?.toDouble() ?? 0.0,
          ),
    ]);
    final tracks = built.whereType<Track>().toList();
    if (tracks.isEmpty) continue;
    final title = '${entry['title'] ?? ''}'.trim();
    if (title.isEmpty) continue;
    return AlbumData(
      id: '${entry['id'] ?? ''}',
      source: '${entry['source'] ?? seed.source}',
      title: title,
      artist: '${entry['artist'] ?? seed.artist}',
      artwork: entry['artwork'] as String?,
      year: (entry['year'] as num?)?.toInt(),
      kind: '${entry['kind'] ?? 'album'}',
      tracks: tracks,
      seedIndex: computeSeedTrackIndex(tracks, seed),
    );
  }
  return null;
}

Future<void> _writeDiskAlbumCache(Track seed, AlbumData album) async {
  // Never poison the 24h persistent disk cache with incomplete (< 100%)
  // tracklists or degraded catalog-only fallbacks that should upgrade once
  // YouTube / Search recovers.
  if (kIsWeb ||
      debugDisableClientAlbumDiskCache ||
      album.tracks.isEmpty ||
      !album.isComplete ||
      album.hasCatalogFallbackTracks) {
    return;
  }
  await _ensureDiskCacheLoaded();
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final canonKey = _canonicalAlbumKey(album, seed);
  final payload = <String, dynamic>{
    'stored_at': nowMs,
    'id': album.id,
    'source': album.source,
    'title': album.title,
    'artist': album.artist,
    'artwork': album.artwork,
    'year': album.year,
    'kind': album.kind,
    'tracks': [
      for (final t in album.tracks)
        {
          'source': t.source,
          'id': t.id,
          'title': t.title,
          'artist': t.artist,
          'artwork': t.artwork,
          'duration_sec': t.durationSec,
        },
    ],
  };

  _diskAlbumPayloads.remove(canonKey);
  _diskAlbumPayloads[canonKey] = payload;
  _evictOldestAlbumsIfNeeded();

  void link(String k) {
    if (k.isEmpty) return;
    _diskAlbumIndex[k] = canonKey;
  }

  link(_diskKeyForSeed(seed));
  link(_diskAtKeyForSeed(seed));
  for (final t in album.tracks.take(24)) {
    if (t.source.isNotEmpty && t.id.isNotEmpty) {
      link('id:${t.source}:${t.id}');
    }
  }
  _scheduleDiskAlbumFlush();
}

// ───────────────────────── HTTP Helpers (iTunes, Deezer, YTM)

Future<Map<String, dynamic>?> _catalogGetJson(
  Uri uri, {
  Duration timeout = _kAlbumCatalogTimeout,
  Map<String, String>? headers,
  void Function(Object err)? onTransientError,
}) async {
  final reqHeaders = headers ?? const {'User-Agent': kCatalogDesktopUa};
  final isItunesHost = uri.host.toLowerCase().contains('itunes.apple.com');
  for (var attempt = 0; attempt < 2; attempt++) {
    try {
      final resp = await _albumHttp
          .get(uri, headers: reqHeaders)
          .timeout(timeout);
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
        return null;
      }
      // Apple iTunes Search returns HTTP 403 Forbidden (not 429) under burst
      // rate limits — treat it as transient so callers retry & never negative-cache.
      final isItunes403 = isItunesHost && resp.statusCode == 403;
      final retryable =
          resp.statusCode >= 500 || resp.statusCode == 429 || isItunes403;
      if (!retryable) return null;
      if (attempt == 1) {
        onTransientError?.call(
          HttpException('HTTP ${resp.statusCode} from ${uri.host}', uri: uri),
        );
        return null;
      }
    } catch (e) {
      if (attempt == 1) {
        onTransientError?.call(e);
        return null;
      }
    }
  }
  return null;
}

Future<String?> _ytVisitorId() async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  if (_ytVisitorCache != null && nowMs - _ytVisitorAtMs < _kYtVisitorTtlMs) {
    return _ytVisitorCache;
  }
  try {
    final resp = await _albumHttp
        .get(
          Uri.parse('https://music.youtube.com/sw.js_data'),
          headers: const {'User-Agent': kCatalogDesktopUa},
        )
        .timeout(const Duration(milliseconds: 2500));
    if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    String? best;
    for (final m in RegExp(r'"(Cg[A-Za-z0-9%_-]{10,})"').allMatches(body)) {
      final cand = m.group(1)!;
      if (best == null || cand.length > best.length) best = cand;
    }
    if (best != null) {
      _ytVisitorCache = best;
      _ytVisitorAtMs = nowMs;
    }
    return best;
  } catch (_) {
    return null;
  }
}

Future<Map<String, dynamic>?> _ytmPost(
  String path,
  Map<String, dynamic> body, {
  Duration timeout = _kAlbumYtmTimeout,
  void Function(Object err)? onTransientError,
}) async {
  for (var attempt = 0; attempt < 2; attempt++) {
    final visitor = await _ytVisitorId();
    if (visitor == null) {
      _ytVisitorCache = null;
      if (attempt == 0) continue;
      return null;
    }
    final payload = <String, dynamic>{
      ...body,
      'context': {
        'client': {
          'clientName': _kYtmClientName,
          'clientVersion': _kYtmClientVersion,
          'hl': 'ru',
          'gl': 'RU',
          'visitorData': visitor,
        },
      },
    };
    try {
      final resp = await _albumHttp
          .post(
            Uri.parse(
              'https://music.youtube.com/youtubei/v1/$path?prettyPrint=false',
            ),
            headers: {
              'User-Agent': kCatalogDesktopUa,
              'Content-Type': 'application/json',
              'X-Goog-Visitor-Id': visitor,
              'X-YouTube-Client-Version': _kYtmClientVersion,
              'Origin': 'https://music.youtube.com',
              'Referer': 'https://music.youtube.com/',
            },
            body: jsonEncode(payload),
          )
          .timeout(timeout);
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
        return null;
      }
      if (resp.statusCode == 400 || resp.statusCode == 403) {
        _ytVisitorCache = null;
      }
      final retryable = resp.statusCode == 400 ||
          resp.statusCode == 403 ||
          resp.statusCode == 429 ||
          resp.statusCode >= 500;
      if (!retryable) return null;
      if (attempt == 1) {
        if (resp.statusCode == 429 || resp.statusCode >= 500) {
          onTransientError?.call(HttpException('YTM HTTP ${resp.statusCode}'));
        }
        return null;
      }
    } catch (e) {
      if (attempt == 1) {
        onTransientError?.call(e);
        return null;
      }
    }
  }
  return null;
}

// ───────────────────────── YTM Tree & Album Parsers

bool _validYtmAlbumId(String? id) =>
    id != null &&
    id.startsWith('MPREb_') &&
    id.length > 6 &&
    id.length <= 128 &&
    RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id);

bool _validYoutubeVideoId(String? id) =>
    id != null &&
    id.length >= 6 &&
    id.length <= 20 &&
    RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id);

String? _ytRunsText(dynamic node) {
  if (node is! Map) return null;
  final simple = node['simpleText'];
  if (simple is String && simple.isNotEmpty) return simple;
  final runs = node['runs'];
  if (runs is List) {
    final sb = StringBuffer();
    for (final r in runs) {
      if (r is Map && r['text'] is String) sb.write(r['text']);
    }
    final res = sb.toString();
    return res.isEmpty ? null : res;
  }
  final text = node['text'];
  if (text is Map) return _ytRunsText(text);
  final flex = node['musicResponsiveListItemFlexColumnRenderer'];
  if (flex is Map) return _ytRunsText(flex['text']);
  final fixed = node['musicResponsiveListItemFixedColumnRenderer'];
  if (fixed is Map) return _ytRunsText(fixed['text']);
  return null;
}

dynamic _firstWithKey(dynamic node, String key) {
  if (node is Map) {
    if (node.containsKey(key)) return node[key];
    for (final v in node.values) {
      final hit = _firstWithKey(v, key);
      if (hit != null) return hit;
    }
  } else if (node is List) {
    for (final item in node) {
      final hit = _firstWithKey(item, key);
      if (hit != null) return hit;
    }
  }
  return null;
}

void _findAllWithKey(dynamic node, String key, List<dynamic> out) {
  if (node is Map) {
    if (node.containsKey(key)) out.add(node[key]);
    for (final v in node.values) {
      _findAllWithKey(v, key, out);
    }
  } else if (node is List) {
    for (final item in node) {
      _findAllWithKey(item, key, out);
    }
  }
}

String? _findStrPrefix(dynamic node, String prefix) {
  if (node is String && node.startsWith(prefix)) return node;
  if (node is Map) {
    for (final v in node.values) {
      final hit = _findStrPrefix(v, prefix);
      if (hit != null) return hit;
    }
  } else if (node is List) {
    for (final item in node) {
      final hit = _findStrPrefix(item, prefix);
      if (hit != null) return hit;
    }
  }
  return null;
}

String? _ytDeepestThumbnail(dynamic node) {
  String? bestUrl;
  var bestW = -1;
  void walk(dynamic cur) {
    if (cur is Map) {
      final thumbs = cur['thumbnails'];
      if (thumbs is List) {
        for (final t in thumbs) {
          if (t is Map && t['url'] is String) {
            final u = (t['url'] as String).trim();
            final w = (t['width'] as num?)?.toInt() ?? 0;
            if (u.startsWith('https://') && w >= bestW) {
              bestW = w;
              bestUrl = u;
            }
          }
        }
      }
      for (final v in cur.values) {
        walk(v);
      }
    } else if (cur is List) {
      for (final item in cur) {
        walk(item);
      }
    }
  }

  walk(node);
  return hiresCatalogArt(bestUrl);
}

String? _extractMprebFromRuns(dynamic runs) {
  if (runs is! List) return null;
  for (final run in runs) {
    if (run is! Map) continue;
    final bid =
        ((run['navigationEndpoint'] as Map?)?['browseEndpoint'] as Map?)?['browseId'];
    if (bid is String && _validYtmAlbumId(bid)) return bid;
  }
  return null;
}

String? _extractMprebFromNode(dynamic node) {
  if (node is! Map) return null;
  final fromByline = _extractMprebFromRuns(
    (node['longBylineText'] as Map?)?['runs'],
  );
  if (fromByline != null) return fromByline;
  final flexCols = node['flexColumns'];
  if (flexCols is List) {
    for (final col in flexCols) {
      final runs = (((col as Map?)?['musicResponsiveListItemFlexColumnRenderer']
              as Map?)?['text'] as Map?)?['runs'];
      final bid = _extractMprebFromRuns(runs);
      if (bid != null) return bid;
    }
  }
  final menuItems = ((node['menu'] as Map?)?['menuRenderer'] as Map?)?['items'];
  if (menuItems is List) {
    for (final item in menuItems) {
      final bid = ((((item as Map?)?['menuNavigationItemRenderer']
              as Map?)?['navigationEndpoint'] as Map?)?['browseEndpoint']
          as Map?)?['browseId'];
      if (bid is String && _validYtmAlbumId(bid)) return bid;
    }
  }
  final navBid = ((node['navigationEndpoint'] as Map?)?['browseEndpoint']
      as Map?)?['browseId'];
  if (navBid is String && _validYtmAlbumId(navBid)) return navBid;
  final fallback = _findStrPrefix(node, 'MPREb_');
  return _validYtmAlbumId(fallback) ? fallback : null;
}

bool _looksLikeYtMeta(String part) {
  final p = foldYo(part.trim().toLowerCase());
  if (p.isEmpty) return true;
  if (parseClockDuration(p) != null) return true;
  if (RegExp(r'^(19|20)\d{2}$').hasMatch(p)) return true;
  const metaWords = [
    'song',
    'video',
    'album',
    'ep',
    'single',
    'песня',
    'трек',
    'видео',
    'альбом',
    'сингл',
    'мини-альбом',
    'прослушиван',
    'просмотр',
    'views',
    'plays',
  ];
  return metaWords.any(p.contains);
}

String _ytHeaderArtist(Map header) {
  final strap = _ytRunsText(header['straplineTextOne'])?.trim() ?? '';
  if (strap.isNotEmpty) return strap;
  final subRuns = (header['subtitle'] as Map?)?['runs'];
  if (subRuns is List) {
    final ucArtists = <String>[];
    for (final run in subRuns) {
      if (run is! Map) continue;
      final be = (run['navigationEndpoint'] as Map?)?['browseEndpoint'] as Map?;
      final bid = be?['browseId'] as String? ?? '';
      final pType = ((be?['browseEndpointContextSupportedConfigs']
              as Map?)?['browseEndpointContextMusicConfig'] as Map?)?['pageType']
          as String?;
      if (bid.startsWith('UC') || pType == 'MUSIC_PAGE_TYPE_ARTIST') {
        final t = (run['text'] as String? ?? '').trim();
        if (t.isNotEmpty && !ucArtists.contains(t)) ucArtists.add(t);
      }
    }
    if (ucArtists.isNotEmpty) return ucArtists.join(', ');
  }
  final fullSub = _ytRunsText(header['subtitle']) ?? '';
  final parts = fullSub
      .split(RegExp(r'[•·]'))
      .map((p) => p.trim())
      .where((p) => p.isNotEmpty && !_looksLikeYtMeta(p))
      .toList();
  return parts.join(', ');
}

/// Parses a YouTube Music `browse` response for an `MPREb_` album page into
/// a playable [AlbumData] (strictly preferring `header.thumbnail` over
/// `straplineThumbnail` artist avatars).
@visibleForTesting
Future<AlbumData?> parseYtmAlbumBrowseClient(
  String browseId,
  Map<String, dynamic> page,
  Track seed,
) async {
  final header = _firstWithKey(page, 'musicResponsiveHeaderRenderer') ??
      _firstWithKey(page, 'musicDetailHeaderRenderer');
  if (header is! Map) return null;

  final title = _ytRunsText(header['title'])?.trim() ?? '';
  if (title.isEmpty) return null;

  var artist = _ytHeaderArtist(header);
  final subText = _ytRunsText(header['subtitle']) ?? '';
  final sub2Text = _ytRunsText(header['secondSubtitle']) ?? '';
  final strap2Text = _ytRunsText(header['straplineTextTwo']) ?? '';
  final year = parseYearFromText(subText) ??
      parseYearFromText(sub2Text) ??
      parseYearFromText(strap2Text);

  final artwork = _ytDeepestThumbnail(header['thumbnail']) ??
      _ytDeepestThumbnail(
        (page['background'] as Map?)?['musicThumbnailRenderer'],
      ) ??
      _ytDeepestThumbnail(header['foregroundThumbnail']);

  final shelves = <dynamic>[];
  _findAllWithKey(page, 'musicShelfRenderer', shelves);
  final rawTrackEntries = <Map<String, dynamic>>[];
  final seenVids = <String>{};

  for (final shelf in shelves) {
    if (shelf is! Map) continue;
    final contents = shelf['contents'];
    if (contents is! List) continue;
    for (final item in contents) {
      final row = (item as Map?)?['musicResponsiveListItemRenderer'];
      if (row is! Map) continue;
      final overlayVid = _firstWithKey(row['overlay'], 'videoId');
      final vid = ((row['playlistItemData'] as Map?)?['videoId'] as String?) ??
          (overlayVid is String ? overlayVid : null) ??
          (((row['navigationEndpoint'] as Map?)?['watchEndpoint']
              as Map?)?['videoId'] as String?);
      String? resolvedVid = _validYoutubeVideoId(vid) ? vid : null;
      if (resolvedVid == null) {
        final anyVid = _firstWithKey(row, 'videoId');
        if (anyVid is String && _validYoutubeVideoId(anyVid)) {
          resolvedVid = anyVid;
        }
      }
      if (resolvedVid == null || !seenVids.add(resolvedVid)) continue;

      final flexCols = <String>[
        for (final c in (row['flexColumns'] as List? ?? const []))
          if (_ytRunsText(c) != null) _ytRunsText(c)!.trim(),
      ];
      if (flexCols.isEmpty || flexCols.first.isEmpty) continue;
      final tTitle = flexCols.first;

      String tArtist = artist;
      if (flexCols.length > 1) {
        final candAr = flexCols[1]
            .split(RegExp(r'[•·]'))
            .map((p) => p.trim())
            .where((p) => p.isNotEmpty && !_looksLikeYtMeta(p))
            .join(', ');
        if (candAr.isNotEmpty) tArtist = candAr;
      }

      double? dur;
      for (final fc in (row['fixedColumns'] as List? ?? const [])) {
        final txt = _ytRunsText(fc);
        dur = parseClockDuration(txt);
        if (dur != null) break;
      }
      if (dur == null) {
        for (final col in flexCols.reversed) {
          for (final p in col.split(RegExp(r'[•·]')).reversed) {
            dur = parseClockDuration(p);
            if (dur != null) break;
          }
          if (dur != null) break;
        }
      }
      final rowArt = _ytDeepestThumbnail(row['thumbnail']) ??
          artwork ??
          'https://i.ytimg.com/vi/$resolvedVid/hqdefault.jpg';

      rawTrackEntries.add({
        'id': resolvedVid,
        'title': tTitle,
        'artist': tArtist,
        'artwork': rowArt,
        'dur': dur ?? 0.0,
      });
      if (rawTrackEntries.length >= 200) break;
    }
    if (rawTrackEntries.isNotEmpty) break;
  }

  if (rawTrackEntries.isEmpty) return null;

  if (artist.isEmpty) {
    final firstAr = rawTrackEntries
        .map((e) => '${e['artist'] ?? ''}'.trim())
        .firstWhere((a) => a.isNotEmpty, orElse: () => '');
    if (firstAr.isNotEmpty) {
      artist = firstAr;
      for (final e in rawTrackEntries) {
        if ('${e['artist'] ?? ''}'.trim().isEmpty) e['artist'] = artist;
      }
    }
  }

  final built = await Future.wait<Track?>([
    for (final e in rawTrackEntries)
      _buildNativeTrack(
        source: 'youtube',
        id: e['id'] as String,
        title: e['title'] as String,
        artist: e['artist'] as String,
        artwork: e['artwork'] as String?,
        durationSec: (e['dur'] as double?) ?? 0.0,
      ),
  ]);
  final tracks = built.whereType<Track>().toList();
  if (tracks.isEmpty) return null;

  return AlbumData(
    id: browseId,
    source: 'youtube',
    title: title,
    artist: artist.isNotEmpty ? artist : seed.artist,
    artwork: artwork ?? tracks.first.artwork ?? seed.artwork,
    year: year,
    kind: inferAlbumKind(subText, tracks.length),
    tracks: tracks,
    seedIndex: computeSeedTrackIndex(tracks, seed),
  );
}

// ───────────────────────── iTunes & Deezer Parsers (pure, unit-tested)

@visibleForTesting
List<ClientBridgeCandidate> parseItunesSearchCandidatesClient(
  Map<String, dynamic> j,
  String country,
  CleanedTrackQuery seedQ,
  String seedRawTitle,
  double? seedDur, {
  bool ignoreArtistGate = false,
}) {
  final arr = j['results'];
  if (arr is! List) return const [];
  final byCol = <int, ClientBridgeCandidate>{};
  for (final item in arr) {
    if (item is! Map) continue;
    final colId = (item['collectionId'] as num?)?.toInt();
    if (colId == null || colId <= 0) continue;
    final tn = '${item['trackName'] ?? ''}';
    final an = '${item['artistName'] ?? ''}';
    final col = '${item['collectionName'] ?? ''}'.trim();
    if (col.isEmpty) continue;
    final ms = (item['trackTimeMillis'] as num?)?.toDouble();
    final cd = (ms != null && ms > 0) ? ms / 1000.0 : null;
    final baseSc = scoreAlbumSongCandidate(
      seedQ,
      seedRawTitle,
      seedDur,
      tn,
      an,
      cd,
      ignoreArtistGate: ignoreArtistGate,
    );
    if (baseSc == null) continue;
    final rawTc = (item['trackCount'] as num?)?.toInt();
    final tc = (rawTc != null && rawTc > 0) ? rawTc : null;
    final sc = baseSc +
        scoreCollectionPreference(seedRawTitle, seedQ.track, col, tc);
    final cand = ClientBridgeCandidate(
      score: sc,
      artist: an,
      albumTitle: col,
      itunesCollectionId: colId,
      itunesCountry: country,
      trackCount: tc,
    );
    final prev = byCol[colId];
    if (prev == null || cand.score > prev.score) {
      byCol[colId] = cand;
    }
  }
  final out = byCol.values.toList()
    ..sort((a, b) => b.score.compareTo(a.score));
  return out;
}

@visibleForTesting
List<ClientBridgeCandidate> parseDeezerSearchCandidatesClient(
  Map<String, dynamic> j,
  CleanedTrackQuery seedQ,
  String seedRawTitle,
  double? seedDur, {
  bool ignoreArtistGate = false,
}) {
  final arr = j['data'];
  if (arr is! List) return const [];
  final byAlb = <int, ClientBridgeCandidate>{};
  for (final item in arr) {
    if (item is! Map) continue;
    final alb = item['album'];
    if (alb is! Map) continue;
    final albId = (alb['id'] as num?)?.toInt();
    if (albId == null || albId <= 0) continue;
    final tn = '${item['title'] ?? ''}';
    final an = '${(item['artist'] as Map?)?['name'] ?? ''}';
    final col = '${alb['title'] ?? ''}'.trim();
    if (col.isEmpty) continue;
    final cd = (item['duration'] as num?)?.toDouble();
    final baseSc = scoreAlbumSongCandidate(
      seedQ,
      seedRawTitle,
      seedDur,
      tn,
      an,
      cd,
      ignoreArtistGate: ignoreArtistGate,
    );
    if (baseSc == null) continue;
    final sc = baseSc +
        scoreCollectionPreference(seedRawTitle, seedQ.track, col, null);
    final cand = ClientBridgeCandidate(
      score: sc,
      artist: an,
      albumTitle: col,
      deezerAlbumId: albId,
    );
    final prev = byAlb[albId];
    if (prev == null || cand.score > prev.score) {
      byAlb[albId] = cand;
    }
  }
  final out = byAlb.values.toList()
    ..sort((a, b) => b.score.compareTo(a.score));
  return out;
}

@visibleForTesting
List<ClientBridgeCandidate> mergeBridgeCandidatesClient(
  List<ClientBridgeCandidate> all, {
  required bool preferCyrillic,
}) {
  final sorted = List<ClientBridgeCandidate>.of(all)
    ..sort((a, b) => b.score.compareTo(a.score));
  final merged = <ClientBridgeCandidate>[];
  for (final cand in sorted) {
    final cleanCandAlb = cleanBridgeAlbumTitle(cand.albumTitle);
    ClientBridgeCandidate? existing;
    for (final ex in merged) {
      final exClean = cleanBridgeAlbumTitle(ex.albumTitle);
      if (crossScriptSim(exClean, cleanCandAlb) >= 0.78 &&
          (ex.artist.isEmpty ||
              cand.artist.isEmpty ||
              scoreSingleAgainstEntities(ex.artist, cand.artist) >= 0.60)) {
        existing = ex;
        break;
      }
    }
    if (existing != null) {
      final corroborated =
          (existing.itunesCollectionId != null && cand.deezerAlbumId != null) ||
              (existing.deezerAlbumId != null && cand.itunesCollectionId != null);
      existing.itunesCollectionId ??= cand.itunesCollectionId;
      existing.itunesCountry ??= cand.itunesCountry;
      existing.deezerAlbumId ??= cand.deezerAlbumId;
      existing.trackCount ??= cand.trackCount;
      if (preferCyrillic &&
          !hasCyrillic(existing.artist) &&
          hasCyrillic(cand.artist)) {
        existing.artist = cand.artist;
      }
      if (preferCyrillic &&
          !hasCyrillic(existing.albumTitle) &&
          hasCyrillic(cand.albumTitle)) {
        existing.albumTitle = cand.albumTitle;
      }
      existing.score =
          math.max(existing.score, cand.score) + (corroborated ? 0.08 : 0.0);
    } else {
      merged.add(cand);
    }
  }
  merged.sort((a, b) => b.score.compareTo(a.score));
  return merged.take(3).toList();
}

@visibleForTesting
ClientCatalogAlbum? parseItunesAlbumLookupClient(
  int collectionId,
  Map<String, dynamic> j,
) {
  final arr = j['results'];
  if (arr is! List || arr.isEmpty) return null;
  Map? col;
  for (final item in arr) {
    if (item is Map && item['wrapperType'] == 'collection') {
      col = item;
      break;
    }
  }
  col ??= arr.first is Map ? arr.first as Map : null;
  if (col == null) return null;

  final rawColTitle = '${col['collectionName'] ?? ''}'.trim();
  if (rawColTitle.isEmpty) return null;
  final cleanTitle = cleanBridgeAlbumTitle(rawColTitle);
  final title = cleanTitle.isNotEmpty ? cleanTitle : rawColTitle;
  final artist = '${col['artistName'] ?? ''}'.trim();
  final artRaw = (col['artworkUrl100'] ?? col['artworkUrl60']) as String?;
  final artwork = hiresCatalogArt(artRaw);
  final year = parseYearFromText(col['releaseDate'] as String?);

  final rawSongs = <(int, int, ClientCatalogTrack)>[];
  for (final item in arr) {
    if (item is! Map || item['wrapperType'] != 'track') continue;
    final kind = item['kind'] as String?;
    if (kind != null && kind != 'song') continue;
    final tTitle = '${item['trackName'] ?? ''}'.trim();
    if (tTitle.isEmpty) continue;
    final tArtistRaw = '${item['artistName'] ?? ''}'.trim();
    final tArtist = tArtistRaw.isNotEmpty ? tArtistRaw : artist;
    final ms = (item['trackTimeMillis'] as num?)?.toDouble();
    final dur = (ms != null && ms.isFinite && ms > 0) ? ms / 1000.0 : null;
    final disc = (item['discNumber'] as num?)?.toInt() ?? 1;
    final numOrd = (item['trackNumber'] as num?)?.toInt() ?? 0;
    final rawTid = (item['trackId'] as num?)?.toInt();
    rawSongs.add((
      disc,
      numOrd,
      ClientCatalogTrack(
        title: tTitle,
        artist: tArtist,
        durationSec: dur,
        catalogTrackId: (rawTid != null && rawTid > 0) ? '$rawTid' : null,
      ),
    ));
  }
  if (rawSongs.isEmpty) return null;
  rawSongs.sort((a, b) {
    final dc = a.$1.compareTo(b.$1);
    return dc != 0 ? dc : a.$2.compareTo(b.$2);
  });
  final tracks = [for (final s in rawSongs) s.$3];

  return ClientCatalogAlbum(
    catalogSource: 'itunes',
    catalogId: '$collectionId',
    title: title,
    artist: artist,
    artwork: artwork,
    year: year,
    kind: inferAlbumKind(rawColTitle, tracks.length),
    tracks: tracks,
  );
}

@visibleForTesting
ClientCatalogAlbum? parseDeezerAlbumJsonClient(
  int albumId,
  Map<String, dynamic> j,
) {
  if (j.containsKey('error')) return null;
  final rawTitle = '${j['title'] ?? ''}'.trim();
  if (rawTitle.isEmpty) return null;
  final cleanTitle = cleanBridgeAlbumTitle(rawTitle);
  final title = cleanTitle.isNotEmpty ? cleanTitle : rawTitle;
  final artist = '${(j['artist'] as Map?)?['name'] ?? ''}'.trim();
  final rawArt = (j['cover_xl'] ?? j['cover_big'] ?? j['cover_medium']) as String?;
  final artwork = hiresCatalogArt(rawArt);
  final year = parseYearFromText(j['release_date'] as String?);
  final recType = '${j['record_type'] ?? ''}';

  final trackList = (j['tracks'] as Map?)?['data'];
  if (trackList is! List || trackList.isEmpty) return null;
  final tracks = <ClientCatalogTrack>[];
  for (final item in trackList) {
    if (item is! Map) continue;
    final tTitle = '${item['title'] ?? ''}'.trim();
    if (tTitle.isEmpty) continue;
    final tArtistRaw = '${(item['artist'] as Map?)?['name'] ?? ''}'.trim();
    final tArtist = tArtistRaw.isNotEmpty ? tArtistRaw : artist;
    final dur = (item['duration'] as num?)?.toDouble();
    final rawTid = (item['id'] as num?)?.toInt();
    tracks.add(
      ClientCatalogTrack(
        title: tTitle,
        artist: tArtist,
        durationSec: (dur != null && dur.isFinite && dur > 0) ? dur : null,
        catalogTrackId: (rawTid != null && rawTid > 0) ? '$rawTid' : null,
      ),
    );
  }
  if (tracks.isEmpty) return null;
  return ClientCatalogAlbum(
    catalogSource: 'deezer',
    catalogId: '$albumId',
    title: title,
    artist: artist,
    artwork: artwork,
    year: year,
    kind: inferAlbumKind(recType, tracks.length),
    tracks: tracks,
  );
}

const Map<String, String> _kYandexCatalogHeaders = {
  'User-Agent': 'Yandex-Music-API',
  'X-Yandex-Music-Client': 'YandexMusicAndroid/24023621',
  'Accept-Language': 'ru',
};

String? _yandexCoverUrl(String? rawUri) {
  final raw = rawUri?.trim() ?? '';
  if (raw.isEmpty) return null;
  var path = raw;
  if (path.startsWith('https://')) {
    path = path.substring('https://'.length);
  } else if (path.startsWith('http://')) {
    path = path.substring('http://'.length);
  }
  path = path.replaceAll('%%', '600x600');
  return hiresCatalogArt('https://$path');
}

String _yandexArtistsJoin(dynamic rawArtists) {
  if (rawArtists is! List) return '';
  final names = <String>[];
  for (final item in rawArtists) {
    if (item is! Map) continue;
    final n = '${item['name'] ?? ''}'.trim();
    if (n.isNotEmpty && !names.contains(n)) names.add(n);
  }
  return names.join(', ');
}

@visibleForTesting
ClientCatalogAlbum? parseYandexAlbumJsonClient(
  int albumId,
  Map<String, dynamic> j,
) {
  final res = j['result'];
  if (res is! Map) return null;
  final rawTitle = '${res['title'] ?? ''}'.trim();
  if (rawTitle.isEmpty) return null;
  final cleanTitle = cleanBridgeAlbumTitle(rawTitle);
  final title = cleanTitle.isNotEmpty ? cleanTitle : rawTitle;
  final artist = _yandexArtistsJoin(res['artists']);
  final artwork = _yandexCoverUrl(res['coverUri'] as String?);
  final yearNum = (res['year'] as num?)?.toInt();
  final year = (yearNum != null && yearNum > 1900) ? yearNum : null;
  final rawType = '${res['type'] ?? ''}';

  final rawItems = <Map>[];
  final volumes = res['volumes'];
  if (volumes is List) {
    for (final vol in volumes) {
      if (vol is List) {
        for (final item in vol) {
          if (item is Map) rawItems.add(item);
        }
      }
    }
  } else if (res['tracks'] is List) {
    for (final item in (res['tracks'] as List)) {
      if (item is Map) rawItems.add(item);
    }
  }
  if (rawItems.isEmpty) return null;

  final tracks = <ClientCatalogTrack>[];
  for (final rawItem in rawItems) {
    final item = rawItem['track'] is Map ? rawItem['track'] as Map : rawItem;
    var tTitle = '${item['title'] ?? ''}'.trim();
    if (tTitle.isEmpty) continue;
    final ver = '${item['version'] ?? ''}'.trim();
    if (ver.isNotEmpty && !tTitle.toLowerCase().contains(ver.toLowerCase())) {
      tTitle = '$tTitle ($ver)';
    }
    final tArtistRaw = _yandexArtistsJoin(item['artists']);
    final tArtist = tArtistRaw.isNotEmpty ? tArtistRaw : artist;
    final ms = (item['durationMs'] as num?)?.toDouble();
    final dur = (ms != null && ms.isFinite && ms > 0) ? ms / 1000.0 : null;
    final rawTid = '${item['id'] ?? ''}'.trim();
    tracks.add(
      ClientCatalogTrack(
        title: tTitle,
        artist: tArtist,
        durationSec: dur,
        catalogTrackId: rawTid.isNotEmpty ? rawTid : null,
      ),
    );
  }
  if (tracks.isEmpty) return null;
  return ClientCatalogAlbum(
    catalogSource: 'yandex',
    catalogId: '$albumId',
    title: title,
    artist: artist,
    artwork: artwork,
    year: year,
    kind: inferAlbumKind(rawType, tracks.length),
    tracks: tracks,
  );
}

Future<ClientCatalogAlbum?> _fetchItunesCatalogAlbumById(
  int cid, {
  String? preferredCountry,
  void Function(Object err)? onTransientError,
}) async {
  final countries = <String>[
    if (preferredCountry != null && preferredCountry.isNotEmpty)
      preferredCountry,
    if (preferredCountry != 'RU') 'RU',
    if (preferredCountry != 'US') 'US',
  ];
  for (final country in countries) {
    final j = await _catalogGetJson(
      Uri.https('itunes.apple.com', '/lookup', {
        'id': '$cid',
        'entity': 'song',
        'country': country,
        'limit': '200',
      }),
      onTransientError: onTransientError,
    );
    if (j == null) continue;
    final cat = parseItunesAlbumLookupClient(cid, j);
    if (cat != null && cat.tracks.isNotEmpty) return cat;
  }
  return null;
}

Future<ClientCatalogAlbum?> _fetchYandexCatalogAlbumById(
  int albumId, {
  void Function(Object err)? onTransientError,
}) async {
  final j = await _catalogGetJson(
    Uri.https('api.music.yandex.net', '/albums/$albumId/with-tracks'),
    headers: _kYandexCatalogHeaders,
    onTransientError: onTransientError,
  );
  if (j == null) return null;
  return parseYandexAlbumJsonClient(albumId, j);
}

// ───────────────────────── On-Device Resolution & Assembly

Future<List<ClientBridgeCandidate>> _discoverBridgeCandidates(
  CleanedTrackQuery seedQ,
  Track seed, {
  void Function(Object err)? onTransientError,
}) async {
  final term = '${seedQ.artist} ${seedQ.track}'.trim();
  if (term.isEmpty) return const [];
  final seedDur = seed.durationSec > 0 ? seed.durationSec : null;
  final preferCyr = hasCyrillic(term) || hasCyrillic(seed.title);

  Future<List<ClientBridgeCandidate>> runDeezer(
    String q,
    bool ignoreArtist,
  ) async {
    final uri = Uri.https('api.deezer.com', '/search', {
      'limit': '15',
      'q': q,
    });
    final j = await _catalogGetJson(uri, onTransientError: onTransientError);
    if (j == null) return const [];
    return parseDeezerSearchCandidatesClient(
      j,
      seedQ,
      seed.title,
      seedDur,
      ignoreArtistGate: ignoreArtist,
    );
  }

  Future<List<ClientBridgeCandidate>> runItunes(
    String q,
    String country,
    bool ignoreArtist,
  ) async {
    final uri = Uri.https('itunes.apple.com', '/search', {
      'media': 'music',
      'entity': 'song',
      'country': country,
      'limit': '15',
      'term': q,
    });
    final j = await _catalogGetJson(uri, onTransientError: onTransientError);
    if (j == null) return const [];
    return parseItunesSearchCandidatesClient(
      j,
      country,
      seedQ,
      seed.title,
      seedDur,
      ignoreArtistGate: ignoreArtist,
    );
  }

  final futures = <Future<List<ClientBridgeCandidate>>>[
    runDeezer(term, false),
    runItunes(term, 'US', false),
    if (preferCyr) runItunes(term, 'RU', false),
  ];
  final lists = await Future.wait(futures);
  final combined = <ClientBridgeCandidate>[
    for (final l in lists) ...l,
  ];
  final merged = mergeBridgeCandidatesClient(
    combined,
    preferCyrillic: preferCyr,
  );
  if (merged.isNotEmpty) return merged;

  // SoundCloud fan-reupload rescue: ONLY when uploader looks like a fan account
  // AND the track title is sufficiently distinctive.
  final trackOnly = seedQ.track.trim();
  final distinctiveTitle =
      wordTokens(trackOnly).length >= 2 || trackOnly.runes.length >= 10;
  if (seed.source == 'soundcloud' &&
      seedQ.artist.isNotEmpty &&
      looksLikeUploader(seedQ.artist) &&
      distinctiveTitle) {
    final fbLists = await Future.wait([
      runDeezer(trackOnly, true),
      runItunes(trackOnly, preferCyr ? 'RU' : 'US', true),
    ]);
    return mergeBridgeCandidatesClient(
      [...fbLists[0], ...fbLists[1]],
      preferCyrillic: preferCyr,
    );
  }
  return const [];
}

Future<ClientCatalogAlbum?> _fetchDeezerCatalogAlbumById(
  int did, {
  void Function(Object err)? onTransientError,
}) async {
  final j = await _catalogGetJson(
    Uri.https('api.deezer.com', '/album/$did'),
    onTransientError: onTransientError,
  );
  if (j == null || j.containsKey('error')) return null;

  // Deezer's `/album/{id}` inline `tracks.data` truncates at 25 tracks!
  // Fetch `/album/{id}/tracks?limit=200` whenever the album has >25 tracks
  // (e.g. Kanye West — Donda Deluxe, 32 tracks) so Client-First matches server.
  final nbTracks = (j['nb_tracks'] as num?)?.toInt() ?? 0;
  final inlineTracks = (j['tracks'] as Map?)?['data'];
  final inlineCount = inlineTracks is List ? inlineTracks.length : 0;
  if (nbTracks > inlineCount || (inlineCount >= 25 && nbTracks == 0)) {
    final trJson = await _catalogGetJson(
      Uri.https('api.deezer.com', '/album/$did/tracks', const {'limit': '200'}),
      onTransientError: onTransientError,
    );
    final fullList = trJson?['data'];
    if (fullList is List && fullList.length > inlineCount) {
      final merged = Map<String, dynamic>.from(j)
        ..['tracks'] = <String, dynamic>{'data': fullList};
      return parseDeezerAlbumJsonClient(did, merged);
    }
  }
  return parseDeezerAlbumJsonClient(did, j);
}

Future<ClientCatalogAlbum?> _fetchCatalogAlbum(
  ClientBridgeCandidate cand, {
  required bool preferCyrillic,
  void Function(Object err)? onTransientError,
}) async {
  Future<ClientCatalogAlbum?> fetchDz() async {
    final did = cand.deezerAlbumId;
    if (did == null) return null;
    return _fetchDeezerCatalogAlbumById(
      did,
      onTransientError: onTransientError,
    );
  }

  Future<ClientCatalogAlbum?> fetchIt() async {
    final cid = cand.itunesCollectionId;
    if (cid == null) return null;
    return _fetchItunesCatalogAlbumById(
      cid,
      preferredCountry: cand.itunesCountry ?? (preferCyrillic ? 'RU' : 'US'),
      onTransientError: onTransientError,
    );
  }

  final preferItunesFirst = cand.itunesCollectionId != null &&
      (!preferCyrillic ||
          cand.itunesCountry == 'RU' ||
          cand.deezerAlbumId == null);
  if (preferItunesFirst) {
    return (await fetchIt()) ?? (await fetchDz());
  }
  return (await fetchDz()) ?? (await fetchIt());
}

Future<List<Track>> _localSearch(String query, String source) async {
  try {
    final fn = debugClientAlbumSearch ??
        (String q, String src) => searchIn(query: q, source: src);
    return await fn(query, source).timeout(_kAlbumTrackMatchTimeout);
  } catch (_) {
    return const [];
  }
}

(String parsedArtist, String parsedTitle)? _splitEmbeddedArtistTitle(
  String rawTitle,
) {
  final trimmed = rawTitle.trim();
  final m = RegExp(r'^(.+?)(?:\s+-\s+|\s*[–—―]\s*)(.+)$').firstMatch(trimmed);
  if (m == null) return null;
  final lhs = cleanArtistRaw(m.group(1) ?? '');
  final rhs = (m.group(2) ?? '').trim();
  if (lhs.isEmpty || rhs.isEmpty || lhs.length > 80) return null;
  final rhsLow = foldYo(rhs.toLowerCase());
  const suffixStarts = [
    'official',
    'remaster',
    'live',
    'radio edit',
    'acoustic',
    'remix',
    'rmx',
    'ремикс',
    'slowed',
    'sped up',
    'speed up',
    'instrumental',
    'минус',
    'karaoke',
    'караоке',
    'cover',
    'кавер',
    'bonus',
    'deluxe',
    'single version',
    'album version',
  ];
  for (final suf in suffixStarts) {
    if (rhsLow.startsWith(suf)) return null;
  }
  return (lhs, rhs);
}

bool _hasDisallowedPlayableNoise(
  ClientCatalogTrack ct,
  CleanedTrackQuery ctQ,
  Track cand,
) {
  final ctToks = wordTokens(ct.title).toSet();
  final ctArtistToks = wordTokens(ct.artist).toSet();
  final candTitleToks = wordTokens(cand.title);
  final candArtistToks = wordTokens(cand.artist);

  if (ctQ.speed == CatalogSpeedHint.none &&
      detectSpeedInText(cand.title) != CatalogSpeedHint.none) {
    return true;
  }

  const hardNoise = [
    'karaoke',
    'караоке',
    'cover',
    'кавер',
    '8d',
    'tribute',
    'lullaby',
    'ringtone',
  ];
  for (final w in hardNoise) {
    if (!ctToks.contains(w) &&
        !ctArtistToks.contains(w) &&
        (candTitleToks.contains(w) || candArtistToks.contains(w))) {
      return true;
    }
  }

  const softNoise = [
    'remix',
    'rmx',
    'ремикс',
    'instrumental',
    'минус',
    'минусовка',
    'slowed',
    'reverb',
    'nightcore',
    'daycore',
    'spedup',
    'speedup',
  ];
  for (final w in softNoise) {
    if (!ctToks.contains(w) && candTitleToks.contains(w)) {
      return true;
    }
  }

  if (structuralPenalty(ctQ.structural, cand.title) == null) {
    return true;
  }
  return false;
}

double? _scorePlayableMatch(ClientCatalogTrack ct, Track cand) {
  final ctQ = analyzeTrackQuery(ct.title, ct.artist);
  final candDur = cand.durationSec > 0 ? cand.durationSec : null;
  if (ct.durationSec != null &&
      ct.durationSec! >= 90.0 &&
      candDur != null &&
      candDur < 45.0) {
    return null;
  }
  if (_hasDisallowedPlayableNoise(ct, ctQ, cand)) {
    return null;
  }

  double? best = scoreAlbumSongCandidate(
    ctQ,
    ct.title,
    ct.durationSec,
    cand.title,
    cand.artist,
    candDur,
  );

  // Fan reuploads on SoundCloud/YouTube commonly embed "Artist - Track" /
  // "Artist — Track" in `cand.title` while `cand.artist` is the uploader
  // handle (e.g. "etoroma", "Anna Bonnie"). Score embedded `(parsedArtist,
  // parsedTitle)` and take `max(rawScore, parsedScore)` while preserving
  // duration tolerance and raw noise penalties.
  final embedded = _splitEmbeddedArtistTitle(cand.title);
  if (embedded != null) {
    final (parsedArtist, parsedTitle) = embedded;
    final parsedSc = scoreAlbumSongCandidate(
      ctQ,
      ct.title,
      ct.durationSec,
      parsedTitle,
      parsedArtist,
      candDur,
    );
    if (parsedSc != null) {
      final rawPen = albumNoisePenalty(ct.title, cand.title, cand.artist);
      final parsedPen = albumNoisePenalty(ct.title, parsedTitle, parsedArtist);
      final extraPen = math.max(0.0, rawPen - parsedPen);
      final adjusted = parsedSc - extraPen;
      final minTotal = ctQ.artist.isEmpty ? 1.25 : 1.10;
      if (adjusted >= minTotal && (best == null || adjusted > best)) {
        best = adjusted;
      }
    }
  }

  if (best == null) return null;
  return best + (cand.source == 'youtube' ? 0.04 : 0.0);
}

@visibleForTesting
double? scorePlayableMatch(ClientCatalogTrack ct, Track cand) =>
    _scorePlayableMatch(ct, cand);

(double, Track)? _pickBestPlayable(
  ClientCatalogTrack ct,
  List<Track> pool,
  double minScore,
) {
  (double, Track)? best;
  for (final cand in pool) {
    final sc = _scorePlayableMatch(ct, cand);
    if (sc == null || sc < minScore) continue;
    if (best == null || sc > best.$1) {
      best = (sc, cand);
    }
  }
  return best;
}

Track _polishAssembledTrack(
  ClientCatalogTrack ct,
  Track matched,
  String? albumArtwork,
) {
  final dur = matched.durationSec > 0
      ? matched.durationSec
      : (ct.durationSec ?? 0.0);
  final art = (albumArtwork != null && isAllowedCatalogArtUrl(albumArtwork))
      ? albumArtwork
      : matched.artwork;
  return Track(
    source: matched.source,
    id: matched.id,
    title: ct.title,
    artist: ct.artist.trim().isNotEmpty ? ct.artist : matched.artist,
    artwork: art,
    durationSec: dur,
    url: matched.url,
  );
}

Track? _trackMatchCacheGet(String artist, String title, int nowMs) {
  final key = '${normName(artist)}|${normName(title)}';
  if (key == '|') return null;
  final hit = _localTrackMatchCache[key];
  if (hit == null) return null;
  if (nowMs - hit.$2 > _kAlbumDiskTtlMs) {
    _localTrackMatchCache.remove(key);
    return null;
  }
  return hit.$1;
}

void _trackMatchCachePut(String artist, String title, Track t, int nowMs) {
  final key = '${normName(artist)}|${normName(title)}';
  if (key == '|') return;
  _localTrackMatchCache.remove(key);
  while (_localTrackMatchCache.length >= _kMaxTrackMatchEntries) {
    _localTrackMatchCache.remove(_localTrackMatchCache.keys.first);
  }
  _localTrackMatchCache[key] = (t, nowMs);
}

bool _isPlayableSeed(Track seed) {
  if (seed.url.isEmpty || seed.id.isEmpty) return false;
  return seed.source == 'youtube' ||
      seed.source == 'soundcloud' ||
      seed.source == 'bandcamp';
}

String _catalogSourcePrefix(String catalogSource) =>
    switch (catalogSource.trim().toLowerCase()) {
      'deezer' => 'dz',
      'itunes' => 'it',
      'yandex' => 'ym',
      'spotify' => 'sp',
      'custom' => 'cu',
      'youtube' || 'ytm' => 'yt',
      _ => 'ca',
    };

String _sanitizeCatalogIdSeg(String raw, {int maxLen = 64}) {
  final clean = raw.replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '');
  if (clean.isEmpty) return '0';
  return clean.length > maxLen ? clean.substring(0, maxLen) : clean;
}

/// Builds a deterministic, strictly validated `source == 'catalog'` track ID
/// matching `^[a-z]{2}:[A-Za-z0-9_:-]{1,96}$`.
String _makeCatalogTrackId(
  ClientCatalogAlbum cat,
  ClientCatalogTrack ct,
  int trackIndex,
) {
  final prefix = _catalogSourcePrefix(cat.catalogSource);
  final rawTid = ct.catalogTrackId?.trim() ?? '';
  if (rawTid.isNotEmpty) {
    final cleanTid = _sanitizeCatalogIdSeg(rawTid, maxLen: 88);
    if (cleanTid.isNotEmpty && cleanTid != '0') {
      final candidate = '$prefix:$cleanTid';
      if (isValidCatalogTrackId(candidate)) return candidate;
    }
  }
  final cleanAid = _sanitizeCatalogIdSeg(
    cat.catalogId.isNotEmpty ? cat.catalogId : normName(cat.title),
    maxLen: 72,
  );
  final candidate = '$prefix:$cleanAid:$trackIndex';
  if (isValidCatalogTrackId(candidate)) return candidate;
  return '$prefix:alb:$trackIndex';
}

Future<Track?> _buildCatalogFallbackTrack(
  ClientCatalogAlbum cat,
  ClientCatalogTrack ct,
  int trackIndex,
) {
  final catalogId = _makeCatalogTrackId(cat, ct, trackIndex);
  final effArtist = ct.artist.trim().isNotEmpty ? ct.artist.trim() : cat.artist;
  final effArt =
      (cat.artwork != null && isAllowedCatalogArtUrl(cat.artwork))
          ? cat.artwork
          : null;
  return _buildNativeTrack(
    source: 'catalog',
    id: catalogId,
    title: ct.title,
    artist: effArtist,
    artwork: effArt,
    durationSec: ct.durationSec ?? 0.0,
  );
}

/// Assembles a Catalog-First playable [AlbumData] from a [ClientCatalogAlbum]
/// (iTunes, Deezer, Yandex, or Custom) using on-device local provider search:
/// - Keeps 100% of catalog tracks (up to 200) in exact album order.
/// - Matched tracks receive native `youtube`/`soundcloud` IDs.
/// - Every unmatched track stays playable as `source: 'catalog'` with full
///   `title`, `artist`, `durationSec`, `artwork` (ZERO dropped tracks!).
@visibleForTesting
Future<AlbumData?> assembleCatalogAlbumLocally(
  ClientCatalogAlbum cat,
  Track seed, {
  bool Function()? isCancelled,
  List<int>? catalogIndexOffsets,
}) async {
  if (cat.tracks.isEmpty) return null;

  final seedClean = cleanLyricPart(seed.title);
  final seedCore = cleanCoreTitle(seed.title);
  int? findSeedIdx(List<ClientCatalogTrack> list) {
    int? bestIdx;
    var bestSc = 0.0;
    for (var i = 0; i < list.length; i++) {
      final ct = list[i];
      final sc = math.max(
        crossScriptSim(cleanLyricPart(ct.title), seedClean),
        crossScriptSim(cleanCoreTitle(ct.title), seedCore) * 0.96,
      );
      if (sc > bestSc) {
        bestSc = sc;
        bestIdx = i;
      }
    }
    return bestSc >= 0.72 ? bestIdx : null;
  }

  final rawSeedIdx = findSeedIdx(cat.tracks);
  var start = 0;
  List<ClientCatalogTrack> window;
  if (cat.tracks.length <= _kAlbumAssembleMaxTracks) {
    window = cat.tracks;
  } else {
    if (rawSeedIdx != null && rawSeedIdx >= _kAlbumAssembleMaxTracks) {
      start = math.min(
        math.max(0, rawSeedIdx - _kAlbumAssembleMaxTracks ~/ 2),
        cat.tracks.length - _kAlbumAssembleMaxTracks,
      );
    }
    window = cat.tracks.sublist(start, start + _kAlbumAssembleMaxTracks);
  }
  final winSeedIdx = findSeedIdx(window);
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final slots = List<Track?>.filled(window.length, null);

  // 1. Check in-memory track match cache.
  for (var i = 0; i < window.length; i++) {
    final cached = _trackMatchCacheGet(window[i].artist, window[i].title, nowMs);
    if (cached != null) {
      slots[i] = _polishAssembledTrack(window[i], cached, cat.artwork);
    }
  }

  // 2. Single-track release with already-playable seed needs 0 extra searches!
  if (window.length == 1 && slots[0] == null && _isPlayableSeed(seed)) {
    slots[0] = _polishAssembledTrack(window[0], seed, cat.artwork);
  }

  final missingCount = slots.where((s) => s == null).length;
  if (missingCount > 0) {
    var timedOut = false;
    bool stop() => timedOut || (isCancelled?.call() ?? false);

    Future<void> runAssembly() async {
      if (stop()) return;
      // 3. One bulk SoundCloud search for the album.
      var bulkPool = <Track>[];
      if (missingCount >= 2) {
        final bulkQ = '${cat.artist} ${cat.title}'.trim();
        if (bulkQ.isNotEmpty) {
          bulkPool = await _localSearch(bulkQ, 'soundcloud');
          if (stop()) return;
        }
      }
      for (var i = 0; i < window.length; i++) {
        if (slots[i] != null) continue;
        final hit = _pickBestPlayable(window[i], bulkPool, 1.75);
        if (hit != null) {
          _trackMatchCachePut(window[i].artist, window[i].title, hit.$2, nowMs);
          slots[i] = _polishAssembledTrack(window[i], hit.$2, cat.artwork);
        }
      }

      // 4. Bounded concurrent per-track resolution (SoundCloud first, YouTube fallback).
      final todo = <int>[
        for (var i = 0; i < window.length; i++)
          if (slots[i] == null && !(i == winSeedIdx && _isPlayableSeed(seed))) i,
      ];
      if (todo.isEmpty) return;

      var cursor = 0;
      Future<void> worker() async {
        while (!stop()) {
          if (cursor >= todo.length) return;
          final idx = todo[cursor++];
          final ct = window[idx];
          final q = '${ct.artist} ${ct.title}'.trim();
          if (q.isEmpty) continue;

          final scList = await _localSearch(q, 'soundcloud');
          if (stop()) return;
          var best = _pickBestPlayable(ct, scList, 1.15);
          final bulkHit = _pickBestPlayable(ct, bulkPool, 1.20);
          if (bulkHit != null && (best == null || bulkHit.$1 > best.$1)) {
            best = bulkHit;
          }
          if (best == null || best.$1 < 1.48) {
            final ytList = await _localSearch(q, 'youtube');
            if (stop()) return;
            final ytHit = _pickBestPlayable(ct, ytList, 1.15);
            if (ytHit != null && (best == null || ytHit.$1 > best.$1)) {
              best = ytHit;
            }
          }
          if (stop()) return;
          if (best != null) {
            _trackMatchCachePut(ct.artist, ct.title, best.$2, nowMs);
            slots[idx] = _polishAssembledTrack(ct, best.$2, cat.artwork);
          }
        }
      }

      final workers = math.min(_kAlbumAssembleConcurrency, todo.length);
      await Future.wait([for (var w = 0; w < workers; w++) worker()]);
    }

    try {
      await runAssembly().timeout(_kAlbumAssembleBudget);
    } catch (_) {
    } finally {
      timedOut = true;
    }
  }

  // 5. Pin the seed track into its official slot if still missing.
  if (winSeedIdx != null && slots[winSeedIdx] == null && _isPlayableSeed(seed)) {
    slots[winSeedIdx] = _polishAssembledTrack(window[winSeedIdx], seed, cat.artwork);
  }

  // 6. Catalog-First guarantee: every remaining unmatched track stays in exact
  //    album order as a lazily-resolved `source: 'catalog'` track (0 dropped!).
  final fallbackFutures = <Future<void>>[];
  for (var i = 0; i < window.length; i++) {
    if (slots[i] != null) continue;
    final slotIdx = i;
    final origIdx = (catalogIndexOffsets != null && slotIdx < catalogIndexOffsets.length)
        ? catalogIndexOffsets[slotIdx]
        : (start + slotIdx);
    fallbackFutures.add(() async {
      final fb = await _buildCatalogFallbackTrack(cat, window[slotIdx], origIdx);
      if (fb != null) slots[slotIdx] = fb;
    }());
  }
  if (fallbackFutures.isNotEmpty) {
    await Future.wait(fallbackFutures);
  }

  final tracks = <Track>[];
  final seen = <String>{};
  for (var i = 0; i < slots.length; i++) {
    final t = slots[i];
    if (t == null) continue;
    if (seen.add('${t.source}:${t.id}')) {
      tracks.add(t);
    } else if (t.source != 'catalog') {
      // Duplicate native match on two distinct catalog tracks: keep the slot
      // intact as a distinct catalog track rather than silently dropping it.
      final origIdx = (catalogIndexOffsets != null && i < catalogIndexOffsets.length)
          ? catalogIndexOffsets[i]
          : (start + i);
      final fb = await _buildCatalogFallbackTrack(cat, window[i], origIdx);
      if (fb != null && seen.add('${fb.source}:${fb.id}')) {
        tracks.add(fb);
      }
    }
  }
  if (tracks.isEmpty) return null;
  final seedIndex = computeSeedTrackIndex(tracks, seed);

  final ytCount = tracks.where((t) => t.source == 'youtube').length;
  final scCount = tracks.where((t) => t.source == 'soundcloud').length;
  final dominantSource = ytCount > scCount
      ? 'youtube'
      : (scCount > 0 ? 'soundcloud' : tracks.first.source);

  return AlbumData(
    id: '${cat.catalogSource}:${cat.catalogId}',
    source: dominantSource,
    title: cat.title,
    artist: cat.artist.isNotEmpty ? cat.artist : seed.artist,
    artwork: cat.artwork ?? tracks.first.artwork ?? seed.artwork,
    year: cat.year,
    kind: cat.kind,
    tracks: tracks,
    seedIndex: seedIndex,
    expectedTrackCount: cat.tracks.length,
  );
}

Future<AlbumData?> _ytmBrowseAlbum(String browseId, Track seed) async {
  if (!_validYtmAlbumId(browseId)) return null;
  final page = await _ytmPost('browse', {'browseId': browseId});
  if (page == null) return null;
  return parseYtmAlbumBrowseClient(browseId, page, seed);
}

Future<AlbumData?> _ytmTier1Album(Track seed) async {
  if (seed.source != 'youtube' || !_validYoutubeVideoId(seed.id)) return null;
  final next = await _ytmPost('next', {
    'videoId': seed.id,
    'isAudioOnly': true,
  });
  if (next == null) return null;
  final panels = <dynamic>[];
  _findAllWithKey(next, 'playlistPanelVideoRenderer', panels);
  Map? target;
  for (final p in panels) {
    if (p is Map && p['videoId'] == seed.id) {
      target = p;
      break;
    }
  }
  target ??= panels.isNotEmpty && panels.first is Map ? panels.first as Map : null;
  final bid = _extractMprebFromNode(target ?? next);
  if (bid == null) return null;
  return _ytmBrowseAlbum(bid, seed);
}

Future<AlbumData?> _ytmTier2SearchAlbum(
  CleanedTrackQuery seedQ,
  Track seed,
) async {
  final q = '${seedQ.artist} ${seedQ.track}'.trim();
  if (q.isEmpty) return null;
  final j = await _ytmPost('search', {
    'query': q,
    'params': 'EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D',
  });
  if (j == null) return null;
  final rows = <dynamic>[];
  _findAllWithKey(j, 'musicResponsiveListItemRenderer', rows);
  final seedDur = seed.durationSec > 0 ? seed.durationSec : null;
  final scored = <(double, String?, String)>[];

  for (final row in rows) {
    if (row is! Map) continue;
    final vid = _firstWithKey(row, 'videoId');
    if (vid is! String || !_validYoutubeVideoId(vid)) continue;
    final flexCols = <String>[
      for (final c in (row['flexColumns'] as List? ?? const []))
        if (_ytRunsText(c) != null) _ytRunsText(c)!.trim(),
    ];
    if (flexCols.isEmpty || flexCols.first.isEmpty) continue;
    final title = flexCols.first;
    final sub = flexCols.length > 1 ? flexCols[1] : '';
    final artist = sub
        .split(RegExp(r'[•·]'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty && !_looksLikeYtMeta(p))
        .join(', ');
    double? dur;
    for (final p in sub.split(RegExp(r'[•·]')).reversed) {
      dur = parseClockDuration(p);
      if (dur != null) break;
    }
    final sc = scoreAlbumSongCandidate(
      seedQ,
      seed.title,
      seedDur,
      title,
      artist,
      dur,
    );
    if (sc == null) continue;
    final bid = _extractMprebFromNode(row);
    if (bid == null && seed.source == 'youtube' && vid == seed.id) continue;
    scored.add((sc + (bid != null ? 0.08 : 0.0), bid, vid));
  }
  scored.sort((a, b) => b.$1.compareTo(a.$1));

  final seenBids = <String>{};
  for (final item in scored.take(2)) {
    final bid = item.$2;
    if (bid != null) {
      if (!seenBids.add(bid)) continue;
      final alb = await _ytmBrowseAlbum(bid, seed);
      if (alb != null) return alb;
    } else {
      final alb = await _ytmTier1Album(
        Track(
          source: 'youtube',
          id: item.$3,
          title: seed.title,
          artist: seed.artist,
          artwork: seed.artwork,
          durationSec: seed.durationSec,
          url: seed.url,
        ),
      );
      if (alb != null) return alb;
    }
  }
  return null;
}

Future<AlbumData?> _ytmBridgeResolveOne(
  ClientBridgeCandidate cand,
  CleanedTrackQuery seedQ,
  Track seed,
) async {
  final cleanAlb = cleanBridgeAlbumTitle(cand.albumTitle);
  final primaryArtist =
      (hasCyrillic(seedQ.artist) && !hasCyrillic(cand.artist))
          ? seedQ.artist
          : cand.artist;
  final albumQ = '$primaryArtist $cleanAlb'.trim();
  if (albumQ.isEmpty) return null;

  final found = await _ytmPost('search', {
    'query': albumQ,
    'params': 'EgWKAQIYAWoKEAkQAxAEEAoQBQ%3D%3D',
  });
  if (found == null) return null;

  final rows = <dynamic>[];
  _findAllWithKey(found, 'musicResponsiveListItemRenderer', rows);
  final ranked = <(double, String)>[];
  for (final row in rows) {
    if (row is! Map) continue;
    final bid = _extractMprebFromNode(row);
    if (bid == null) continue;
    final flexCols = <String>[
      for (final c in (row['flexColumns'] as List? ?? const []))
        if (_ytRunsText(c) != null) _ytRunsText(c)!.trim(),
    ];
    final rowTitle = flexCols.isNotEmpty ? flexCols[0] : '';
    final rowSub = flexCols.length > 1 ? flexCols[1] : '';
    final albSim = math.max(
      crossScriptSim(cleanBridgeAlbumTitle(rowTitle), cleanAlb),
      crossScriptSim(rowTitle, cand.albumTitle),
    );
    if (albSim < 0.62) continue;
    final subArtist = rowSub
        .split(RegExp(r'[•·]'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty && !_looksLikeYtMeta(p))
        .join(', ');
    final arSim = math.max(
      scoreSingleAgainstEntities(cand.artist, subArtist),
      scoreArtistMatch(seedQ, subArtist),
    );
    if (cand.artist.isNotEmpty && arSim < 0.55) continue;
    ranked.add((albSim * 1.4 + arSim, bid));
  }
  ranked.sort((a, b) => b.$1.compareTo(a.$1));

  final seenBids = <String>{};
  for (final (_, bid) in ranked) {
    if (!seenBids.add(bid)) continue;
    final alb = await _ytmBrowseAlbum(bid, seed);
    if (alb != null) {
      final hasSeed = computeSeedTrackIndex(alb.tracks, seed) != null;
      final albSim = crossScriptSim(cleanBridgeAlbumTitle(alb.title), cleanAlb);
      final arSim = math.max(
        scoreSingleAgainstEntities(cand.artist, alb.artist),
        scoreArtistMatch(seedQ, alb.artist),
      );
      final artistOk = cand.artist.isEmpty || arSim >= 0.72;
      final albumOk = hasSeed ||
          (albSim >= 0.92 && arSim >= 0.90 && alb.tracks.length >= 2);
      if (artistOk && albumOk) {
        return alb;
      }
    }
    if (seenBids.length >= 2) break;
  }
  return null;
}

Future<AlbumData?> _assembleFromCandidates(
  List<ClientBridgeCandidate> candidates,
  Track seed, {
  required bool preferCyrillic,
  bool Function()? isCancelled,
  void Function(Object err)? onTransientError,
}) async {
  for (final cand in candidates.take(2)) {
    if (isCancelled?.call() ?? false) return null;
    final cat = await _fetchCatalogAlbum(
      cand,
      preferCyrillic: preferCyrillic,
      onTransientError: onTransientError,
    );
    if (isCancelled?.call() ?? false) return null;
    if (cat != null) {
      final assembled = await assembleCatalogAlbumLocally(
        cat,
        seed,
        isCancelled: isCancelled,
      );
      if (assembled != null) return assembled;
    }
  }
  return null;
}

Future<AlbumData?> _resolveBridgeCandidates(
  List<ClientBridgeCandidate> candidates,
  CleanedTrackQuery seedQ,
  Track seed, {
  void Function(Object err)? onTransientError,
}) async {
  if (candidates.isEmpty) return null;
  final preferCyr = hasCyrillic(seedQ.artist) || hasCyrillic(seed.title);

  // Give native YTM Albums browse a 1500ms head-start:
  // - Fast YTM hit -> 0 extra local track searches
  // - Fast YTM miss -> immediately assemble from iTunes / Deezer
  // - Slow/blocked YTM -> launch direct iTunes / Deezer assembly in parallel!
  final ytFuture = _ytmBridgeResolveOne(candidates.first, seedQ, seed)
      .timeout(_kAlbumBridgeYtmBudget, onTimeout: () => null);

  var ytDone = false;
  AlbumData? ytResult;
  final ytTracked = ytFuture.then((v) {
    ytDone = true;
    ytResult = v;
    return v;
  });

  await Future.any<void>([
    ytTracked.then((_) {}),
    Future<void>.delayed(const Duration(milliseconds: 1500)),
  ]);

  if (ytDone) {
    if (ytResult != null) return ytResult;
    return _assembleFromCandidates(
      candidates,
      seed,
      preferCyrillic: preferCyr,
      onTransientError: onTransientError,
    );
  }

  final completer = Completer<AlbumData?>();
  final asmFuture = _assembleFromCandidates(
    candidates,
    seed,
    preferCyrillic: preferCyr,
    isCancelled: () => completer.isCompleted,
    onTransientError: onTransientError,
  );

  var remaining = 2;
  void handle(AlbumData? res) {
    if (completer.isCompleted) return;
    if (res != null) {
      completer.complete(res);
      return;
    }
    remaining--;
    if (remaining <= 0) completer.complete(null);
  }

  unawaited(ytTracked.then(handle, onError: (_) => handle(null)));
  unawaited(asmFuture.then(handle, onError: (_) => handle(null)));
  return completer.future;
}

/// Top-level Client-First Album Resolver (Variant A):
/// resolves albums directly on-device (YTM + iTunes + Deezer + local Rust search)
/// with 24h persistent disk cache and zero server traffic.
Future<AlbumData?> resolveAlbumLocally(
  Track seed, {
  bool forceRefresh = false,
  Duration timeout = const Duration(seconds: 12),
}) async {
  if (kIsWeb) return null;
  if (seed.title.trim().isEmpty && seed.id.trim().isEmpty) return null;

  if (!forceRefresh) {
    final diskHit = await _readDiskAlbumCache(seed);
    if (diskHit != null) return diskHit;
  }

  Object? transientError;
  void noteTransient(Object err) {
    transientError ??= err;
  }

  Future<AlbumData?> run() async {
    final seedQ = analyzeTrackQuery(seed.title, seed.artist);
    AlbumData? singleFallback;

    // Pre-warm iTunes + Deezer catalog discovery immediately in parallel.
    final bridgeCandsFut = _discoverBridgeCandidates(
      seedQ,
      seed,
      onTransientError: noteTransient,
    );

    // Tier 1: Direct YouTube Music `next` -> `MPREb_` -> `browse`.
    if (seed.source == 'youtube' && _validYoutubeVideoId(seed.id)) {
      final t1 = await _ytmTier1Album(seed);
      if (t1 != null) {
        if (t1.tracks.length > 2) return t1;
        singleFallback = t1;
      }
    }

    // Tier 2 + Tier 4 race: YTM Songs vs iTunes/Deezer bridge (upgrading 1-2 track singles).
    final ytT2Fut = _ytmTier2SearchAlbum(seedQ, seed);
    final brFut = bridgeCandsFut.then(
      (cands) => _resolveBridgeCandidates(
        cands,
        seedQ,
        seed,
        onTransientError: noteTransient,
      ),
    );

    final completer = Completer<AlbumData?>();
    var remaining = 2;
    void onCandidate(AlbumData? alb) {
      if (completer.isCompleted) return;
      if (alb != null) {
        if (alb.tracks.length > 2) {
          completer.complete(alb);
          return;
        }
        if (singleFallback == null ||
            alb.tracks.length > singleFallback!.tracks.length) {
          singleFallback = alb;
        }
      }
      remaining--;
      if (remaining <= 0) completer.complete(singleFallback);
    }

    unawaited(ytT2Fut.then(onCandidate, onError: (_) => onCandidate(null)));
    unawaited(brFut.then(onCandidate, onError: (_) => onCandidate(null)));
    return completer.future;
  }

  AlbumData? resolved;
  try {
    resolved = await run().timeout(timeout, onTimeout: () {
      noteTransient(TimeoutException('resolveAlbumLocally timed out', timeout));
      return null;
    });
  } catch (e) {
    noteTransient(e);
    resolved = null;
  }

  if (resolved != null && resolved.tracks.isNotEmpty) {
    await _writeDiskAlbumCache(seed, resolved);
    return resolved;
  }
  // Rethrow transient network/rate-limit errors (e.g. offline SocketException
  // or iTunes HTTP 403) so `album_page.dart`'s 250ms retry loop runs instead
  // of negative-caching an offline miss!
  if (transientError != null) {
    throw transientError!;
  }
  return null;
}

// ───────────────────────── Custom Curated Albums & Artist Discography

/// Summary card of an artist's album (either curated in Poly Music's custom
/// albums API or fetched directly from Deezer / iTunes official discography).
class ArtistAlbumSummary {
  const ArtistAlbumSummary({
    required this.id,
    required this.source,
    required this.catalogId,
    required this.title,
    required this.artist,
    this.artwork,
    this.year,
    this.kind = 'album',
    this.trackCount,
    this.custom = false,
    this.rawPayload,
  });

  /// Stable unique ID, e.g. `custom_...`, `deezer:850153162`, `itunes:12345`.
  final String id;

  /// `'custom' | 'deezer' | 'itunes'`
  final String source;

  /// Numeric catalog ID for `'deezer'` / `'itunes'`, or custom album ID.
  final String catalogId;
  final String title;
  final String artist;
  final String? artwork;
  final int? year;

  /// `'album' | 'ep' | 'single'`
  final String kind;
  final int? trackCount;
  final bool custom;

  /// Optional full custom album JSON payload (avoids an extra round-trip).
  final Map<String, dynamic>? rawPayload;

  Track toSyntheticSeedTrack() => Track(
        source: '',
        id: '',
        title: title,
        artist: artist,
        artwork: artwork,
        durationSec: 0,
        url: '',
      );

  static ArtistAlbumSummary? fromJson(Map<String, dynamic> j) {
    final title = (j['title'] as String? ?? '').trim();
    if (title.isEmpty) return null;
    final id = (j['id'] as String? ?? '').trim();
    final source = (j['source'] as String? ?? 'custom').trim().toLowerCase();
    var catalogId = (j['catalog_id'] ?? j['catalogId'] ?? '').toString().trim();
    if (catalogId.isEmpty && id.isNotEmpty) {
      final prefix = '$source:';
      catalogId = (source != 'custom' && id.toLowerCase().startsWith(prefix))
          ? id.substring(prefix.length).trim()
          : id;
    }
    final artist = (j['artist'] as String? ?? '').trim();
    final rawArt = (j['artwork'] as String?)?.trim();
    final artwork = (rawArt != null && rawArt.isNotEmpty) ? rawArt : null;
    final yearRaw = j['year'];
    final int? year = yearRaw is num
        ? (yearRaw.toInt() > 0 ? yearRaw.toInt() : null)
        : int.tryParse('$yearRaw');
    final rawKind = (j['kind'] as String? ?? 'album').trim().toLowerCase();
    final kind = (rawKind == 'ep' || rawKind == 'single') ? rawKind : 'album';
    final rawTracks = j['tracks'];
    final tcRaw = (j['track_count'] as num?)?.toInt() ??
        (rawTracks is List ? rawTracks.length : null);
    final custom = j['custom'] == true || source == 'custom';
    final effectiveId = id.isNotEmpty
        ? id
        : (catalogId.isNotEmpty ? '$source:$catalogId' : '$source:${normName(title)}');
    return ArtistAlbumSummary(
      id: effectiveId,
      source: source.isEmpty ? 'custom' : source,
      catalogId: catalogId.isNotEmpty ? catalogId : effectiveId,
      title: title,
      artist: artist,
      artwork: artwork,
      year: year,
      kind: kind,
      trackCount: tcRaw,
      custom: custom,
      rawPayload: (rawTracks is List && rawTracks.isNotEmpty)
          ? Map<String, dynamic>.from(j)
          : null,
    );
  }
}

const int _kArtistAlbumsCacheTtlMs = 30 * 60 * 1000;
const int _kArtistAlbumsCacheMaxEntries = 64;
final LinkedHashMap<String, (List<ArtistAlbumSummary>, int)> _artistAlbumsMemCache =
    LinkedHashMap<String, (List<ArtistAlbumSummary>, int)>();

bool _isFlutterTestEnv() {
  if (!kIsWeb) {
    try {
      if (Platform.environment.containsKey('FLUTTER_TEST')) return true;
    } catch (_) {}
  }
  return false;
}

String _normArtistExactKey(String raw) => raw
    .trim()
    .toLowerCase()
    .replaceAll('ё', 'е')
    .replaceAll(RegExp(r'[^a-z0-9а-я]+'), '');

/// Turns a custom album JSON payload from `/api/albums/resolve` or `/api/albums/{id}`
/// into a playable [AlbumData], preserving pinned `(source, id)` tracks and
/// locally resolving any catalog-only tracks via [assembleCatalogAlbumLocally].
Future<AlbumData?> assembleCustomAlbumPayload(
  Map<String, dynamic> albumJson, {
  Track? seed,
}) async {
  final rawTracks = albumJson['tracks'];
  if (rawTracks is! List || rawTracks.isEmpty) return null;

  final title = (albumJson['title'] as String? ?? '').trim();
  if (title.isEmpty) return null;
  final artist = (albumJson['artist'] as String? ?? seed?.artist ?? '').trim();
  final rawArt = (albumJson['artwork'] as String?)?.trim();
  final artwork = (rawArt != null && rawArt.isNotEmpty) ? rawArt : seed?.artwork;
  final yearRaw = albumJson['year'];
  final int? year = yearRaw is num
      ? (yearRaw.toInt() > 0 ? yearRaw.toInt() : null)
      : int.tryParse('$yearRaw');
  final rawKind = (albumJson['kind'] as String? ?? 'album').trim().toLowerCase();
  final kind = (rawKind == 'ep' || rawKind == 'single') ? rawKind : 'album';
  final id = (albumJson['id'] as String? ?? '').trim();
  final rawSeedIdx = (albumJson['seed_index'] as num?)?.toInt();

  final pinnedSlots = <Track?>[];
  final catalogTracks = <ClientCatalogTrack>[];
  var unpinnedCount = 0;

  for (var i = 0; i < rawTracks.length; i++) {
    final item = rawTracks[i];
    if (item is! Map) continue;
    final m = Map<String, dynamic>.from(item);
    final tt = (m['title'] as String? ?? '').trim();
    if (tt.isEmpty) continue;
    final ta = (m['artist'] as String? ?? '').trim();
    final effArtist = ta.isNotEmpty ? ta : artist;
    final dur = (m['duration_sec'] as num?)?.toDouble() ??
        (m['duration'] as num?)?.toDouble() ??
        0.0;
    final src = (m['source'] as String? ?? '').trim();
    final tid = (m['id'] as String? ?? '').trim();
    final tart = (m['artwork'] as String?)?.trim();
    final effArt = (tart != null && tart.isNotEmpty) ? tart : artwork;

    catalogTracks.add(
      ClientCatalogTrack(
        title: tt,
        artist: effArtist,
        durationSec: dur > 0 ? dur : null,
      ),
    );

    Track? built;
    if (src.isNotEmpty && tid.isNotEmpty) {
      built = await _buildNativeTrack(
        source: src,
        id: tid,
        title: tt,
        artist: effArtist,
        artwork: effArt,
        durationSec: dur,
      );
    }
    pinnedSlots.add(built);
    if (built == null) {
      unpinnedCount++;
    }
  }

  if (catalogTracks.isEmpty) return null;

  // Fast path: all tracks already carry verified (source, id).
  if (unpinnedCount == 0) {
    final tracks = <Track>[for (final t in pinnedSlots) ?t];
    if (tracks.isEmpty) return null;
    final seedIndex = rawSeedIdx != null && rawSeedIdx >= 0 && rawSeedIdx < tracks.length
        ? rawSeedIdx
        : (seed != null ? computeSeedTrackIndex(tracks, seed) : null);
    return AlbumData(
      id: id.isNotEmpty ? id : 'custom:${normName(title)}',
      source: 'custom',
      title: title,
      artist: artist,
      artwork: artwork ?? tracks.first.artwork,
      year: year,
      kind: kind,
      tracks: tracks,
      seedIndex: seedIndex,
    );
  }

  // Preserve ALL pinned slots verbatim! Only resolve/catalog-wrap the unpinned
  // slots and merge everything back in exact original track order.
  final unpinnedCatalogTracks = <ClientCatalogTrack>[];
  final unpinnedSlotIndices = <int>[];
  for (var i = 0; i < catalogTracks.length; i++) {
    if (pinnedSlots[i] == null) {
      unpinnedCatalogTracks.add(catalogTracks[i]);
      unpinnedSlotIndices.add(i);
    }
  }

  final effectiveSeed = seed ??
      Track(
        source: '',
        id: '',
        title: unpinnedCatalogTracks.first.title,
        artist: artist,
        artwork: artwork,
        durationSec: unpinnedCatalogTracks.first.durationSec ?? 0.0,
        url: '',
      );
  final unpinnedCat = ClientCatalogAlbum(
    catalogSource: 'custom',
    catalogId: id.isNotEmpty ? id : normName(title),
    title: title,
    artist: artist,
    artwork: artwork,
    year: year,
    kind: kind,
    tracks: unpinnedCatalogTracks,
  );
  final assembledUnpinned = await assembleCatalogAlbumLocally(
    unpinnedCat,
    effectiveSeed,
    catalogIndexOffsets: unpinnedSlotIndices,
  );

  final mergedSlots = List<Track?>.of(pinnedSlots);
  if (assembledUnpinned != null) {
    for (var j = 0;
        j < unpinnedSlotIndices.length && j < assembledUnpinned.tracks.length;
        j++) {
      mergedSlots[unpinnedSlotIndices[j]] = assembledUnpinned.tracks[j];
    }
  }
  // Guarantee zero dropped tracks even if assembly returned null/short.
  for (var j = 0; j < unpinnedSlotIndices.length; j++) {
    final slotIdx = unpinnedSlotIndices[j];
    if (mergedSlots[slotIdx] == null) {
      mergedSlots[slotIdx] = await _buildCatalogFallbackTrack(
        unpinnedCat,
        unpinnedCatalogTracks[j],
        slotIdx,
      );
    }
  }

  final mergedTracks = <Track>[for (final t in mergedSlots) ?t];
  if (mergedTracks.isEmpty) return null;

  final finalSeedIndex = seed != null
      ? (computeSeedTrackIndex(mergedTracks, seed) ??
          (rawSeedIdx != null &&
                  rawSeedIdx >= 0 &&
                  rawSeedIdx < mergedTracks.length
              ? rawSeedIdx
              : null))
      : null;

  return AlbumData(
    id: id.isNotEmpty ? id : 'custom:${normName(title)}',
    source: 'custom',
    title: title,
    artist: artist.isNotEmpty ? artist : (assembledUnpinned?.artist ?? ''),
    artwork: artwork ?? mergedTracks.first.artwork,
    year: year ?? assembledUnpinned?.year,
    kind: kind,
    tracks: mergedTracks,
    seedIndex: finalSeedIndex,
    expectedTrackCount: catalogTracks.length,
  );
}

final RegExp _secondaryEditionRe = RegExp(
  r'\b(drumless|instrumental|demos?|live|remix(?:es)?|karaoke|lullaby|commentary|a\s*capp?ella|sped\s*up|slowed)\b',
  caseSensitive: false,
);
final RegExp _variantEditionRe = RegExp(
  r'\b(deluxe|expanded|anniversary|bonus|special|edition|remaster(?:ed)?|explicit)\b',
  caseSensitive: false,
);

bool _isSecondaryEditionTitle(String title) =>
    _secondaryEditionRe.hasMatch(title);

int _editionRankPenalty(String title) {
  if (_isSecondaryEditionTitle(title)) return 10;
  if (_variantEditionRe.hasMatch(title)) return 2;
  return 0;
}

int _compareAlbumSummariesForDedup(ArtistAlbumSummary a, ArtistAlbumSummary b) {
  final kr = _albumKindRank(a).compareTo(_albumKindRank(b));
  if (kr != 0) return kr;
  final ep = _editionRankPenalty(a.title).compareTo(_editionRankPenalty(b.title));
  if (ep != 0) return ep;
  final tc = (b.trackCount ?? 0).compareTo(a.trackCount ?? 0);
  if (tc != 0) return tc;
  return (b.year ?? 0).compareTo(a.year ?? 0);
}

Future<List<ArtistAlbumSummary>> _fetchDeezerArtistAlbumsClient(
  String artistName,
) async {
  final targetKey = _normArtistExactKey(artistName);
  if (targetKey.isEmpty) return const [];

  final searchJson = await _catalogGetJson(
    Uri.https('api.deezer.com', '/search/artist', {
      'q': artistName.trim(),
      'limit': '10',
    }),
  );
  final artists = (searchJson?['data'] as List?)?.whereType<Map>().toList() ?? const [];
  Map? bestArtist;
  var bestFans = -1;
  for (final item in artists) {
    final name = (item['name'] as String? ?? '').trim();
    final exact = _normArtistExactKey(name) == targetKey;
    final xscript = !exact && crossScriptSim(name, artistName) >= 0.92;
    if (!exact && !xscript) continue;
    final fans = (item['nb_fan'] as num?)?.toInt() ?? 0;
    if (bestArtist == null || fans > bestFans) {
      bestArtist = item;
      bestFans = fans;
    }
  }
  final artistId = (bestArtist?['id'] as num?)?.toInt();
  if (artistId == null) return const [];
  final canonicalArtist = (bestArtist?['name'] as String? ?? artistName).trim();

  final albumsJson = await _catalogGetJson(
    Uri.https('api.deezer.com', '/artist/$artistId/albums', {'limit': '100'}),
  );
  final list = <Map>[
    ...?((albumsJson?['data'] as List?)?.whereType<Map>()),
  ];
  final total = (albumsJson?['total'] as num?)?.toInt() ?? list.length;
  if (total > list.length && albumsJson?['next'] != null) {
    final page2 = await _catalogGetJson(
      Uri.https('api.deezer.com', '/artist/$artistId/albums', {
        'limit': '100',
        'index': '${list.length}',
      }),
    );
    list.addAll((page2?['data'] as List?)?.whereType<Map>() ?? const []);
  }

  // Collect ALL candidates and sort BEFORE dedup so a 1-track single never hides
  // a full studio LP with the same title and canonical LP beats Drumless/Remix.
  final rawCandidates = <ArtistAlbumSummary>[];
  for (final item in list) {
    final did = (item['id'] as num?)?.toInt();
    final title = (item['title'] as String? ?? '').trim();
    if (did == null || title.isEmpty) continue;
    final rtype = (item['record_type'] as String? ?? 'album').toLowerCase();
    if (rtype == 'compile') continue;
    final rawArt = (item['cover_xl'] ?? item['cover_big'] ?? item['cover_medium'] ?? '')
        .toString()
        .trim();
    final rdate = (item['release_date'] as String? ?? '').trim();
    final year = rdate.length >= 4 ? int.tryParse(rdate.substring(0, 4)) : null;
    final kind = switch (rtype) {
      'ep' => 'ep',
      'single' => 'single',
      _ => 'album',
    };
    rawCandidates.add(
      ArtistAlbumSummary(
        id: 'deezer:$did',
        source: 'deezer',
        catalogId: '$did',
        title: title,
        artist: canonicalArtist,
        artwork: rawArt.isNotEmpty ? rawArt : null,
        year: (year != null && year > 1900) ? year : null,
        kind: kind,
        custom: false,
      ),
    );
  }
  rawCandidates.sort(_compareAlbumSummariesForDedup);

  final out = <ArtistAlbumSummary>[];
  final seen = <String>{};
  for (final cand in rawCandidates) {
    final key = normName(cand.title);
    if (key.isEmpty || !seen.add(key)) continue;
    out.add(cand);
  }
  return out;
}

Future<List<ArtistAlbumSummary>> _fetchItunesArtistAlbumsClient(
  String artistName,
) async {
  final targetKey = _normArtistExactKey(artistName);
  if (targetKey.isEmpty) return const [];

  Future<List<ArtistAlbumSummary>> fetchForCountry(String country) async {
    final j = await _catalogGetJson(
      Uri.https('itunes.apple.com', '/search', {
        'term': artistName.trim(),
        'entity': 'album',
        'country': country,
        'limit': '50',
      }),
    );
    final list = (j?['results'] as List?)?.whereType<Map>().toList() ?? const [];
    final rawCandidates = <ArtistAlbumSummary>[];
    for (final item in list) {
      final itemArtist = (item['artistName'] as String? ?? '').trim();
      if (_normArtistExactKey(itemArtist) != targetKey) continue;
      final cid = (item['collectionId'] as num?)?.toInt();
      final title = (item['collectionName'] as String? ?? '').trim();
      if (cid == null || title.isEmpty) continue;
      final tc = (item['trackCount'] as num?)?.toInt();
      final rawArt =
          (item['artworkUrl100'] ?? item['artworkUrl60'] ?? '').toString().trim();
      final art = rawArt.isNotEmpty
          ? rawArt
              .replaceAll('/100x100bb.', '/600x600bb.')
              .replaceAll('/60x60bb.', '/600x600bb.')
          : null;
      final rdate = (item['releaseDate'] as String? ?? '').trim();
      final year = rdate.length >= 4 ? int.tryParse(rdate.substring(0, 4)) : null;
      final tl = title.toLowerCase();
      final kind = (tl.contains('- single') || (tc != null && tc <= 2))
          ? 'single'
          : ((tl.contains('- ep') || (tc != null && tc <= 6)) ? 'ep' : 'album');
      rawCandidates.add(
        ArtistAlbumSummary(
          id: 'itunes:$cid',
          source: 'itunes',
          catalogId: '$cid',
          title: title,
          artist: itemArtist,
          artwork: art,
          year: (year != null && year > 1900) ? year : null,
          kind: kind,
          trackCount: tc,
          custom: false,
        ),
      );
    }
    // Sort BEFORE dedup so 17-track LP always beats 1-track single of same name!
    rawCandidates.sort(_compareAlbumSummariesForDedup);

    final out = <ArtistAlbumSummary>[];
    final seen = <String>{};
    for (final cand in rawCandidates) {
      final key = normName(cand.title);
      if (key.isEmpty || !seen.add(key)) continue;
      out.add(cand);
    }
    return out;
  }

  final ru = await fetchForCountry('RU');
  if (ru.isNotEmpty) return ru;
  return fetchForCountry('US');
}

int _albumKindRank(ArtistAlbumSummary a) {
  if (a.custom) return 0;
  return switch (a.kind) {
    'album' => 1,
    'ep' => 2,
    _ => 3,
  };
}

/// Fetches verified studio albums, EPs, and singles for [artistName].
/// Merges Poly Music's curated `/api/albums/artist` (higher priority) with
/// direct client-first Deezer/iTunes discography so it works even when the
/// home server is offline.
Future<List<ArtistAlbumSummary>> fetchArtistAlbums(
  String artistName, {
  bool forceRefresh = false,
}) async {
  final clean = artistName.trim();
  if (clean.isEmpty) return const [];

  if (debugArtistAlbumsFetcher != null) {
    return debugArtistAlbumsFetcher!(clean);
  }

  final key = _normArtistExactKey(clean);
  if (key.isEmpty) return const [];
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  if (!forceRefresh) {
    final cached = _artistAlbumsMemCache[key];
    if (cached != null && nowMs - cached.$2 < _kArtistAlbumsCacheTtlMs) {
      // Promote MRU.
      _artistAlbumsMemCache.remove(key);
      _artistAlbumsMemCache[key] = cached;
      return cached.$1;
    }
  }

  final serverFut = _isFlutterTestEnv()
      ? Future<List<ArtistAlbumSummary>>.value(const [])
      : Api.instance
          .artistAlbums(clean, timeout: const Duration(milliseconds: 3000))
          .then<List<ArtistAlbumSummary>>((r) {
            final raw = (r['albums'] as List?)?.whereType<Map>() ?? const [];
            return [
              for (final item in raw)
                ?ArtistAlbumSummary.fromJson(Map<String, dynamic>.from(item)),
            ];
          })
          .catchError((_) => const <ArtistAlbumSummary>[]);

  final deezerFut = (kIsWeb || (_isFlutterTestEnv() && debugClientAlbumHttp == null))
      ? Future<List<ArtistAlbumSummary>>.value(const [])
      : _fetchDeezerArtistAlbumsClient(clean)
          .timeout(const Duration(seconds: 5), onTimeout: () => const []);

  final results = await Future.wait([serverFut, deezerFut]);
  final serverAlbums = results[0];
  final deezerAlbums = results[1];

  var merged = <ArtistAlbumSummary>[];
  final seenTitles = <String>{};

  void addAll(List<ArtistAlbumSummary> list) {
    for (final a in list) {
      final tk = normName(a.title);
      if (tk.isEmpty || !seenTitles.add(tk)) continue;
      merged.add(a);
    }
  }

  // Curated custom albums always come first, then verified official releases.
  addAll(serverAlbums.where((a) => a.custom).toList());
  addAll(serverAlbums.where((a) => !a.custom).toList());
  addAll(deezerAlbums);

  if (merged.isEmpty && !kIsWeb && (!_isFlutterTestEnv() || debugClientAlbumHttp != null)) {
    final itunesAlbums = await _fetchItunesArtistAlbumsClient(clean)
        .timeout(const Duration(seconds: 4), onTimeout: () => const []);
    addAll(itunesAlbums);
  }

  merged.sort((a, b) {
    final kr = _albumKindRank(a).compareTo(_albumKindRank(b));
    if (kr != 0) return kr;
    final sec = (_isSecondaryEditionTitle(a.title) ? 1 : 0)
        .compareTo(_isSecondaryEditionTitle(b.title) ? 1 : 0);
    if (sec != 0) return sec;
    return (b.year ?? 0).compareTo(a.year ?? 0);
  });

  if (merged.length > 32) {
    merged = merged.sublist(0, 32);
  }

  if (merged.isNotEmpty) {
    _artistAlbumsMemCache.remove(key);
    while (_artistAlbumsMemCache.length >= _kArtistAlbumsCacheMaxEntries) {
      _artistAlbumsMemCache.remove(_artistAlbumsMemCache.keys.first);
    }
    _artistAlbumsMemCache[key] = (merged, nowMs);
  }
  return merged;
}

/// Checks Poly Music's curated custom albums API (`/api/albums/resolve`) for
/// [seed] with a short timeout, returning `null` silently if not found or if
/// the home server is offline.
Future<AlbumData?> resolveCustomAlbumForSeed(
  Track seed, {
  Duration timeout = const Duration(milliseconds: 2200),
}) async {
  try {
    Map<String, dynamic>? customRaw;
    if (debugCustomAlbumResolver != null) {
      customRaw = await debugCustomAlbumResolver!(seed);
    } else if (!_isFlutterTestEnv()) {
      final r = await Api.instance.resolveCustomAlbum(
        artist: seed.artist,
        title: seed.title,
        source: seed.source,
        id: seed.id,
        timeout: timeout,
      );
      if (r['album'] is Map) {
        customRaw = Map<String, dynamic>.from(r['album'] as Map);
      }
    }
    if (customRaw != null) {
      final customAlb = await assembleCustomAlbumPayload(customRaw, seed: seed);
      if (customAlb != null && customAlb.tracks.isNotEmpty) {
        return customAlb;
      }
    }
  } catch (_) {}
  return null;
}

bool _catalogTracklistOverlapOk(
  List<ClientCatalogTrack> catalogTracks,
  List<Track> candidateTracks,
) {
  if (catalogTracks.isEmpty || candidateTracks.isEmpty) return false;
  final candClean = [
    for (final t in candidateTracks)
      (cleanLyricPart(t.title), cleanCoreTitle(t.title)),
  ];
  var matched = 0;
  for (final ct in catalogTracks) {
    final ctClean = cleanLyricPart(ct.title);
    final ctCore = cleanCoreTitle(ct.title);
    var hit = false;
    for (final (cc, cCore) in candClean) {
      final sim = math.max(
        crossScriptSim(cc, ctClean),
        crossScriptSim(cCore, ctCore) * 0.96,
      );
      if (sim >= 0.78) {
        hit = true;
        break;
      }
    }
    if (hit) matched++;
  }
  if (catalogTracks.length == 1) return matched >= 1;
  if (catalogTracks.length <= 3) {
    return matched >= 2 || (matched / catalogTracks.length) >= 0.50;
  }
  return matched >= 2 && (matched / catalogTracks.length) >= 0.40;
}

Future<AlbumData?> _ytmResolveCatalogAlbumFast(
  ClientCatalogAlbum cat,
  Track syntheticSeed,
) async {
  final cleanAlb = cleanBridgeAlbumTitle(cat.title);
  final artist = cat.artist.trim().isNotEmpty
      ? cat.artist.trim()
      : syntheticSeed.artist.trim();
  final albumQ = '$artist $cleanAlb'.trim();
  if (albumQ.isEmpty) return null;

  final found = await _ytmPost('search', {
    'query': albumQ,
    'params': 'EgWKAQIYAWoKEAkQAxAEEAoQBQ%3D%3D',
  });
  if (found == null) return null;

  final rows = <dynamic>[];
  _findAllWithKey(found, 'musicResponsiveListItemRenderer', rows);
  final ranked = <(double, String)>[];
  for (final row in rows) {
    if (row is! Map) continue;
    final bid = _extractMprebFromNode(row);
    if (bid == null) continue;
    final flexCols = <String>[
      for (final c in (row['flexColumns'] as List? ?? const []))
        if (_ytRunsText(c) != null) _ytRunsText(c)!.trim(),
    ];
    final rowTitle = flexCols.isNotEmpty ? flexCols[0] : '';
    final rowSub = flexCols.length > 1 ? flexCols[1] : '';
    final albSim = math.max(
      crossScriptSim(cleanBridgeAlbumTitle(rowTitle), cleanAlb),
      crossScriptSim(rowTitle, cat.title),
    );
    if (albSim < 0.62) continue;
    final subArtist = rowSub
        .split(RegExp(r'[•·]'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty && !_looksLikeYtMeta(p))
        .join(', ');
    final arSim = artist.isEmpty
        ? 1.0
        : scoreSingleAgainstEntities(artist, subArtist);
    if (artist.isNotEmpty && arSim < 0.55) continue;
    ranked.add((albSim * 1.4 + arSim, bid));
  }
  ranked.sort((a, b) => b.$1.compareTo(a.$1));

  final seenBids = <String>{};
  for (final (_, bid) in ranked) {
    if (!seenBids.add(bid)) continue;
    final alb = await _ytmBrowseAlbum(bid, syntheticSeed);
    if (alb != null && alb.tracks.isNotEmpty) {
      final albSim = math.max(
        crossScriptSim(cleanBridgeAlbumTitle(alb.title), cleanAlb),
        crossScriptSim(alb.title, cat.title),
      );
      final arSim = artist.isEmpty
          ? 1.0
          : scoreSingleAgainstEntities(artist, alb.artist);
      final artistOk = artist.isEmpty || arSim >= 0.72;
      final titleOk = albSim >= 0.70;
      final overlapOk = _catalogTracklistOverlapOk(cat.tracks, alb.tracks);
      if (artistOk && titleOk && overlapOk) {
        return AlbumData(
          id: alb.id,
          source: alb.source,
          title: alb.title.isNotEmpty ? alb.title : cat.title,
          artist: alb.artist.isNotEmpty ? alb.artist : artist,
          artwork: alb.artwork ?? cat.artwork,
          year: alb.year ?? cat.year,
          kind: alb.kind,
          tracks: alb.tracks,
          seedIndex: null,
        );
      }
    }
    if (seenBids.length >= 2) break;
  }
  return null;
}

Future<AlbumData?> _resolveCatalogWithYtmFastPath(
  ClientCatalogAlbum cat,
  Track syntheticSeed,
) async {
  // Give fast YTM Albums search (`EgWKAQIY...` -> `MPREb_` -> `browse`) a
  // 1500ms head-start so official releases resolve in 1-2 requests with 0
  // per-track assembly searches, while falling back cleanly if YTM misses or stalls.
  final ytFuture = _ytmResolveCatalogAlbumFast(cat, syntheticSeed)
      .timeout(_kAlbumBridgeYtmBudget, onTimeout: () => null);

  var ytDone = false;
  AlbumData? ytResult;
  final ytTracked = ytFuture.then((v) {
    ytDone = true;
    ytResult = v;
    return v;
  });

  await Future.any<void>([
    ytTracked.then((_) {}),
    Future<void>.delayed(const Duration(milliseconds: 1500)),
  ]);

  if (ytDone) {
    if (ytResult != null) return ytResult;
    return assembleCatalogAlbumLocally(cat, syntheticSeed);
  }

  final completer = Completer<AlbumData?>();
  final asmFuture = assembleCatalogAlbumLocally(
    cat,
    syntheticSeed,
    isCancelled: () => completer.isCompleted,
  );

  var remaining = 2;
  void handle(AlbumData? res) {
    if (completer.isCompleted) return;
    if (res != null) {
      completer.complete(res);
      return;
    }
    remaining--;
    if (remaining <= 0) completer.complete(null);
  }

  unawaited(ytTracked.then(handle, onError: (_) => handle(null)));
  unawaited(asmFuture.then(handle, onError: (_) => handle(null)));
  return completer.future;
}

/// Resolves a specific [ArtistAlbumSummary] clicked on an Artist page directly
/// to a playable [AlbumData] without any seed-track guesswork.
Future<AlbumData?> resolveAlbumBySummary(
  ArtistAlbumSummary summary, {
  bool forceRefresh = false,
}) async {
  if (debugCatalogAlbumSummaryResolver != null) {
    return debugCatalogAlbumSummaryResolver!(summary, forceRefresh: forceRefresh);
  }

  final src = summary.source.trim().toLowerCase();
  var cleanCatalogId = summary.catalogId.trim();
  if (src != 'custom' && cleanCatalogId.toLowerCase().startsWith('$src:')) {
    cleanCatalogId = cleanCatalogId.substring(src.length + 1).trim();
  }

  if (src == 'custom') {
    Map<String, dynamic>? payload = summary.rawPayload;
    if (payload == null || forceRefresh) {
      try {
        final r = await Api.instance.customAlbumById(cleanCatalogId);
        if (r['album'] is Map) {
          payload = Map<String, dynamic>.from(r['album'] as Map);
        }
      } catch (_) {}
    }
    if (payload != null) {
      return assembleCustomAlbumPayload(payload);
    }
    return null;
  }

  final syntheticSeed = summary.toSyntheticSeedTrack();

  if (src == 'ytm') {
    if (!_validYtmAlbumId(cleanCatalogId)) return null;
    return _ytmBrowseAlbum(cleanCatalogId, syntheticSeed);
  }

  Object? transientError;
  void noteTransient(Object err) {
    transientError ??= err;
  }

  ClientCatalogAlbum? cat;
  if (src == 'deezer') {
    final did = int.tryParse(cleanCatalogId);
    if (did == null) return null;
    cat = await _fetchDeezerCatalogAlbumById(
      did,
      onTransientError: noteTransient,
    );
  } else if (src == 'itunes') {
    final cid = int.tryParse(cleanCatalogId);
    if (cid == null) return null;
    cat = await _fetchItunesCatalogAlbumById(
      cid,
      onTransientError: noteTransient,
    );
  } else if (src == 'yandex') {
    final yid = int.tryParse(cleanCatalogId);
    if (yid == null) return null;
    cat = await _fetchYandexCatalogAlbumById(
      yid,
      onTransientError: noteTransient,
    );
  }

  if (cat == null) {
    if (transientError != null) throw transientError!;
    return null;
  }
  return _resolveCatalogWithYtmFastPath(cat, syntheticSeed);
}
