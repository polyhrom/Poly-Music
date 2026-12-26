// Album lookup service + Mobile Material 3 Expressive album screen (`AlbumPage`).
// Clicking a currently playing track's title resolves its album Client-First
// on native devices (direct YTM / iTunes / Deezer + local track matching via
// `client_album_resolver.dart`), falling back to `GET /api/music/album` only
// when local discovery misses or on Web (`kIsWeb`).
import 'dart:async';
import 'dart:collection';
import 'dart:io'
    show HandshakeException, HttpException, Platform, SocketException;
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:http/http.dart' show ClientException;

import 'api.dart' show Api, ApiException;
import 'art.dart' show artImage;
import 'artist_page.dart'
    show ArtistTheme, downloadsVersion, openArtist, showTrackMenu;
import 'audio.dart' show PolyAudioHandler, opaqueTrackMediaId;
import 'client_album_resolver.dart'
    show
        ArtistAlbumSummary,
        resolveAlbumBySummary,
        resolveAlbumLocally,
        resolveCustomAlbumForSeed;
import 'desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope;
import 'flow_surface.dart'
    show
        FlowPlasmaTarget,
        FlowSurfaceCanvas,
        FlowSurfaceMode,
        FlowTrackRowHighlight;
import 'i18n.dart' show tr;
import 'library_page.dart' show PlaylistPage, playlistsVersion;
import 'main.dart' show MiniPlayer, TrackGroup, audio;
import 'offline_manager.dart' show OfflineManager;
import 'selection.dart' show TrackSelection, WithSelection;
import 'settings_page.dart' show tick;
import 'shared_playlist_page.dart' show tracksWordShare;
import 'smart_wave.dart' show trackFromServerJson;
import 'src/rust/api/core.dart' show Track;
import 'src/rust/api/library.dart'
    show addTracksToPlaylist, createPlaylist, playlists;
import 'sync.dart' show scheduleSync;
import 'theme.dart' show isFlowSurfacePreset;

/// Resolved album / EP / single payload returned by `GET /api/music/album`.
class AlbumData {
  const AlbumData({
    required this.id,
    required this.source,
    required this.title,
    required this.artist,
    this.artwork,
    this.year,
    this.kind = 'album',
    required this.tracks,
    this.seedIndex,
    this.expectedTrackCount,
  });

  final String id;
  final String source;
  final String title;
  final String artist;
  final String? artwork;
  final int? year;

  /// `'album' | 'ep' | 'single'`
  final String kind;
  final List<Track> tracks;
  final int? seedIndex;

  /// Authoritative catalog track count when known; used to prevent 24h/30m
  /// caching of partial/degraded tracklists.
  final int? expectedTrackCount;

  /// True when all expected tracks are present (or expected count was unknown).
  bool get isComplete =>
      expectedTrackCount == null || tracks.length >= expectedTrackCount!;

  /// True when the album contains lazily-resolved `source == 'catalog'` fallback
  /// tracks (e.g. assembled while YouTube/Search was degraded).
  bool get hasCatalogFallbackTracks =>
      tracks.any((t) => t.source == 'catalog');

  String get kindLabel => switch (kind.toLowerCase()) {
        'ep' => tr('EP'),
        'single' => tr('Сингл'),
        _ => tr('Альбом'),
      };

  /// Localized kicker such as `'Альбом · 2023'`, `'EP'` or `'Сингл'`.
  String get kicker =>
      year != null && year! > 0 ? '$kindLabel · $year' : kindLabel;

  /// True when at least one track carries a distinct non-empty artwork URL
  /// different from the album hero cover (e.g. compilations / SoundCloud sets).
  bool get hasDistinctTrackArt {
    final heroArt = (artwork != null && artwork!.isNotEmpty)
        ? artwork
        : (tracks.isNotEmpty ? tracks.first.artwork : null);
    return tracks.any(
      (track) =>
          track.artwork != null &&
          track.artwork!.isNotEmpty &&
          track.artwork != heroArt,
    );
  }
}

class _AlbumCacheEntry {
  const _AlbumCacheEntry(this.value, this.storedAtMs, {this.ttlMs});
  final AlbumData? value;
  final int storedAtMs;
  final int? ttlMs;
}

const int _maxAlbumCacheEntries = 128;
const int _albumHitTtlMs = 30 * 60 * 1000;
const int _albumDegradedTtlMs = 60 * 1000;
const int _albumMissTtlMs = 5 * 1000;
const Duration _albumAttemptTimeout = Duration(seconds: 14);
const Duration _albumRetryDelay = Duration(milliseconds: 250);
const Duration _albumPrefetchDebounce = Duration(milliseconds: 1200);

typedef AlbumFetcher = Future<AlbumData?> Function(
  Track seed, {
  required bool forceRefresh,
  required Duration timeout,
});

typedef CatalogAlbumServerFetcher = Future<AlbumData?> Function(
  ArtistAlbumSummary summary, {
  required bool forceRefresh,
  required Duration timeout,
});

/// Optional override for deterministic unit tests (bypasses live HTTP sockets).
@visibleForTesting
AlbumFetcher? debugAlbumFetcher;

/// Optional override for deterministic unit tests of catalog server fallback.
@visibleForTesting
CatalogAlbumServerFetcher? debugCatalogAlbumServerFetcher;

/// Optional override in unit tests to simulate `kIsWeb` inside [fetchCatalogAlbum].
@visibleForTesting
bool? debugForceCatalogAlbumWeb;

/// Optional timeout override for local `resolveAlbumBySummary` in unit tests.
@visibleForTesting
Duration? debugCatalogLocalTimeout;

/// Optional clock override returning epoch milliseconds for TTL tests.
@visibleForTesting
int Function()? debugAlbumNowMs;

/// Optional debounce override for fast prefetch unit tests.
@visibleForTesting
Duration? debugAlbumPrefetchDebounce;

/// Allows unit tests to exercise [prefetchTrackAlbum] without live auth tokens
/// or bypassing the widget-test safety guard.
@visibleForTesting
bool debugBypassPrefetchGuards = false;

final LinkedHashMap<String, _AlbumCacheEntry> _albumMemCache =
    LinkedHashMap<String, _AlbumCacheEntry>();
final Map<String, Future<AlbumData?>> _albumInFlight =
    <String, Future<AlbumData?>>{};
int _albumCacheEpoch = 0;
Timer? _albumPrefetchTimer;
String? _albumPrefetchPendingKey;

int _albumNowMs() =>
    (debugAlbumNowMs ?? () => DateTime.now().millisecondsSinceEpoch)();

String _normMeta(String raw) => raw
    .trim()
    .toLowerCase()
    .replaceAll('ё', 'е')
    .replaceAll(RegExp(r'\s+'), ' ');

String _albumCacheKey(Track seed) {
  final idPart = (seed.source.isNotEmpty && seed.id.isNotEmpty)
      ? '${seed.source}:${seed.id}'
      : '';
  final metaPart = '${_normMeta(seed.artist)}|${_normMeta(seed.title)}';
  return '$idPart|$metaPart';
}

AlbumData _albumWithSeedIndex(AlbumData album, int? seedIndex) {
  if (album.seedIndex == seedIndex) return album;
  return AlbumData(
    id: album.id,
    source: album.source,
    title: album.title,
    artist: album.artist,
    artwork: album.artwork,
    year: album.year,
    kind: album.kind,
    tracks: album.tracks,
    seedIndex: seedIndex,
    expectedTrackCount: album.expectedTrackCount,
  );
}

int _ttlForAlbumCacheEntry(_AlbumCacheEntry entry) {
  if (entry.ttlMs != null) return entry.ttlMs!;
  final v = entry.value;
  if (v == null) return _albumMissTtlMs;
  if (!v.isComplete || v.hasCatalogFallbackTracks) return _albumDegradedTtlMs;
  return _albumHitTtlMs;
}

void _putAlbumCache(String key, AlbumData? value) {
  _albumMemCache.remove(key);
  while (_albumMemCache.length >= _maxAlbumCacheEntries) {
    _albumMemCache.remove(_albumMemCache.keys.first);
  }
  final int? ttl = value == null
      ? _albumMissTtlMs
      : ((!value.isComplete || value.hasCatalogFallbackTracks)
          ? _albumDegradedTtlMs
          : _albumHitTtlMs);
  _albumMemCache[key] = _AlbumCacheEntry(value, _albumNowMs(), ttlMs: ttl);
}

AlbumData _cacheResolvedAlbum(String seedKey, AlbumData parsed) {
  var seedEntry = parsed;
  final seenSiblingKeys = <String>{};
  // Leave at least one slot for the requested seed even on huge box sets.
  final maxSiblings = _maxAlbumCacheEntries - 1;
  var insertedSiblings = 0;
  for (var i = 0; i < parsed.tracks.length; i++) {
    final sibKey = _albumCacheKey(parsed.tracks[i]);
    if (!seenSiblingKeys.add(sibKey)) continue;
    final entry = _albumWithSeedIndex(parsed, i);
    if (sibKey == seedKey) {
      seedEntry = entry;
      continue;
    }
    if (insertedSiblings < maxSiblings) {
      _putAlbumCache(sibKey, entry);
      insertedSiblings++;
    }
  }
  _putAlbumCache(seedKey, seedEntry);
  return seedEntry;
}

bool _hasFreshAlbumCacheEntry(String key) {
  final entry = _albumMemCache[key];
  if (entry == null) return false;
  final age = _albumNowMs() - entry.storedAtMs;
  final ttl = _ttlForAlbumCacheEntry(entry);
  if (age >= ttl) {
    _albumMemCache.remove(key);
    return false;
  }
  return true;
}

/// Synchronous cache read so mobile and desktop album views render cached
/// albums on frame 0 without a loading flicker.
AlbumData? peekCachedTrackAlbum(Track seed) {
  final key = _albumCacheKey(seed);
  final entry = _albumMemCache[key];
  if (entry == null) return null;
  final age = _albumNowMs() - entry.storedAtMs;
  final ttl = _ttlForAlbumCacheEntry(entry);
  if (age >= ttl) {
    _albumMemCache.remove(key);
    return null;
  }
  return entry.value;
}

@visibleForTesting
void clearTrackAlbumCache() {
  _albumCacheEpoch++;
  _albumPrefetchTimer?.cancel();
  _albumPrefetchTimer = null;
  _albumPrefetchPendingKey = null;
  _albumMemCache.clear();
  _albumInFlight.clear();
}

@visibleForTesting
void seedTrackAlbumCache(Track seed, AlbumData? album) {
  _putAlbumCache(_albumCacheKey(seed), album);
}

bool _isNotFoundAlbumError(ApiException error) {
  final code = error.code.trim().toLowerCase();
  return code == 'not_found' || code == 'http_404';
}

bool _isTransientAlbumError(Object error) {
  if (error is TimeoutException) return true;
  if (error is ApiException) {
    final code = error.code.trim().toLowerCase();
    if (_isNotFoundAlbumError(error) ||
        code == 'cancelled' ||
        code == 'canceled') {
      return false;
    }
    if (code == 'network' ||
        code == 'timeout' ||
        code == 'socket' ||
        code == 'http_408' ||
        code == 'http_429' ||
        code.contains('timeout') ||
        code.contains('network') ||
        code.contains('socket')) {
      return true;
    }
    if (code.startsWith('http_5') && code.length == 8) {
      final status = int.tryParse(code.substring(5));
      if (status != null && status >= 500 && status <= 599) return true;
    }
    return code == 'internal_error' ||
        code == 'server_error' ||
        code == 'bad_gateway' ||
        code == 'service_unavailable' ||
        code == 'gateway_timeout' ||
        code == 'upstream_error' ||
        code == 'upstream_timeout';
  }
  if (error is SocketException ||
      error is HttpException ||
      error is HandshakeException ||
      error is ClientException) {
    return true;
  }
  final typeName = error.runtimeType.toString().toLowerCase();
  final msg = error.toString().toLowerCase();
  if (typeName.contains('cancel') || msg.contains('cancel')) return false;
  return typeName.contains('socket') ||
      typeName.contains('timeout') ||
      typeName.contains('clientexception') ||
      typeName.contains('httpexception') ||
      typeName.contains('handshake') ||
      msg.contains('socketexception') ||
      msg.contains('handshakeexception') ||
      msg.contains('connection reset') ||
      msg.contains('timed out');
}

Future<AlbumData?> _fetchAlbumFromServer(
  Track seed, {
  required bool forceRefresh,
  required Duration timeout,
}) async {
  final path = Uri(
    path: '/api/music/album',
    queryParameters: {
      if (seed.source.isNotEmpty) 'source': seed.source,
      if (seed.id.isNotEmpty) 'id': seed.id,
      if (seed.title.trim().isNotEmpty) 'title': seed.title.trim(),
      if (seed.artist.trim().isNotEmpty) 'artist': seed.artist.trim(),
      if (seed.durationSec > 0) 'dur': '${seed.durationSec.round()}',
    },
  ).toString();

  final r = await Api.instance.get(
    path,
    noCache: forceRefresh,
    timeout: timeout,
  );
  final rawAlbum = r['album'];
  if (rawAlbum is! Map) {
    return null;
  }
  return _parseAlbumPayload(
    Map<String, dynamic>.from(rawAlbum),
    seed,
  );
}

int? _parseYear(dynamic raw) {
  if (raw is num) {
    final y = raw.toInt();
    return y > 0 ? y : null;
  }
  if (raw is String) {
    final y = int.tryParse(raw.trim());
    return (y != null && y > 0) ? y : null;
  }
  return null;
}

Future<AlbumData?> _parseAlbumPayload(
  Map<String, dynamic> albumMap,
  Track seed,
) async {
  final rawTracks = albumMap['tracks'];
  if (rawTracks is! List || rawTracks.isEmpty) return null;

  final rawMaps = <Map<String, dynamic>>[
    for (final item in rawTracks)
      if (item is Map) Map<String, dynamic>.from(item),
  ];
  if (rawMaps.isEmpty) return null;

  final built = await Future.wait<Track?>([
    for (final m in rawMaps) trackFromServerJson(m).catchError((_) => null),
  ]);

  final rawSeedIndex = (albumMap['seed_index'] as num?)?.toInt();
  final tracks = <Track>[];
  int? mappedSeedIndex;
  for (var i = 0; i < built.length; i++) {
    final t = built[i];
    if (t == null) continue;
    if (rawSeedIndex != null && i == rawSeedIndex) {
      mappedSeedIndex = tracks.length;
    }
    tracks.add(t);
  }
  if (tracks.isEmpty) return null;

  final rawTitle = (albumMap['title'] as String? ?? '').trim();
  final title = rawTitle.isNotEmpty ? rawTitle : seed.title.trim();
  if (title.isEmpty) return null;

  final rawArtist = (albumMap['artist'] as String? ?? '').trim();
  final artist = rawArtist.isNotEmpty ? rawArtist : seed.artist.trim();

  final rawArt = (albumMap['artwork'] as String?)?.trim();
  final artwork = (rawArt != null && rawArt.isNotEmpty)
      ? rawArt
      : (tracks.first.artwork ?? seed.artwork);

  final rawSource = (albumMap['source'] as String? ?? '').trim();
  final source = rawSource.isNotEmpty
      ? rawSource
      : (seed.source.isNotEmpty ? seed.source : tracks.first.source);

  final rawKind = (albumMap['kind'] as String? ?? 'album').trim().toLowerCase();
  final kind = (rawKind == 'ep' || rawKind == 'single') ? rawKind : 'album';

  return AlbumData(
    id: (albumMap['id'] as String? ?? '').trim(),
    source: source,
    title: title,
    artist: artist,
    artwork: artwork,
    year: _parseYear(albumMap['year']),
    kind: kind,
    tracks: tracks,
    seedIndex: mappedSeedIndex,
  );
}

Future<AlbumData?> _fetchAlbumClientFirst(
  Track seed, {
  required bool forceRefresh,
  required Duration timeout,
}) async {
  if (kIsWeb) {
    return _fetchAlbumFromServer(
      seed,
      forceRefresh: forceRefresh,
      timeout: timeout,
    );
  }

  // Priority 0: Curated custom albums API on Poly Music server (fast 2.2s
  // timeout; silently skipped if home server is offline/unreachable).
  final customAlb = await resolveCustomAlbumForSeed(seed);
  if (customAlb != null && customAlb.tracks.isNotEmpty) {
    return customAlb;
  }

  Object? localError;
  try {
    final local = await resolveAlbumLocally(
      seed,
      forceRefresh: forceRefresh,
      timeout: timeout,
    );
    if (local != null) return local;
  } catch (e) {
    localError = e;
  }

  // Fallback to the Poly Music server ONLY when local discovery missed/failed
  // and the user has an active session.
  if (Api.instance.signedIn) {
    try {
      final remote = await _fetchAlbumFromServer(
        seed,
        forceRefresh: forceRefresh,
        timeout: const Duration(seconds: 8),
      );
      if (remote != null) return remote;
    } catch (serverError) {
      // Rethrow transient errors so `fetchTrackAlbum`'s 250ms retry loop runs
      // instead of negative-caching an offline/rate-limited miss.
      if (localError != null && _isTransientAlbumError(localError)) {
        throw localError;
      }
      if (_isTransientAlbumError(serverError)) {
        rethrow;
      }
      return null;
    }
  }

  if (localError != null && _isTransientAlbumError(localError)) {
    throw localError;
  }
  return null;
}

/// Resolves the album / EP / single containing [seed] Client-First on native
/// devices (`resolveAlbumLocally` -> optional `GET /api/music/album` fallback)
/// and server-first on Web (`kIsWeb`).
///
/// Uses a 128-entry client LRU cache keyed by `${seed.source}:${seed.id}` +
/// normalized `${seed.artist}|${seed.title}` (also caching every sibling track
/// with its exact `seedIndex`), deduplicates in-flight requests, automatically
/// retries once after 250ms on transient network/5xx/timeout errors without
/// caching failures as `null`, and handles offline errors gracefully.
Future<AlbumData?> fetchTrackAlbum(Track seed, {bool forceRefresh = false}) {
  if (seed.title.trim().isEmpty && seed.id.trim().isEmpty) {
    return Future<AlbumData?>.value(null);
  }

  final cacheKey = _albumCacheKey(seed);
  if (!forceRefresh) {
    final cached = _albumMemCache[cacheKey];
    if (cached != null) {
      final age = _albumNowMs() - cached.storedAtMs;
      final ttl = _ttlForAlbumCacheEntry(cached);
      if (age < ttl) {
        // Promote to MRU end.
        _albumMemCache.remove(cacheKey);
        _albumMemCache[cacheKey] = cached;
        return Future<AlbumData?>.value(cached.value);
      }
      _albumMemCache.remove(cacheKey);
    }
  }

  final flightKey = '$cacheKey|f=${forceRefresh ? 1 : 0}';
  final existing = _albumInFlight[flightKey];
  if (existing != null) return existing;

  final epoch = _albumCacheEpoch;
  final fetcher = debugAlbumFetcher ?? _fetchAlbumClientFirst;

  late final Future<AlbumData?> fut;
  fut = () async {
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        if (epoch != _albumCacheEpoch) return null;
        try {
          final parsed = await fetcher(
            seed,
            forceRefresh: forceRefresh,
            timeout: _albumAttemptTimeout,
          );
          if (epoch != _albumCacheEpoch) return parsed;
          if (parsed == null) {
            _putAlbumCache(cacheKey, null);
            return null;
          }
          return _cacheResolvedAlbum(cacheKey, parsed);
        } on ApiException catch (e) {
          if (epoch != _albumCacheEpoch) return null;
          if (_isNotFoundAlbumError(e)) {
            _putAlbumCache(cacheKey, null);
            return null;
          }
          if (attempt == 0 && _isTransientAlbumError(e)) {
            await Future<void>.delayed(_albumRetryDelay);
            if (epoch != _albumCacheEpoch) return null;
            continue;
          }
          return null;
        } catch (e) {
          if (epoch != _albumCacheEpoch) return null;
          if (attempt == 0 && _isTransientAlbumError(e)) {
            await Future<void>.delayed(_albumRetryDelay);
            if (epoch != _albumCacheEpoch) return null;
            continue;
          }
          return null;
        }
      }
      return null;
    } finally {
      if (identical(_albumInFlight[flightKey], fut)) {
        _albumInFlight.remove(flightKey);
      }
    }
  }();

  _albumInFlight[flightKey] = fut;
  return fut;
}

/// Proactively warms the RAM album cache for the active [track] after a short
/// 1200ms debounce so rapid track-skipping never wastes server requests.
///
/// Shares [_albumInFlight] with [fetchTrackAlbum], so tapping the track title
/// mid-prefetch awaits the exact same request instead of duplicating it.
void prefetchTrackAlbum(Track? track) {
  if (!debugBypassPrefetchGuards &&
      (_isTestEnvironment() || (kIsWeb && !Api.instance.signedIn))) {
    _albumPrefetchTimer?.cancel();
    _albumPrefetchTimer = null;
    _albumPrefetchPendingKey = null;
    return;
  }
  if (track == null || (track.title.trim().isEmpty && track.id.trim().isEmpty)) {
    _albumPrefetchTimer?.cancel();
    _albumPrefetchTimer = null;
    _albumPrefetchPendingKey = null;
    return;
  }

  final key = _albumCacheKey(track);
  if (peekCachedTrackAlbum(track) != null ||
      _hasFreshAlbumCacheEntry(key) ||
      _albumInFlight.containsKey('$key|f=0')) {
    _albumPrefetchTimer?.cancel();
    _albumPrefetchTimer = null;
    _albumPrefetchPendingKey = null;
    return;
  }

  if (_albumPrefetchTimer != null && _albumPrefetchPendingKey == key) {
    return;
  }

  _albumPrefetchTimer?.cancel();
  _albumPrefetchPendingKey = key;
  final epoch = _albumCacheEpoch;
  final target = track;
  _albumPrefetchTimer = Timer(
    debugAlbumPrefetchDebounce ?? _albumPrefetchDebounce,
    () {
      _albumPrefetchTimer = null;
      _albumPrefetchPendingKey = null;
      if (epoch != _albumCacheEpoch) return;
      if (!debugBypassPrefetchGuards &&
          (_isTestEnvironment() || (kIsWeb && !Api.instance.signedIn))) {
        return;
      }
      if (peekCachedTrackAlbum(target) != null ||
          _hasFreshAlbumCacheEntry(key)) {
        return;
      }
      unawaited(fetchTrackAlbum(target).catchError((_) => null));
    },
  );
}

String _catalogAlbumCacheKey(ArtistAlbumSummary summary) =>
    'catalog|${summary.source}:${summary.catalogId}|${summary.id}';

/// Synchronous cache read for direct artist-discography album opens.
AlbumData? peekCachedCatalogAlbum(ArtistAlbumSummary summary) {
  final key = _catalogAlbumCacheKey(summary);
  final entry = _albumMemCache[key];
  if (entry == null) return null;
  final age = _albumNowMs() - entry.storedAtMs;
  final ttl = _ttlForAlbumCacheEntry(entry);
  if (age >= ttl) {
    _albumMemCache.remove(key);
    return null;
  }
  return entry.value;
}

const Duration _catalogLocalAttemptTimeout = Duration(seconds: 12);

String _serverCatalogAlbumId(ArtistAlbumSummary summary) {
  final rawId = summary.id.trim();
  final src = summary.source.trim().toLowerCase();
  final cid = summary.catalogId.trim();
  if (src == 'custom') {
    return cid.isNotEmpty ? cid : rawId;
  }
  if (rawId.isNotEmpty && rawId.contains(':')) return rawId;
  if (src.isNotEmpty && cid.isNotEmpty) {
    return cid.toLowerCase().startsWith('$src:') ? cid : '$src:$cid';
  }
  return rawId.isNotEmpty ? rawId : cid;
}

Future<AlbumData?> _fetchCatalogAlbumFromServer(
  ArtistAlbumSummary summary, {
  required bool forceRefresh,
  required Duration timeout,
}) async {
  final syntheticSeed = summary.toSyntheticSeedTrack();
  final albumId = _serverCatalogAlbumId(summary);
  Object? transientError;

  // Step 1: Public `GET /api/albums/{id}` (works for custom_*, deezer:*,
  // itunes:*, ytm:*, yandex:* even before/without an auth session).
  if (albumId.isNotEmpty) {
    try {
      final r = await Api.instance.get(
        '/api/albums/${Uri.encodeComponent(albumId)}',
        noCache: forceRefresh,
        timeout: timeout,
      );
      final rawAlbum = r['album'];
      if (rawAlbum is Map) {
        final parsed = await _parseAlbumPayload(
          Map<String, dynamic>.from(rawAlbum),
          syntheticSeed,
        );
        if (parsed != null && parsed.tracks.isNotEmpty) {
          return parsed;
        }
      }
    } catch (e) {
      if (_isTransientAlbumError(e)) transientError = e;
    }
  }

  // Step 2: Authenticated fallback via `GET /api/music/album` passing explicit
  // catalog params (`album_id`, `catalog_source`, `catalog_id`, `album_title`,
  // `artist`) — NEVER sending album title as song `title`.
  final src = summary.source.trim().toLowerCase();
  var cleanCid = summary.catalogId.trim();
  if (src != 'custom' && cleanCid.toLowerCase().startsWith('$src:')) {
    cleanCid = cleanCid.substring(src.length + 1).trim();
  }
  final hasFallbackQuery = albumId.isNotEmpty || summary.title.trim().isNotEmpty;
  if (Api.instance.signedIn && hasFallbackQuery) {
    final path = Uri(
      path: '/api/music/album',
      queryParameters: {
        if (albumId.isNotEmpty) 'album_id': albumId,
        if (src.isNotEmpty) 'catalog_source': src,
        if (cleanCid.isNotEmpty) 'catalog_id': cleanCid,
        if (summary.title.trim().isNotEmpty) 'album_title': summary.title.trim(),
        if (summary.artist.trim().isNotEmpty) 'artist': summary.artist.trim(),
      },
    ).toString();
    try {
      final r = await Api.instance.get(
        path,
        noCache: forceRefresh,
        timeout: timeout,
      );
      final rawAlbum = r['album'];
      if (rawAlbum is Map) {
        final parsed = await _parseAlbumPayload(
          Map<String, dynamic>.from(rawAlbum),
          syntheticSeed,
        );
        if (parsed != null && parsed.tracks.isNotEmpty) {
          return parsed;
        }
      }
      // Server responded cleanly with `{album: null}`: genuine miss, not transient.
      return null;
    } catch (e) {
      if (_isTransientAlbumError(e)) transientError = e;
    }
  }

  if (transientError != null) {
    throw transientError;
  }
  return null;
}

/// Loads a specific curated or official [ArtistAlbumSummary] directly without
/// guessing the album from a single track.
///
/// - On Web (`kIsWeb`), queries Poly Music server directly (`GET /api/albums/{id}`
///   with `/api/music/album` catalog fallback).
/// - On native (Android/Windows/Linux), runs local [resolveAlbumBySummary]
///   first and falls back to Poly Music server when local discovery returns
///   `null`, empty tracks, or times out (critical for RU/CIS users without VPN).
Future<AlbumData?> fetchCatalogAlbum(
  ArtistAlbumSummary summary, {
  bool forceRefresh = false,
}) {
  final cacheKey = _catalogAlbumCacheKey(summary);
  if (!forceRefresh) {
    final cached = _albumMemCache[cacheKey];
    if (cached != null) {
      final age = _albumNowMs() - cached.storedAtMs;
      final ttl = _ttlForAlbumCacheEntry(cached);
      if (age < ttl) {
        _albumMemCache.remove(cacheKey);
        _albumMemCache[cacheKey] = cached;
        return Future<AlbumData?>.value(cached.value);
      }
      _albumMemCache.remove(cacheKey);
    }
  }

  final flightKey = '$cacheKey|f=${forceRefresh ? 1 : 0}';
  final existing = _albumInFlight[flightKey];
  if (existing != null) return existing;

  final epoch = _albumCacheEpoch;
  final isWeb = debugForceCatalogAlbumWeb ?? kIsWeb;
  final serverFetcher =
      debugCatalogAlbumServerFetcher ?? _fetchCatalogAlbumFromServer;
  final localTimeout = debugCatalogLocalTimeout ?? _catalogLocalAttemptTimeout;

  late final Future<AlbumData?> fut;
  fut = () async {
    try {
      AlbumData? parsed;
      var hadTransientError = false;

      if (isWeb) {
        try {
          parsed = await serverFetcher(
            summary,
            forceRefresh: forceRefresh,
            timeout: _albumAttemptTimeout,
          );
        } catch (e) {
          if (_isTransientAlbumError(e)) hadTransientError = true;
        }
      } else {
        try {
          final local = await resolveAlbumBySummary(
            summary,
            forceRefresh: forceRefresh,
          ).timeout(localTimeout);
          if (local != null && local.tracks.isNotEmpty) {
            parsed = local;
          }
        } catch (e) {
          if (_isTransientAlbumError(e)) hadTransientError = true;
        }

        if (parsed == null) {
          if (epoch != _albumCacheEpoch) return null;
          try {
            final remote = await serverFetcher(
              summary,
              forceRefresh: forceRefresh,
              timeout: _albumAttemptTimeout,
            );
            if (remote != null && remote.tracks.isNotEmpty) {
              parsed = remote;
              hadTransientError = false;
            }
          } catch (e) {
            if (_isTransientAlbumError(e)) hadTransientError = true;
          }
        }
      }

      if (epoch != _albumCacheEpoch) return parsed;
      if (parsed == null || parsed.tracks.isEmpty) {
        if (!hadTransientError) {
          _putAlbumCache(cacheKey, null);
        }
        return null;
      }
      return _cacheResolvedAlbum(cacheKey, parsed);
    } catch (_) {
      return null;
    } finally {
      if (identical(_albumInFlight[flightKey], fut)) {
        _albumInFlight.remove(flightKey);
      }
    }
  }();

  _albumInFlight[flightKey] = fut;
  return fut;
}

/// Opens a specific [ArtistAlbumSummary] directly on Desktop or Mobile.
void openCatalogAlbum(
  BuildContext context,
  ArtistAlbumSummary album, {
  DesktopNavController? nav,
}) {
  final desktopNav = nav ?? DesktopNavScope.peek(context);
  if (desktopNav != null) {
    desktopNav.openCatalogAlbumView(album);
    return;
  }
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => AlbumPage(
        seedTrack: album.toSyntheticSeedTrack(),
        catalogAlbum: album,
      ),
    ),
  );
}

/// Opens the album screen for [track]: inline on Desktop (when inside
/// [DesktopNavScope] or when [nav] is supplied) and via [AlbumPage] on Mobile.
void openAlbum(
  BuildContext context,
  Track track, {
  DesktopNavController? nav,
}) {
  if (track.title.trim().isEmpty && track.id.trim().isEmpty) return;
  final desktopNav = nav ?? DesktopNavScope.peek(context);
  if (desktopNav != null) {
    desktopNav.openAlbumView(track);
    return;
  }
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => AlbumPage(seedTrack: track),
    ),
  );
}

bool _isWidgetTest() {
  try {
    return WidgetsBinding.instance.runtimeType.toString().contains('Test');
  } catch (_) {
    return false;
  }
}

bool _isTestEnvironment() {
  if (_isWidgetTest()) return true;
  if (!kIsWeb) {
    try {
      return Platform.environment.containsKey('FLUTTER_TEST');
    } catch (_) {}
  }
  return false;
}

bool _canLoadArtUrl(String? url) {
  if (url == null || url.isEmpty || _isWidgetTest()) return false;
  return url.startsWith('https://') ||
      url.startsWith('http://') ||
      url.startsWith('file://') ||
      url.startsWith('/avatars/');
}

String _formatAlbumDuration(List<Track> list) {
  final totalSec = list
      .fold<double>(
        0.0,
        (sum, t) => sum + (t.durationSec > 0 ? t.durationSec : 0.0),
      )
      .round();
  if (totalSec <= 0) return '';
  final totalMin = math.max(1, (totalSec / 60).round());
  final h = totalMin ~/ 60;
  final m = totalMin % 60;
  if (h > 0) {
    return tr('{h} ч {m} мин')
        .replaceAll('{h}', '$h')
        .replaceAll('{m}', '$m');
  }
  return tr('{m} мин').replaceAll('{m}', '$m');
}

/// Mobile Material 3 Expressive Album view.
class AlbumPage extends StatefulWidget {
  const AlbumPage({
    super.key,
    required this.seedTrack,
    this.catalogAlbum,
  });

  final Track seedTrack;
  final ArtistAlbumSummary? catalogAlbum;

  @override
  State<AlbumPage> createState() => _AlbumPageState();
}

class _AlbumPageState extends State<AlbumPage> {
  AlbumData? _album;
  bool _loading = true;
  bool _saving = false;
  String? _savedPlaylistId;
  Set<String> _downloadedKeys = const {};
  int _loadSeq = 0;

  AlbumData? _peekInitial() => widget.catalogAlbum != null
      ? peekCachedCatalogAlbum(widget.catalogAlbum!)
      : peekCachedTrackAlbum(widget.seedTrack);

  @override
  void initState() {
    super.initState();
    downloadsVersion.addListener(_refreshDownloads);
    unawaited(_refreshDownloads());
    final cached = _peekInitial();
    if (cached != null) {
      _album = cached;
      _loading = false;
      unawaited(_detectSavedPlaylist(cached));
    } else {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    downloadsVersion.removeListener(_refreshDownloads);
    super.dispose();
  }

  Future<void> _refreshDownloads() async {
    if (kIsWeb || _isWidgetTest()) return;
    try {
      final keys = await OfflineManager.instance.getDownloadedKeys();
      if (mounted) {
        setState(() => _downloadedKeys = keys);
      }
    } catch (_) {}
  }

  bool _allAlbumDownloaded(AlbumData album) {
    var hasRemote = false;
    for (final t in album.tracks) {
      if (t.source == 'local') continue;
      hasRemote = true;
      if (!_downloadedKeys.contains('${t.source}:${t.id}')) return false;
    }
    return hasRemote;
  }

  Future<void> _downloadAlbum(AlbumData album) async {
    if (kIsWeb || album.tracks.isEmpty) return;
    tick();
    await OfflineManager.instance.downloadBatch(
      context,
      targetId: 'album:${album.id}',
      label: album.title,
      tracks: album.tracks,
    );
  }

  @override
  void didUpdateWidget(covariant AlbumPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.catalogAlbum?.id != widget.catalogAlbum?.id ||
        oldWidget.seedTrack.source != widget.seedTrack.source ||
        oldWidget.seedTrack.id != widget.seedTrack.id ||
        oldWidget.seedTrack.title != widget.seedTrack.title) {
      _savedPlaylistId = null;
      final cached = _peekInitial();
      if (cached != null) {
        setState(() {
          _album = cached;
          _loading = false;
        });
        unawaited(_detectSavedPlaylist(cached));
      } else {
        unawaited(_load());
      }
    }
  }

  Future<void> _load({bool forceRefresh = false}) async {
    final seq = ++_loadSeq;
    if (mounted) {
      setState(() {
        _loading = true;
        if (forceRefresh) {
          _album = null;
          _savedPlaylistId = null;
        }
      });
    }
    final res = widget.catalogAlbum != null
        ? await fetchCatalogAlbum(
            widget.catalogAlbum!,
            forceRefresh: forceRefresh,
          )
        : await fetchTrackAlbum(
            widget.seedTrack,
            forceRefresh: forceRefresh,
          );
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _album = res;
      _loading = false;
    });
    if (res != null) {
      unawaited(_detectSavedPlaylist(res));
    }
  }

  Future<void> _detectSavedPlaylist(AlbumData album) async {
    if (album.tracks.isEmpty) return;
    try {
      final sig = [for (final t in album.tracks) '${t.source}:${t.id}'].join('|');
      final existing = await playlists();
      String? foundId;
      for (final p in existing) {
        if (p.name.trim() == album.title.trim() &&
            p.tracks.length == album.tracks.length) {
          final pSig =
              [for (final t in p.tracks) '${t.source}:${t.id}'].join('|');
          if (pSig == sig) {
            foundId = p.id;
            break;
          }
        }
      }
      if (mounted && _album == album && foundId != _savedPlaylistId) {
        setState(() => _savedPlaylistId = foundId);
      }
    } catch (_) {}
  }

  Track _artistTrackFor(AlbumData? album) {
    if (album == null || album.artist.trim().isEmpty) return widget.seedTrack;
    final sameArtist = album.artist.trim().toLowerCase() ==
        widget.seedTrack.artist.trim().toLowerCase();
    if (sameArtist) return widget.seedTrack;
    final sample = album.tracks.isNotEmpty ? album.tracks.first : widget.seedTrack;
    return Track(
      source: album.source.isNotEmpty ? album.source : sample.source,
      id: sample.id,
      title: sample.title,
      artist: album.artist,
      artwork: album.artwork ?? sample.artwork,
      durationSec: sample.durationSec,
      url: sample.url,
    );
  }

  void _openSavedPlaylist(String id) {
    if (!mounted) return;
    tick();
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => PlaylistPage(id: id)),
    );
  }

  Future<void> _saveAsPlaylist(AlbumData album) async {
    if (_savedPlaylistId != null) {
      _openSavedPlaylist(_savedPlaylistId!);
      return;
    }
    if (_saving || album.tracks.isEmpty) return;
    tick();
    setState(() => _saving = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final p = await createPlaylist(name: album.title);
      await addTracksToPlaylist(id: p.id, tracks: album.tracks);
      playlistsVersion.value++;
      unawaited(
        OfflineManager.instance.onTracksAddedToPlaylist(
          album.tracks,
          playlistId: p.id,
          playlistName: p.name,
        ),
      );
      scheduleSync();
      if (!mounted) return;
      setState(() => _savedPlaylistId = p.id);
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            tr('Плейлист «{name}» сохранён в медиатеку')
                .replaceAll('{name}', album.title),
          ),
          action: SnackBarAction(
            label: tr('Открыть'),
            onPressed: () {
              if (!mounted) return;
              _openSavedPlaylist(p.id);
            },
          ),
        ),
      );
    } catch (_) {
      if (mounted) {
        messenger?.showSnackBar(
          SnackBar(content: Text(tr('Не получилось сохранить'))),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final artUrl = _album?.artwork ?? widget.seedTrack.artwork;
    final themeAvatar = _canLoadArtUrl(artUrl) ? artUrl : null;
    return ArtistTheme(
      avatar: themeAvatar,
      child: Builder(builder: _buildScaffold),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    if (isFlowSurfacePreset()) {
      return _buildFlowScaffold(context);
    }
    final t = Theme.of(context);
    final s = t.colorScheme;
    final album = _album;

    return Scaffold(
      bottomNavigationBar: const SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [MiniPlayer()],
        ),
      ),
      appBar: AppBar(
        backgroundColor: WidgetStateColor.resolveWith(
          (st) => st.contains(WidgetState.scrolledUnder)
              ? s.surfaceContainer
              : Colors.transparent,
        ),
        scrolledUnderElevation: 0,
      ),
      extendBodyBehindAppBar: true,
      body: WithSelection(
        allTracks: () => album?.tracks ?? const <Track>[],
        builder: (context, sel) => DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0, 0.45],
              colors: [s.primaryContainer, s.surface],
            ),
          ),
          child: Builder(
            builder: (context) {
              final mq = MediaQuery.of(context);
              final w = mq.size.width;
              final h = mq.size.height;
              final hPad = w < 340 ? 12.0 : 16.0;
              final coverDim = h < 500 || w < 340 ? 148.0 : 180.0;
              final compactBtns = w < 380;

              final topPad = h < 500 ? 72.0 : 96.0;
              final bottomPad = sel.active ? 96.0 : 32.0;
              final list = CustomScrollView(
                scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
                slivers: [
                  if (_loading)
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, bottomPad),
                      sliver: SliverToBoxAdapter(
                        child: _buildLoadingState(context, t, s, coverDim),
                      ),
                    )
                  else if (album == null)
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, bottomPad),
                      sliver: SliverToBoxAdapter(
                        child: _buildNotFoundState(context, t, s, coverDim),
                      ),
                    )
                  else ...[
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, 18),
                      sliver: SliverToBoxAdapter(
                        child: _buildAlbumHero(
                          context,
                          t,
                          s,
                          album,
                          coverDim,
                          compactBtns,
                        ),
                      ),
                    ),
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                      sliver: album.hasDistinctTrackArt
                          ? TrackGroup(
                              sliver: true,
                              tracks: album.tracks,
                              selection: sel,
                              onPlay: (i) => audio.playList(album.tracks, i),
                            )
                          : _AlbumNumberedTrackList(
                              sliver: true,
                              tracks: album.tracks,
                              fallbackArt: album.artwork ?? widget.seedTrack.artwork,
                              selection: sel,
                              onPlay: (i) => audio.playList(album.tracks, i),
                            ),
                    ),
                  ],
                ],
              );

              if (w >= 680) {
                return Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: list,
                  ),
                );
              }
              return list;
            },
          ),
        ),
      ),
    );
  }

  Widget _buildCover(ColorScheme s, String? artUrl, double coverDim) {
    final canArt = _canLoadArtUrl(artUrl);
    final radius = BorderRadius.circular(24);
    return Center(
      child: Container(
        width: coverDim,
        height: coverDim,
        decoration: BoxDecoration(
          borderRadius: radius,
          color: canArt ? s.surfaceContainerHigh : null,
          gradient: canArt
              ? null
              : LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [s.primaryContainer, s.tertiaryContainer],
                ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.28),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: canArt
            ? ClipRRect(
                borderRadius: radius,
                child: SizedBox.expand(
                  child: artImage(artUrl!, size: coverDim),
                ),
              )
            : Center(
                child: Icon(
                  Icons.album_rounded,
                  size: coverDim * 0.44,
                  color: s.onPrimaryContainer,
                ),
              ),
      ),
    );
  }

  Widget _buildArtistChip(
    BuildContext context,
    ColorScheme s,
    String artistName,
    Track artistTrack,
  ) {
    return Center(
      child: Material(
        color: s.surfaceContainerHigh.withValues(alpha: 0.85),
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () {
            tick();
            openArtist(context, artistTrack);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.person_rounded, size: 16, color: s.primary),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    artistName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: s.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: s.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLoadingState(
    BuildContext context,
    ThemeData t,
    ColorScheme s,
    double coverDim,
  ) {
    final seedArtist = widget.seedTrack.artist.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildCover(s, widget.seedTrack.artwork, coverDim),
        const SizedBox(height: 16),
        Text(
          tr('Альбом').toUpperCase(),
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.1,
            color: s.primary,
          ),
        ),
        const SizedBox(height: 10),
        if (widget.catalogAlbum != null)
          Text(
            widget.catalogAlbum!.title,
            textAlign: TextAlign.center,
            style: t.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.w800,
              letterSpacing: -0.5,
              color: s.onSurface,
            ),
          )
        else
          Center(
            child: Container(
              width: 210,
              height: 26,
              decoration: BoxDecoration(
                color: s.surfaceContainerHighest.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        if (seedArtist.isNotEmpty) ...[
          const SizedBox(height: 12),
          _buildArtistChip(context, s, seedArtist, widget.seedTrack),
        ],
        const SizedBox(height: 28),
        const Center(child: PolyLiquidLoader()),
        const SizedBox(height: 22),
        for (var i = 0; i < 4; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Container(
              height: 62,
              decoration: BoxDecoration(
                color: s.surfaceContainer.withValues(alpha: 0.65 - i * 0.1),
                borderRadius: BorderRadius.circular(18),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildAlbumHero(
    BuildContext context,
    ThemeData t,
    ColorScheme s,
    AlbumData album,
    double coverDim,
    bool compactBtns,
  ) {
    final durStr = _formatAlbumDuration(album.tracks);
    final metaLine = [
      tracksWordShare(album.tracks.length),
      if (durStr.isNotEmpty) durStr,
    ].join(' · ');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildCover(s, album.artwork ?? widget.seedTrack.artwork, coverDim),
        const SizedBox(height: 16),
        Text(
          album.kicker.toUpperCase(),
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.0,
            color: s.primary,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          album.title,
          textAlign: TextAlign.center,
          style: (compactBtns
                  ? t.textTheme.headlineSmall
                  : t.textTheme.headlineMedium)
              ?.copyWith(
            fontWeight: FontWeight.w800,
            letterSpacing: -0.5,
            color: s.onSurface,
          ),
        ),
        if (album.artist.trim().isNotEmpty) ...[
          const SizedBox(height: 10),
          _buildArtistChip(context, s, album.artist, _artistTrackFor(album)),
        ],
        if (metaLine.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            metaLine,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13.5, color: s.onSurfaceVariant),
          ),
        ],
        const SizedBox(height: 18),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  minimumSize: Size.fromHeight(compactBtns ? 46 : 52),
                  padding: EdgeInsets.symmetric(
                    horizontal: compactBtns ? 10 : 18,
                  ),
                ),
                onPressed: album.tracks.isEmpty
                    ? null
                    : () {
                        tick();
                        audio.playList(album.tracks, 0, shuffle: false);
                      },
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text(
                  tr('Слушать'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  minimumSize: Size.fromHeight(compactBtns ? 46 : 52),
                  padding: EdgeInsets.symmetric(
                    horizontal: compactBtns ? 10 : 18,
                  ),
                ),
                onPressed: album.tracks.isEmpty
                    ? null
                    : () {
                        tick();
                        audio.playList(album.tracks, 0, shuffle: true);
                      },
                icon: const Icon(Icons.shuffle_rounded),
                label: Text(
                  tr('Вперемешку'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            minimumSize: Size.fromHeight(compactBtns ? 42 : 46),
            shape: const StadiumBorder(),
            backgroundColor: _savedPlaylistId != null
                ? s.primaryContainer.withValues(alpha: 0.65)
                : null,
            foregroundColor: _savedPlaylistId != null
                ? s.onPrimaryContainer
                : s.onSurface,
            side: BorderSide(
              color: _savedPlaylistId != null
                  ? s.primary.withValues(alpha: 0.5)
                  : s.outlineVariant,
            ),
          ),
          onPressed: album.tracks.isEmpty || _saving
              ? null
              : () => _saveAsPlaylist(album),
          icon: _saving
              ? const SizedBox.square(
                  dimension: 16,
                  child: PolyLiquidLoader(strokeWidth: 2),
                )
              : Icon(
                  _savedPlaylistId != null
                      ? Icons.check_rounded
                      : Icons.playlist_add_rounded,
                  size: 20,
                ),
          label: Text(
            _saving
                ? tr('Сохраняю…')
                : (_savedPlaylistId != null
                    ? '${tr('Сохранено')} · ${tr('Открыть')}'
                    : tr('Сохранить как плейлист')),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  Widget _buildNotFoundState(
    BuildContext context,
    ThemeData t,
    ColorScheme s,
    double coverDim,
  ) {
    final hasArtist = widget.seedTrack.artist.trim().isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildCover(s, widget.seedTrack.artwork, coverDim * 0.82),
        const SizedBox(height: 22),
        Text(
          tr('Альбом не найден'),
          textAlign: TextAlign.center,
          style: t.textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.w800,
            color: s.onSurface,
          ),
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Text(
            tr('Похоже, этот трек выпущен отдельно или без привязки к альбому'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, color: s.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 22),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          alignment: WrapAlignment.center,
          children: [
            if (hasArtist)
              FilledButton.icon(
                onPressed: () {
                  tick();
                  openArtist(context, widget.seedTrack);
                },
                icon: const Icon(Icons.person_rounded, size: 18),
                label: Text(tr('Открыть исполнителя')),
              ),
            FilledButton.tonalIcon(
              onPressed: () {
                tick();
                audio.playList([widget.seedTrack], 0);
              },
              icon: const Icon(Icons.play_arrow_rounded, size: 18),
              label: Text(tr('Слушать трек')),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Center(
          child: TextButton.icon(
            onPressed: () {
              tick();
              unawaited(_load(forceRefresh: true));
            },
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(tr('Повторить')),
          ),
        ),
      ],
    );
  }

  Widget _buildFlowScaffold(BuildContext context) {
    final t = Theme.of(context);
    final isDark = t.brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final inkMuted = ink.withValues(alpha: isDark ? 0.54 : 0.56);
    final inkDim = ink.withValues(alpha: isDark ? 0.38 : 0.42);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.09);
    final pillBg = ink.withValues(alpha: isDark ? 0.055 : 0.045);
    final pillBgActive = ink.withValues(alpha: isDark ? 0.14 : 0.10);
    final pillBorder = ink.withValues(alpha: 0.115);
    final pillBorderActive = ink.withValues(alpha: 0.24);
    final primaryBg = isDark ? Colors.white : const Color(0xFF101012);
    final primaryFg = isDark ? Colors.black : const Color(0xFFF4F3EE);
    final album = _album;

    Widget buildBackRow({bool showOfflineBadge = false}) => Row(
          children: [
            Material(
              color: pillBg,
              shape: StadiumBorder(
                side: BorderSide(color: pillBorder, width: 1),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  tick();
                  Navigator.of(context).maybePop();
                },
                child: SizedBox(
                  height: 34,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 10, right: 13),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.arrow_back_rounded,
                          size: 16,
                          color: ink.withValues(alpha: 0.88),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          tr('Назад'),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: ink.withValues(alpha: 0.90),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (showOfflineBadge) ...[
              const Spacer(),
              Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF08080A)
                      : const Color(0xFFFCFBF8),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: pillBorder, width: 1),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.download_done_rounded,
                      size: 14,
                      color: ink.withValues(alpha: 0.90),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      tr('Офлайн'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: ink.withValues(alpha: 0.90),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        );

    Widget buildFlowCover(String? artUrl, double dim) {
      final canArt = _canLoadArtUrl(artUrl);
      final radius = BorderRadius.circular(12);
      return Container(
        width: dim,
        height: dim,
        decoration: BoxDecoration(
          borderRadius: radius,
          color: isDark ? const Color(0xFF141417) : const Color(0xFFE6E5DF),
          border: Border.all(color: hairline, width: 1),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.36 : 0.14),
              blurRadius: 22,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: canArt
            ? ClipRRect(
                borderRadius: radius,
                child: SizedBox.expand(
                  child: artImage(artUrl!, size: dim),
                ),
              )
            : Center(
                child: Icon(
                  Icons.album_rounded,
                  size: dim * 0.40,
                  color: ink.withValues(alpha: 0.34),
                ),
              ),
      );
    }

    return Scaffold(
      backgroundColor: bg,
      bottomNavigationBar: const SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [MiniPlayer()],
        ),
      ),
      body: WithSelection(
        allTracks: () => album?.tracks ?? const <Track>[],
        builder: (context, sel) => ColoredBox(
          color: bg,
          child: Builder(
            builder: (context) {
              final mq = MediaQuery.of(context);
              final w = mq.size.width;
              final h = mq.size.height;
              final hPad = w < 340 ? 14.0 : 18.0;
              final coverDim = h < 520 || w < 340 ? 104.0 : 122.0;
              final topInset = mq.padding.top;
              final bottomPad = sel.active ? 96.0 : 32.0;
              final allDownloaded = album != null && _allAlbumDownloaded(album);

              final list = CustomScrollView(
                scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
                slivers: [
                  SliverToBoxAdapter(
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          top: topInset,
                          left: 0,
                          right: 0,
                          height: 236,
                          child: IgnorePointer(
                            child: FlowSurfaceCanvas(
                              mode: FlowSurfaceMode.halftoneWave,
                              isLight: !isDark,
                              plasmaTarget: FlowPlasmaTarget.home,
                            ),
                          ),
                        ),
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                            hPad,
                            topInset + 10,
                            hPad,
                            18,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              buildBackRow(showOfflineBadge: allDownloaded),
                              const SizedBox(height: 18),
                              if (_loading) ...[
                                buildFlowCover(
                                  widget.seedTrack.artwork,
                                  coverDim,
                                ),
                                const SizedBox(height: 14),
                                Text(
                                  tr('Альбом').toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.35,
                                    color: inkDim,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                if (widget.catalogAlbum != null)
                                  Text(
                                    widget.catalogAlbum!.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 24,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.7,
                                      color: ink,
                                    ),
                                  )
                                else
                                  Container(
                                    width: 200,
                                    height: 26,
                                    decoration: BoxDecoration(
                                      color: ink.withValues(alpha: 0.08),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                  ),
                                const SizedBox(height: 36),
                                const Center(child: PolyLiquidLoader()),
                              ] else if (album == null) ...[
                                buildFlowCover(
                                  widget.seedTrack.artwork,
                                  coverDim * 0.9,
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  tr('Альбом не найден'),
                                  style: TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.6,
                                    color: ink,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  tr('Похоже, этот трек выпущен отдельно или без привязки к альбому'),
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: inkMuted,
                                  ),
                                ),
                                const SizedBox(height: 18),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    if (widget.seedTrack.artist.trim().isNotEmpty)
                                      Material(
                                        color: primaryBg,
                                        shape: const StadiumBorder(),
                                        clipBehavior: Clip.antiAlias,
                                        child: InkWell(
                                          onTap: () {
                                            tick();
                                            openArtist(context, widget.seedTrack);
                                          },
                                          child: SizedBox(
                                            height: 38,
                                            child: Padding(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 16,
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.person_rounded,
                                                    size: 17,
                                                    color: primaryFg,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    tr('Открыть исполнителя'),
                                                    style: TextStyle(
                                                      fontSize: 13,
                                                      fontWeight: FontWeight.w600,
                                                      color: primaryFg,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    Material(
                                      color: pillBg,
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: pillBorder,
                                          width: 1,
                                        ),
                                      ),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        onTap: () {
                                          tick();
                                          unawaited(_load(forceRefresh: true));
                                        },
                                        child: SizedBox(
                                          height: 38,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  Icons.refresh_rounded,
                                                  size: 16,
                                                  color: ink.withValues(
                                                    alpha: 0.88,
                                                  ),
                                                ),
                                                const SizedBox(width: 6),
                                                Text(
                                                  tr('Повторить'),
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w500,
                                                    color: ink.withValues(
                                                      alpha: 0.90,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ] else ...[
                                buildFlowCover(
                                  album.artwork ?? widget.seedTrack.artwork,
                                  coverDim,
                                ),
                                const SizedBox(height: 14),
                                Text(
                                  album.kicker.toUpperCase(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.35,
                                    color: inkDim,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  album.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: w < 340 ? 23 : 26,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.75,
                                    height: 1.1,
                                    color: ink,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Builder(
                                  builder: (_) {
                                    final durStr =
                                        _formatAlbumDuration(album.tracks);
                                    final metaLine = [
                                      tracksWordShare(album.tracks.length),
                                      if (durStr.isNotEmpty) durStr,
                                    ].join(' · ');
                                    final hasArtist =
                                        album.artist.trim().isNotEmpty;
                                    return Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        if (hasArtist) ...[
                                          GestureDetector(
                                            onTap: () {
                                              tick();
                                              openArtist(
                                                context,
                                                _artistTrackFor(album),
                                              );
                                            },
                                            child: Text(
                                              album.artist,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w700,
                                                color: ink,
                                              ),
                                            ),
                                          ),
                                          if (metaLine.isNotEmpty)
                                            Text(
                                              '·',
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                color: inkMuted,
                                              ),
                                            ),
                                        ],
                                        if (metaLine.isNotEmpty)
                                          Text(
                                            metaLine,
                                            style: TextStyle(
                                              fontSize: 13.2,
                                              color: inkMuted,
                                            ),
                                          ),
                                      ],
                                    );
                                  },
                                ),
                                const SizedBox(height: 14),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Material(
                                      color: album.tracks.isNotEmpty
                                          ? primaryBg
                                          : ink.withValues(alpha: 0.08),
                                      shape: const StadiumBorder(),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        onTap: album.tracks.isEmpty
                                            ? null
                                            : () {
                                                tick();
                                                audio.playList(
                                                  album.tracks,
                                                  0,
                                                  shuffle: false,
                                                );
                                              },
                                        child: SizedBox(
                                          height: 38,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 16,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  Icons.play_arrow_rounded,
                                                  size: 18.5,
                                                  color: album.tracks.isNotEmpty
                                                      ? primaryFg
                                                      : inkDim,
                                                ),
                                                const SizedBox(width: 6),
                                                Text(
                                                  tr('Слушать'),
                                                  style: TextStyle(
                                                    fontSize: 13.2,
                                                    fontWeight: FontWeight.w600,
                                                    color: album.tracks.isNotEmpty
                                                        ? primaryFg
                                                        : inkDim,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Material(
                                      color: pillBg,
                                      shape: CircleBorder(
                                        side: BorderSide(
                                          color: pillBorder,
                                          width: 1,
                                        ),
                                      ),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        customBorder: const CircleBorder(),
                                        onTap: album.tracks.isEmpty
                                            ? null
                                            : () {
                                                tick();
                                                audio.playList(
                                                  album.tracks,
                                                  0,
                                                  shuffle: true,
                                                );
                                              },
                                        child: SizedBox.square(
                                          dimension: 38,
                                          child: Center(
                                            child: Icon(
                                              Icons.shuffle_rounded,
                                              size: 18,
                                              color: album.tracks.isNotEmpty
                                                  ? ink.withValues(alpha: 0.88)
                                                  : inkDim,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Material(
                                      color: _savedPlaylistId != null
                                          ? pillBgActive
                                          : pillBg,
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: _savedPlaylistId != null
                                              ? pillBorderActive
                                              : pillBorder,
                                          width: 1,
                                        ),
                                      ),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        onTap: album.tracks.isEmpty || _saving
                                            ? null
                                            : () => _saveAsPlaylist(album),
                                        child: SizedBox(
                                          height: 38,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 13,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (_saving)
                                                  const SizedBox.square(
                                                    dimension: 15,
                                                    child: PolyLiquidLoader(
                                                      strokeWidth: 2,
                                                    ),
                                                  )
                                                else
                                                  Icon(
                                                    _savedPlaylistId != null
                                                        ? Icons.check_rounded
                                                        : Icons
                                                            .playlist_add_rounded,
                                                    size: 17,
                                                    color: ink.withValues(
                                                      alpha: 0.90,
                                                    ),
                                                  ),
                                                const SizedBox(width: 6),
                                                Text(
                                                  _saving
                                                      ? tr('Сохраняю…')
                                                      : (_savedPlaylistId != null
                                                          ? tr('Сохранено')
                                                          : tr('В плейлист')),
                                                  style: TextStyle(
                                                    fontSize: 12.8,
                                                    fontWeight:
                                                        _savedPlaylistId != null
                                                            ? FontWeight.w600
                                                            : FontWeight.w500,
                                                    color: ink.withValues(
                                                      alpha: 0.90,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (!kIsWeb)
                                      Material(
                                        color: allDownloaded
                                            ? pillBgActive
                                            : pillBg,
                                        shape: CircleBorder(
                                          side: BorderSide(
                                            color: allDownloaded
                                                ? pillBorderActive
                                                : pillBorder,
                                            width: 1,
                                          ),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        child: InkWell(
                                          customBorder: const CircleBorder(),
                                          onTap: album.tracks.isEmpty
                                              ? null
                                              : () => unawaited(
                                                  _downloadAlbum(album),
                                                ),
                                          child: SizedBox.square(
                                            dimension: 38,
                                            child: Center(
                                              child: Icon(
                                                allDownloaded
                                                    ? Icons.download_done_rounded
                                                    : Icons.download_rounded,
                                                size: 18,
                                                color: album.tracks.isNotEmpty
                                                    ? ink.withValues(
                                                        alpha: 0.90,
                                                      )
                                                    : inkDim,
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
                    ),
                  ),
                  if (!_loading && album != null) ...[
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 2),
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(8, 2, 8, 7),
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(color: hairline, width: 1),
                            ),
                          ),
                          child: Row(
                            children: [
                              SizedBox(
                                width: 24,
                                child: Text(
                                  '#',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.8,
                                    color: inkDim,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  tr('Название').toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.8,
                                    color: inkDim,
                                  ),
                                ),
                              ),
                              Icon(
                                Icons.schedule_rounded,
                                size: 14,
                                color: inkDim,
                              ),
                              const SizedBox(width: 34),
                            ],
                          ),
                        ),
                      ),
                    ),
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, bottomPad),
                      sliver: _AlbumNumberedTrackList(
                        sliver: true,
                        tracks: album.tracks,
                        fallbackArt: album.artwork ?? widget.seedTrack.artwork,
                        selection: sel,
                        downloadedKeys: _downloadedKeys,
                        onPlay: (i) => audio.playList(album.tracks, i),
                      ),
                    ),
                  ],
                ],
              );

              if (w >= 680) {
                return Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: list,
                  ),
                );
              }
              return list;
            },
          ),
        ),
      ),
    );
  }
}

PolyAudioHandler? _safeAlbumAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

String _fmtAlbumTrackDur(double sec) {
  final total = sec.round();
  if (total <= 0) return '';
  return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
}

/// Clean numbered M3 Expressive album tracklist with track cover thumbnails
/// (falling back to the album hero artwork when a track has no individual cover).
class _AlbumNumberedTrackList extends StatelessWidget {
  const _AlbumNumberedTrackList({
    required this.tracks,
    required this.selection,
    required this.onPlay,
    this.fallbackArt,
    this.downloadedKeys = const {},
    this.sliver = false,
  });

  final List<Track> tracks;
  final TrackSelection selection;
  final void Function(int index) onPlay;
  final String? fallbackArt;
  final Set<String> downloadedKeys;
  final bool sliver;

  @override
  Widget build(BuildContext context) {
    final handler = _safeAlbumAudio();
    return ListenableBuilder(
      listenable: selection,
      builder: (context, _) {
        if (handler == null) {
          return _buildList(context, null);
        }
        return StreamBuilder<MediaItem?>(
          stream: handler.mediaItem,
          initialData: handler.mediaItem.valueOrNull,
          builder: (context, snap) => _buildList(context, snap.data),
        );
      },
    );
  }

  Widget _buildList(BuildContext context, MediaItem? cur) {
    final s = Theme.of(context).colorScheme;
    final picking = selection.active;
    final narrow = MediaQuery.sizeOf(context).width < 360;

    if (sliver) {
      return SliverList.builder(
        itemCount: tracks.length,
        addAutomaticKeepAlives: false,
        itemBuilder: (context, i) => _buildRow(context, i, cur, picking, s, narrow),
      );
    }
    return Column(
      children: [
        for (var i = 0; i < tracks.length; i++)
          _buildRow(context, i, cur, picking, s, narrow),
      ],
    );
  }

  Widget _buildRow(
    BuildContext context,
    int i,
    MediaItem? cur,
    bool picking,
    ColorScheme s,
    bool narrow,
  ) {
    final t = tracks[i];
    final isCurrent = cur != null &&
        (cur.id == opaqueTrackMediaId(t) ||
            (t.url.isNotEmpty && cur.id == t.url));
    final isSelected = selection.has(t);
    final dur = _fmtAlbumTrackDur(t.durationSec);
    final isFlow = isFlowSurfacePreset();
    final isDownloaded = downloadedKeys.contains('${t.source}:${t.id}');

    if (isFlow) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
      final inkMuted = ink.withValues(alpha: isDark ? 0.54 : 0.56);
      final inkDim = ink.withValues(alpha: isDark ? 0.38 : 0.42);
      return FlowTrackRowHighlight(
        active: isCurrent || isSelected,
        hovered: false,
        showBottomHairline: true,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () {
              tick();
              if (picking) {
                selection.toggle(t);
              } else {
                onPlay(i);
              }
            },
            onLongPress: () {
              HapticFeedback.selectionClick();
              selection.toggle(t);
            },
            child: Padding(
              padding: EdgeInsets.fromLTRB(narrow ? 6 : 8, 8, narrow ? 2 : 4, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 24,
                    child: Center(
                      child: isSelected
                          ? Icon(Icons.check_circle_rounded, size: 18, color: ink)
                          : isCurrent
                              ? Icon(Icons.graphic_eq_rounded, size: 17, color: ink)
                              : Text(
                                  '${i + 1}',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: inkMuted,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox.square(
                      dimension: 42,
                      child: () {
                        final art = (t.artwork != null && t.artwork!.isNotEmpty)
                            ? t.artwork
                            : fallbackArt;
                        if (_canLoadArtUrl(art)) {
                          return artImage(art!, size: 42);
                        }
                        return ColoredBox(
                          color: ink.withValues(alpha: 0.08),
                          child: Icon(
                            Icons.music_note_rounded,
                            size: 19,
                            color: inkMuted,
                          ),
                        );
                      }(),
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight:
                                isCurrent ? FontWeight.w800 : FontWeight.w600,
                            fontSize: 14.2,
                            color: ink,
                          ),
                        ),
                        if (t.artist.trim().isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            t.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.2,
                              color: inkMuted,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (!picking && isDownloaded) ...[
                    const SizedBox(width: 6),
                    Icon(
                      Icons.download_done_rounded,
                      size: 15,
                      color: ink.withValues(alpha: 0.86),
                    ),
                  ],
                  if (!picking && dur.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      dur,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight:
                            isCurrent ? FontWeight.w600 : FontWeight.w500,
                        color: isCurrent ? ink : inkMuted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                  const SizedBox(width: 2),
                  SizedBox.square(
                    dimension: narrow ? 32 : 34,
                    child: Center(
                      child: picking
                          ? Icon(
                              isSelected
                                  ? Icons.check_circle_rounded
                                  : Icons.radio_button_unchecked_rounded,
                              size: 19,
                              color: isSelected ? ink : inkDim,
                            )
                          : IconButton(
                              padding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                Icons.more_horiz_rounded,
                                size: 18,
                                color: inkDim,
                              ),
                              onPressed: () {
                                tick();
                                showTrackMenu(context, t);
                              },
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final radius = BorderRadius.vertical(
      top: Radius.circular(i == 0 ? 24 : 6),
      bottom: Radius.circular(i == tracks.length - 1 ? 24 : 6),
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Material(
        color: isSelected
            ? s.tertiaryContainer
            : isCurrent
                ? s.secondaryContainer
                : s.surfaceContainer,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: radius,
          onTap: () {
            tick();
            if (picking) {
              selection.toggle(t);
            } else {
              onPlay(i);
            }
          },
          onLongPress: () {
            HapticFeedback.selectionClick();
            selection.toggle(t);
          },
          child: Padding(
            padding: EdgeInsets.fromLTRB(narrow ? 10 : 12, 11, narrow ? 4 : 6, 11),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: 26,
                  child: Center(
                    child: isSelected
                        ? Icon(
                            Icons.check_circle_rounded,
                            size: 20,
                            color: s.tertiary,
                          )
                        : isCurrent
                            ? Icon(
                                Icons.graphic_eq_rounded,
                                size: 19,
                                color: s.primary,
                              )
                            : Text(
                                '${i + 1}',
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: s.onSurfaceVariant,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                  ),
                ),
                const SizedBox(width: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: SizedBox.square(
                    dimension: 44,
                    child: () {
                      final art = (t.artwork != null && t.artwork!.isNotEmpty)
                          ? t.artwork
                          : fallbackArt;
                      if (_canLoadArtUrl(art)) {
                        return artImage(art!, size: 44);
                      }
                      return ColoredBox(
                        color: s.surfaceContainerHighest,
                        child: Icon(
                          Icons.music_note_rounded,
                          size: 20,
                          color: s.onSurfaceVariant,
                        ),
                      );
                    }(),
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w600,
                          fontSize: 15,
                          color: isCurrent ? s.primary : null,
                        ),
                      ),
                      if (t.artist.trim().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          t.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: s.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (!picking && dur.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Text(
                    dur,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      color: isCurrent ? s.primary : s.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                const SizedBox(width: 2),
                SizedBox.square(
                  dimension: narrow ? 36 : 40,
                  child: Center(
                    child: picking
                        ? Icon(
                            isSelected
                                ? Icons.check_circle_rounded
                                : Icons.radio_button_unchecked_rounded,
                            color: s.tertiary,
                          )
                        : IconButton(
                            padding: EdgeInsets.zero,
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.more_vert_rounded),
                            onPressed: () {
                              tick();
                              showTrackMenu(context, t);
                            },
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
