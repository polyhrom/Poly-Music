// Client-First multi-provider lyrics engine (Variant A autonomy).
//
// Runs directly on native devices (Android, Windows, Linux, macOS) with zero
// dependency on the Poly Music server:
//   - Stage 1 (parallel): LRCLIB (/api/get + /api/search), Musixmatch keyless
//     (cached desktop token + 15m circuit breaker + preview scrubber),
//     YouTube Music MPLY timed/plain lyrics (for YouTube tracks)
//   - Stage 2 (parallel, when Stage 1 lacks a strong synced match or `alt > 0`):
//     NetEase Cloud Music (synced LRC) + Genius keyless HTML extractor
//   - 7-day persistent on-disk LRU cache (`poly_lyrics_cache_v1.json`, 256 entries)
//   - Short-lived in-memory ranked candidate pool so `alt` cycling (`0 -> 1 -> 2`)
//     switches between distinct providers cleanly without redundant requests
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'client_catalog_utils.dart';
import 'lyric_timing.dart' show lyricLineJson;
import 'lyric_hit.dart'
    show
        LyricsData,
        LyricLine,
        alignLyrics,
        formatLyricsProvider,
        lyricsTrackKey,
        mergeNearbyLyricsLines,
        parseLrcContent;
import 'src/rust/api/core.dart' show Track;

const String _kLrclibUa = 'PolyMusic/1.4 (https://music.polyhrome.online)';
const String _kDiskCacheFileName = 'poly_lyrics_cache_v1.json';
const int _kDiskCacheVersion = 1;
const int _kDiskCacheMaxEntries = 256;
const int _kDiskHitTtlMs = 7 * 24 * 60 * 60 * 1000;
const int _kPoolCacheMaxTracks = 32;
const int _kPoolCacheTtlMs = 10 * 60 * 1000;
const int _kMxmTokenTtlMs = 30 * 60 * 1000;
const int _kMxmBreakerTtlMs = 15 * 60 * 1000;

/// Optional HTTP client override for deterministic unit tests.
@visibleForTesting
http.Client? debugClientLyricsHttp;

/// Disables reading/writing the persistent on-disk cache in unit tests.
@visibleForTesting
bool debugDisableClientLyricsDiskCache = false;

/// Optional candidate-provider override for deterministic provider-switching tests.
@visibleForTesting
Future<List<(LyricsData, String)>?> Function(Track t, {required bool stage2})?
    debugClientLyricsCandidatesOverride;

final http.Client _sharedLyricsHttp = http.Client();
http.Client get _http => debugClientLyricsHttp ?? _sharedLyricsHttp;

// ───────────────────────── Musixmatch token cache & circuit breaker

String? _mxmToken;
int _mxmTokenExpMs = 0;
int _mxmBlockedUntilMs = 0;
Future<String?>? _mxmTokenInFlight;

// ───────────────────────── Ranked candidate pool cache (for fast `alt` cycling)

class _LyricsCandidate {
  const _LyricsCandidate({
    required this.provider,
    required this.data,
    required this.score,
  });

  final String provider;
  final LyricsData data;
  final double score;

  bool get isSynced => data.synced.isNotEmpty;
}

class _PoolCacheEntry {
  const _PoolCacheEntry(this.candidates, this.hasStage2, this.storedAtMs);
  final List<_LyricsCandidate> candidates;
  final bool hasStage2;
  final int storedAtMs;
}

final LinkedHashMap<String, _PoolCacheEntry> _candidatePoolCache =
    LinkedHashMap<String, _PoolCacheEntry>();

// ───────────────────────── Persistent disk cache

class _DiskLyricsEntry {
  const _DiskLyricsEntry(this.data, this.storedAtMs);
  final LyricsData data;
  final int storedAtMs;
}

final LinkedHashMap<String, _DiskLyricsEntry> _diskCache =
    LinkedHashMap<String, _DiskLyricsEntry>();
bool _diskLoaded = false;
Future<void>? _diskLoadFuture;
Timer? _diskFlushTimer;
Future<void> _diskFlushChain = Future<void>.value();
int _diskFlushSeq = 0;

@visibleForTesting
void clearClientLyricsResolverState() {
  _mxmToken = null;
  _mxmTokenExpMs = 0;
  _mxmBlockedUntilMs = 0;
  _mxmTokenInFlight = null;
  _candidatePoolCache.clear();
  _diskCache.clear();
  _diskLoaded = false;
  _diskLoadFuture = null;
  _diskFlushTimer?.cancel();
  _diskFlushTimer = null;
  debugClientLyricsCandidatesOverride = null;
}

/// Returns the number of unique providers/variants currently cached in the warm
/// full (Stage 1 + Stage 2) candidate pool for [t], or `null` if not built yet.
int? peekClientLyricsPoolCount(Track t) {
  final trackKey = lyricsTrackKey(t);
  final pooled = _candidatePoolCache[trackKey];
  if (pooled == null || !pooled.hasStage2) return null;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (now - pooled.storedAtMs > _kPoolCacheTtlMs) {
    _candidatePoolCache.remove(trackKey);
    return null;
  }
  return pooled.candidates.length;
}

/// True when [t] has a fresh full (Stage 1 + Stage 2) candidate pool in RAM.
bool isClientLyricsPoolWarm(Track t) => peekClientLyricsPoolCount(t) != null;

Future<File?> _diskCacheFile() async {
  if (kIsWeb || debugDisableClientLyricsDiskCache) return null;
  try {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}${Platform.pathSeparator}$_kDiskCacheFileName');
  } catch (_) {
    return null;
  }
}

Map<String, dynamic> _serializeLyrics(LyricsData d) => {
      'plain': d.plain,
      'synced': [
        for (final l in d.synced) lyricLineJson(l),
      ],
      'instrumental': d.instrumental,
      if (d.duration != null) 'duration': d.duration,
      if (d.provider != null) 'provider': d.provider,
      'speed_scaled': d.speedScaled,
      'aligned': d.aligned,
    };

Future<void> _ensureDiskCacheLoaded() {
  if (_diskLoaded || kIsWeb || debugDisableClientLyricsDiskCache) {
    _diskLoaded = true;
    return Future<void>.value();
  }
  return _diskLoadFuture ??= () async {
    try {
      final file = await _diskCacheFile();
      if (file == null || !await file.exists()) return;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['v'] != _kDiskCacheVersion) return;
      final entries = decoded['entries'];
      if (entries is! Map) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final e in entries.entries) {
        final key = '${e.key}';
        final val = e.value;
        if (key.isEmpty || val is! Map) continue;
        final ts = (val['ts'] as num?)?.toInt() ?? 0;
        if (now - ts > _kDiskHitTtlMs) continue;
        final payload = val['data'];
        if (payload is! Map) continue;
        final parsed = LyricsData.fromJson(Map<String, dynamic>.from(payload));
        if (parsed.isNotEmpty) {
          _diskCache[key] = _DiskLyricsEntry(parsed, ts);
        }
      }
      while (_diskCache.length > _kDiskCacheMaxEntries) {
        _diskCache.remove(_diskCache.keys.first);
      }
    } catch (_) {
      // Corrupt or unreadable cache file: start fresh silently.
    } finally {
      _diskLoaded = true;
      _diskLoadFuture = null;
    }
  }();
}

void _scheduleDiskFlush() {
  if (kIsWeb || debugDisableClientLyricsDiskCache) return;
  _diskFlushTimer?.cancel();
  _diskFlushTimer = Timer(const Duration(milliseconds: 800), () {
    _diskFlushTimer = null;
    final map = <String, dynamic>{
      'v': _kDiskCacheVersion,
      'entries': {
        for (final e in _diskCache.entries)
          e.key: {
            'ts': e.value.storedAtMs,
            'data': _serializeLyrics(e.value.data),
          },
      },
    };
    final encoded = jsonEncode(map);
    _diskFlushChain = _diskFlushChain.then((_) async {
      try {
        final file = await _diskCacheFile();
        if (file == null) return;
        await file.parent.create(recursive: true);
        final tmp = File('${file.path}.${_diskFlushSeq++}.tmp');
        try {
          await tmp.writeAsString(encoded, flush: true);
          if (Platform.isWindows && await file.exists()) {
            await file.delete();
          }
          await tmp.rename(file.path);
        } catch (_) {
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
        }
      } catch (_) {}
    });
  });
}

Future<LyricsData?> _readDiskLyrics(String key) async {
  await _ensureDiskCacheLoaded();
  final entry = _diskCache[key];
  if (entry == null) return null;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (now - entry.storedAtMs > _kDiskHitTtlMs) {
    _diskCache.remove(key);
    return null;
  }
  // Promote MRU.
  _diskCache.remove(key);
  _diskCache[key] = entry;
  return entry.data;
}

Future<void> _writeDiskLyrics(String key, LyricsData data) async {
  if (kIsWeb || debugDisableClientLyricsDiskCache || data.isEmpty) return;
  // Always hydrate existing disk entries first so a `refresh: true` first call
  // never overwrites the 7-day cache with a single entry.
  await _ensureDiskCacheLoaded();
  _diskCache.remove(key);
  while (_diskCache.length >= _kDiskCacheMaxEntries) {
    _diskCache.remove(_diskCache.keys.first);
  }
  _diskCache[key] = _DiskLyricsEntry(
    data,
    DateTime.now().millisecondsSinceEpoch,
  );
  _scheduleDiskFlush();
}

// ───────────────────────── Candidate scoring helpers

double _durationAlignmentBonus(
  double targetDur,
  double? candDur,
  CatalogSpeedHint speed,
) {
  if (targetDur <= 0 || candDur == null || candDur <= 0) return 0.0;
  final ratio = targetDur / candDur;
  if (speed == CatalogSpeedHint.spedUp && ratio >= 0.48 && ratio <= 0.97) {
    return 0.14;
  }
  if (speed == CatalogSpeedHint.slowed && ratio >= 1.03 && ratio <= 2.10) {
    return 0.14;
  }
  final diff = (targetDur - candDur).abs();
  if (diff <= 3.0) return 0.22;
  if (diff <= 8.0) return 0.14;
  // MV / SoundCloud outro tail (`targetDur > candDur && diff <= 40s`) is valid.
  if (targetDur > candDur && (targetDur - candDur) <= 40.0 && speed != CatalogSpeedHint.slowed) {
    return 0.0;
  }
  if (diff <= 20.0) return -0.10;
  if (diff <= 45.0) return -0.25;
  return -0.50;
}

double? _scoreLyricsMetadata({
  required CleanedTrackQuery q,
  required String candTitle,
  required String candArtist,
  required double targetDur,
  required double? candDur,
  required bool hasSynced,
  required bool isInstrumental,
}) {
  final cleanCand = cleanLyricPart(candTitle);
  final coreCand = cleanCoreTitle(candTitle);
  final coreTarget = cleanCoreTitle(q.track);
  final t1 = crossScriptSim(cleanCand, q.track);
  final t2 = crossScriptSim(coreCand, coreTarget) * 0.96;
  final titleSim = math.max(t1, t2);
  if (titleSim < 0.62) return null;

  var artistSim = 0.0;
  if (q.artist.isNotEmpty) {
    artistSim = scoreArtistMatch(q, candArtist);
    if (!artistPassesGate(q, artistSim, candArtist)) {
      return null;
    }
  }

  final structPen = structuralPenalty(q.structural, candTitle);
  if (structPen == null || structPen >= 0.60) return null;

  final durBonus = _durationAlignmentBonus(targetDur, candDur, q.speed);
  var score = titleSim * 0.65 + artistSim * 0.35 - structPen + durBonus;
  if (hasSynced) {
    score += 0.35;
  } else if (isInstrumental) {
    score += 0.25;
  }
  return score;
}

int _providerPriority(String provider) => switch (provider) {
      'lrclib' => 5,
      'musixmatch' => 4,
      'ytm' => 3,
      'netease' => 2,
      'genius' => 1,
      _ => 0,
    };

String _lyricsContentFingerprint(LyricsData d) {
  if (d.instrumental) return 'instrumental';
  final src = d.synced.isNotEmpty
      ? d.synced.take(6).map((l) => l.text).join(' ')
      : d.plain.split('\n').take(6).join(' ');
  final norm = normName(src);
  return norm.length > 96 ? norm.substring(0, 96) : norm;
}

// ───────────────────────── Provider 1: LRCLIB

Future<List<_LyricsCandidate>> _fetchLrclibCandidates(
  Track t,
  CleanedTrackQuery q,
) async {
  final out = <_LyricsCandidate>[];
  final seenIds = <int>{};
  final headers = const {'User-Agent': _kLrclibUa, 'Accept': 'application/json'};

  void ingestRecord(Map<String, dynamic> rec, {required bool fromExactGet}) {
    final recId = (rec['id'] as num?)?.toInt();
    if (recId != null && !seenIds.add(recId)) return;

    final trackName = (rec['trackName'] as String? ?? '').trim();
    final artistName = (rec['artistName'] as String? ?? '').trim();
    final recDur = (rec['duration'] as num?)?.toDouble();
    final instrumental = rec['instrumental'] == true;
    final rawSynced = (rec['syncedLyrics'] as String? ?? '').trim();
    final rawPlain = (rec['plainLyrics'] as String? ?? '').trim();

    if (!instrumental && rawSynced.isEmpty && rawPlain.isEmpty) return;

    LyricsData? parsed;
    if (rawSynced.isNotEmpty) {
      final lrc = parseLrcContent(
        rawSynced,
        trackDurationSec: t.durationSec > 0 ? t.durationSec : null,
      );
      if (lrc != null && lrc.isNotEmpty) {
        parsed = lrc.copyWith(
          plain: rawPlain.isNotEmpty ? rawPlain : lrc.plain,
          duration: recDur ?? lrc.duration,
          provider: 'lrclib',
        );
      }
    }
    if (parsed == null) {
      if (instrumental) {
        parsed = LyricsData(
          instrumental: true,
          duration: recDur,
          provider: 'lrclib',
        );
      } else if (rawPlain.isNotEmpty) {
        parsed = LyricsData(
          plain: rawPlain,
          duration: recDur,
          provider: 'lrclib',
        );
      }
    }
    if (parsed == null || parsed.isEmpty) return;

    final aligned = alignLyrics(parsed, t);
    if (aligned.isEmpty) return;

    double? score;
    if (fromExactGet) {
      score = _scoreLyricsMetadata(
            q: q,
            candTitle: trackName.isNotEmpty ? trackName : q.track,
            candArtist: artistName.isNotEmpty ? artistName : q.artist,
            targetDur: t.durationSec,
            candDur: recDur,
            hasSynced: aligned.synced.isNotEmpty,
            isInstrumental: aligned.instrumental,
          ) ??
          (aligned.synced.isNotEmpty ? 1.05 : 0.80);
      score += 0.08;
    } else {
      score = _scoreLyricsMetadata(
        q: q,
        candTitle: trackName,
        candArtist: artistName,
        targetDur: t.durationSec,
        candDur: recDur,
        hasSynced: aligned.synced.isNotEmpty,
        isInstrumental: aligned.instrumental,
      );
    }
    if (score == null) return;
    out.add(_LyricsCandidate(provider: 'lrclib', data: aligned, score: score));
  }

  // 1a. Fast exact `/api/get` when artist & duration are known.
  if (q.artist.isNotEmpty && t.durationSec > 0 && q.speed == CatalogSpeedHint.none) {
    try {
      final uri = Uri.https('lrclib.net', '/api/get', {
        'track_name': q.track,
        'artist_name': q.artist,
        'duration': '${t.durationSec.round()}',
      });
      final resp = await _http
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
        if (decoded is Map<String, dynamic>) {
          ingestRecord(decoded, fromExactGet: true);
        }
      }
    } catch (_) {}
  }

  // If `/api/get` already yielded a synced match, skip extra search call.
  if (out.any((c) => c.isSynced && c.score >= 1.0)) {
    return out;
  }

  // 1b. Structured search `/api/search` with track_name + artist_name (or q fallback).
  final searchQueries = <Map<String, String>>[];
  if (q.artist.isNotEmpty) {
    searchQueries.add({
      'track_name': q.track,
      'artist_name': q.artist,
    });
    final core = cleanCoreTitle(q.track);
    if (core.isNotEmpty && core.toLowerCase() != q.track.toLowerCase()) {
      searchQueries.add({
        'track_name': core,
        'artist_name': q.artist,
      });
    }
    final foldedTrack = foldYo(q.track);
    final foldedArtist = foldYo(q.artist);
    if (foldedTrack != q.track || foldedArtist != q.artist) {
      searchQueries.add({
        'track_name': foldedTrack,
        'artist_name': foldedArtist,
      });
    }
  }
  final combinedQ = q.artist.isNotEmpty ? '${q.artist} ${q.track}' : q.track;
  searchQueries.add({'q': combinedQ});

  for (final params in searchQueries) {
    try {
      final uri = Uri.https('lrclib.net', '/api/search', params);
      final resp = await _http
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) continue;
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! List) continue;
      for (final item in decoded.take(15)) {
        if (item is Map<String, dynamic>) {
          ingestRecord(item, fromExactGet: false);
        } else if (item is Map) {
          ingestRecord(Map<String, dynamic>.from(item), fromExactGet: false);
        }
      }
      if (out.any((c) => c.isSynced && c.score >= 0.90)) break;
    } catch (_) {}
  }

  return out;
}

// ───────────────────────── Provider 2: Musixmatch Keyless

bool _isMxmBlockedStatus(int? code, String? hint) {
  if (code == 401 || code == 402 || code == 403 || code == 429) return true;
  final h = (hint ?? '').toLowerCase();
  return h.contains('captcha') || h.contains('unauthorized');
}

/// Cleans Musixmatch lyrics body by removing commercial-use disclaimer footers
/// and rejecting truncated free-tier previews.
@visibleForTesting
String? cleanMusixmatchLyrics(String raw) {
  final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final hasCommercialBanner = normalized.contains('NOT for Commercial use') ||
      normalized.contains('*******');
  final lines = <String>[];
  for (final rawLine in normalized.split('\n')) {
    final line = rawLine.trim();
    if (line.contains('NOT for Commercial use') || line.startsWith('*******')) {
      break;
    }
    if (RegExp(r'^\(\d{8,}\)$').hasMatch(line)) {
      continue;
    }
    lines.add(rawLine.trimRight());
  }
  while (lines.isNotEmpty && lines.first.trim().isEmpty) {
    lines.removeAt(0);
  }
  while (lines.isNotEmpty && lines.last.trim().isEmpty) {
    lines.removeLast();
  }
  final nonEmptyCount = lines.where((l) => l.trim().isNotEmpty).length;
  // Musixmatch truncates free-tier plain previews around ~30% (typically 5-10 lines).
  if (hasCommercialBanner && nonEmptyCount < 12) {
    return null;
  }
  final joined = lines.join('\n').trim();
  return joined.length >= 20 ? joined : null;
}

Future<String?> _getMusixmatchToken() async {
  final now = DateTime.now().millisecondsSinceEpoch;
  if (now < _mxmBlockedUntilMs) return null;
  if (_mxmToken != null && now < _mxmTokenExpMs) return _mxmToken;

  return _mxmTokenInFlight ??= () async {
    try {
      final uri = Uri.https(
        'apic-desktop.musixmatch.com',
        '/ws/1.1/token.get',
        const {
          'app_id': 'web-desktop-app-v1.0',
          'format': 'json',
        },
      );
      final resp = await _http.get(
        uri,
        headers: const {
          'User-Agent': kCatalogDesktopUa,
          'Cookie': 'x-mxm-token-guid=undefined',
          'Accept': 'application/json',
        },
      ).timeout(const Duration(seconds: 4));

      if (_isMxmBlockedStatus(resp.statusCode, null)) {
        _mxmBlockedUntilMs =
            DateTime.now().millisecondsSinceEpoch + _kMxmBreakerTtlMs;
        return null;
      }
      if (resp.statusCode != 200) return null;

      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map) return null;
      final message = decoded['message'];
      if (message is! Map) return null;
      final header = message['header'];
      final hdrCode = (header is Map) ? (header['status_code'] as num?)?.toInt() : null;
      final hdrHint = (header is Map) ? header['hint'] as String? : null;
      if (_isMxmBlockedStatus(hdrCode, hdrHint)) {
        _mxmBlockedUntilMs =
            DateTime.now().millisecondsSinceEpoch + _kMxmBreakerTtlMs;
        return null;
      }
      final body = message['body'];
      final tok = (body is Map) ? (body['user_token'] as String? ?? '').trim() : '';
      if (tok.isEmpty || tok.toLowerCase().contains('upgrade')) {
        _mxmBlockedUntilMs =
            DateTime.now().millisecondsSinceEpoch + _kMxmBreakerTtlMs;
        return null;
      }
      _mxmToken = tok;
      _mxmTokenExpMs = DateTime.now().millisecondsSinceEpoch + _kMxmTokenTtlMs;
      return tok;
    } catch (_) {
      return null;
    } finally {
      _mxmTokenInFlight = null;
    }
  }();
}

Future<_LyricsCandidate?> _fetchMusixmatchCandidate(
  Track t,
  CleanedTrackQuery q,
) async {
  if (q.track.isEmpty) return null;
  final token = await _getMusixmatchToken();
  if (token == null) return null;

  try {
    final params = <String, String>{
      'format': 'json',
      'namespace': 'lyrics_richsynched',
      'subtitle_format': 'lrc',
      'app_id': 'web-desktop-app-v1.0',
      'q_track': q.track,
      if (q.artist.isNotEmpty) 'q_artist': q.artist,
      'usertoken': token,
      if (t.durationSec > 0 && q.speed == CatalogSpeedHint.none) ...{
        'f_subtitle_length': '${t.durationSec.round()}',
        'f_subtitle_length_max_deviation': '40',
      },
    };
    final uri = Uri.https(
      'apic-desktop.musixmatch.com',
      '/ws/1.1/macro.subtitles.get',
      params,
    );
    final resp = await _http.get(
      uri,
      headers: const {
        'User-Agent': kCatalogDesktopUa,
        'Cookie': 'x-mxm-token-guid=undefined',
        'Accept': 'application/json',
      },
    ).timeout(const Duration(seconds: 5));

    if (_isMxmBlockedStatus(resp.statusCode, null)) {
      _mxmToken = null;
      _mxmBlockedUntilMs =
          DateTime.now().millisecondsSinceEpoch + _kMxmBreakerTtlMs;
      return null;
    }
    if (resp.statusCode != 200) return null;

    final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! Map) return null;
    final message = decoded['message'];
    if (message is! Map) return null;
    final header = message['header'];
    final hdrCode = (header is Map) ? (header['status_code'] as num?)?.toInt() : null;
    final hdrHint = (header is Map) ? header['hint'] as String? : null;
    if (_isMxmBlockedStatus(hdrCode, hdrHint)) {
      _mxmToken = null;
      _mxmBlockedUntilMs =
          DateTime.now().millisecondsSinceEpoch + _kMxmBreakerTtlMs;
      return null;
    }

    final body = message['body'];
    final calls = (body is Map) ? body['macro_calls'] : null;
    if (calls is! Map) return null;

    // Validate matched track metadata so Musixmatch fuzzy search never slips a wrong track.
    String candTitle = q.track;
    String candArtist = q.artist;
    double? candDur;
    bool isInstrumental = false;

    final trackCall = calls['matcher.track.get'];
    if (trackCall is Map) {
      final tMsg = trackCall['message'];
      final tBody = (tMsg is Map) ? tMsg['body'] : null;
      final trk = (tBody is Map) ? tBody['track'] : null;
      if (trk is Map) {
        final tn = (trk['track_name'] as String? ?? '').trim();
        final an = (trk['artist_name'] as String? ?? '').trim();
        if (tn.isNotEmpty) candTitle = tn;
        if (an.isNotEmpty) candArtist = an;
        final tl = (trk['track_length'] as num?)?.toDouble();
        if (tl != null && tl > 0) candDur = tl;
        if ((trk['instrumental'] as num?)?.toInt() == 1) {
          isInstrumental = true;
        }
      }
    }

    // Extract synced LRC subtitle body if present.
    String? subtitleBody;
    double? subDur;
    final subCall = calls['track.subtitles.get'];
    if (subCall is Map) {
      final sMsg = subCall['message'];
      final sBody = (sMsg is Map) ? sMsg['body'] : null;
      final subList = (sBody is Map) ? sBody['subtitle_list'] : null;
      if (subList is List && subList.isNotEmpty && subList.first is Map) {
        final subObj = (subList.first as Map)['subtitle'];
        if (subObj is Map) {
          final sb = (subObj['subtitle_body'] as String? ?? '').trim();
          if (sb.isNotEmpty) subtitleBody = sb;
          final sl = (subObj['subtitle_length'] as num?)?.toDouble();
          if (sl != null && sl > 0) subDur = sl;
        }
      }
    }

    // Extract plain lyrics body if present.
    String? plainBody;
    final lyrCall = calls['track.lyrics.get'];
    if (lyrCall is Map) {
      final lMsg = lyrCall['message'];
      final lBody = (lMsg is Map) ? lMsg['body'] : null;
      final lyr = (lBody is Map) ? lBody['lyrics'] : null;
      if (lyr is Map) {
        if ((lyr['instrumental'] as num?)?.toInt() == 1) {
          isInstrumental = true;
        }
        final rawPlain = (lyr['lyrics_body'] as String? ?? '').trim();
        if (rawPlain.isNotEmpty) {
          plainBody = cleanMusixmatchLyrics(rawPlain);
        }
      }
    }

    LyricsData? parsed;
    if (subtitleBody != null && subtitleBody.isNotEmpty) {
      final lrc = parseLrcContent(
        subtitleBody,
        trackDurationSec: t.durationSec > 0 ? t.durationSec : null,
      );
      if (lrc != null && lrc.isNotEmpty) {
        parsed = lrc.copyWith(
          plain: (plainBody != null && plainBody.isNotEmpty)
              ? plainBody
              : lrc.plain,
          duration: subDur ?? candDur ?? lrc.duration,
          provider: 'musixmatch',
        );
      }
    }
    if (parsed == null) {
      if (isInstrumental) {
        parsed = LyricsData(
          instrumental: true,
          duration: candDur,
          provider: 'musixmatch',
        );
      } else if (plainBody != null && plainBody.isNotEmpty) {
        parsed = LyricsData(
          plain: plainBody,
          duration: candDur,
          provider: 'musixmatch',
        );
      }
    }
    if (parsed == null || parsed.isEmpty) return null;

    final aligned = alignLyrics(parsed, t);
    if (aligned.isEmpty) return null;

    final score = _scoreLyricsMetadata(
      q: q,
      candTitle: candTitle,
      candArtist: candArtist,
      targetDur: t.durationSec,
      candDur: subDur ?? candDur,
      hasSynced: aligned.synced.isNotEmpty,
      isInstrumental: aligned.instrumental,
    );
    if (score == null) return null;

    return _LyricsCandidate(provider: 'musixmatch', data: aligned, score: score);
  } catch (_) {
    return null;
  }
}

// ───────────────────────── Provider 3: YouTube Music MPLY

String? _findMplyBrowseId(dynamic node) {
  if (node is Map) {
    final be = node['browseEndpoint'];
    if (be is Map) {
      final bid = be['browseId'];
      if (bid is String && bid.startsWith('MPLY')) return bid;
    }
    for (final v in node.values) {
      final found = _findMplyBrowseId(v);
      if (found != null) return found;
    }
  } else if (node is List) {
    for (final item in node) {
      final found = _findMplyBrowseId(item);
      if (found != null) return found;
    }
  }
  return null;
}

void _collectYtmTimedAndPlain(
  dynamic node,
  List<LyricLine> timedOut,
  List<String> plainOut,
) {
  if (node is Map) {
    final timed = node['timedLyricsData'];
    if (timed is List) {
      for (final item in timed) {
        if (item is! Map) continue;
        final text = (item['lyricLine'] as String? ?? '').trim();
        final cue = item['cueRange'];
        if (cue is! Map) continue;
        final startMsRaw = cue['startTimeMilliseconds'];
        final startMs = startMsRaw is num
            ? startMsRaw.toDouble()
            : double.tryParse('$startMsRaw');
        if (startMs == null || startMs < 0) continue;
        timedOut.add(
          LyricLine(
            timeSec: (startMs / 1000.0 * 1000.0).round() / 1000.0,
            text: text,
          ),
        );
      }
    }

    final shelf = node['musicDescriptionShelfRenderer'];
    if (shelf is Map) {
      final desc = shelf['description'];
      final runs = (desc is Map) ? desc['runs'] : null;
      if (runs is List) {
        final buf = StringBuffer();
        for (final r in runs) {
          if (r is Map && r['text'] is String) {
            buf.write(r['text'] as String);
          }
        }
        final text = buf.toString().trim();
        if (text.isNotEmpty) plainOut.add(text);
      }
    }

    for (final v in node.values) {
      _collectYtmTimedAndPlain(v, timedOut, plainOut);
    }
  } else if (node is List) {
    for (final item in node) {
      _collectYtmTimedAndPlain(item, timedOut, plainOut);
    }
  }
}

/// Parses a YouTube Music `browse` response for an `MPLY...` lyrics endpoint.
@visibleForTesting
LyricsData? parseYtmLyricsBrowsePayload(Map<String, dynamic> browse) {
  final timed = <LyricLine>[];
  final plains = <String>[];
  _collectYtmTimedAndPlain(browse, timed, plains);

  if (timed.isNotEmpty) {
    final merged = mergeNearbyLyricsLines(timed);
    final nonEmpty =
        merged.map((l) => l.text.trim()).where((s) => s.isNotEmpty).toList();
    if (nonEmpty.isNotEmpty) {
      return LyricsData(
        plain: nonEmpty.join('\n'),
        synced: merged,
        provider: 'ytm',
        aligned: true,
      );
    }
  }

  if (plains.isNotEmpty) {
    final raw = plains.first.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final lines = raw.split('\n').toList();
    while (lines.isNotEmpty) {
      final last = lines.last.trim().toLowerCase();
      if (last.isEmpty ||
          last.startsWith('source:') ||
          last.startsWith('источник:')) {
        lines.removeLast();
      } else {
        break;
      }
    }
    final cleaned = lines.join('\n').trim();
    if (cleaned.length >= 20) {
      return LyricsData(
        plain: cleaned,
        provider: 'ytm',
      );
    }
  }
  return null;
}

bool _looksLikeYouTubeId(String id) =>
    RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(id.trim());

Future<_LyricsCandidate?> _fetchYtmLyricsCandidate(Track t) async {
  if (t.source != 'youtube' || !_looksLikeYouTubeId(t.id)) return null;

  const ytmHeaders = {
    'Content-Type': 'application/json',
    'User-Agent': kCatalogDesktopUa,
    'Origin': 'https://music.youtube.com',
    'Referer': 'https://music.youtube.com/',
    'X-YouTube-Client-Name': '67',
    'X-YouTube-Client-Version': '1.20250115.01.00',
  };
  const ctx = {
    'client': {
      'clientName': 'WEB_REMIX',
      'clientVersion': '1.20250115.01.00',
      'hl': 'en',
      'gl': 'US',
    },
  };

  try {
    final nextResp = await _http
        .post(
          Uri.parse('https://music.youtube.com/youtubei/v1/next?prettyPrint=false'),
          headers: ytmHeaders,
          body: jsonEncode({
            'context': ctx,
            'videoId': t.id.trim(),
            'isAudioOnly': true,
          }),
        )
        .timeout(const Duration(seconds: 4));
    if (nextResp.statusCode != 200) return null;
    final nextJson = jsonDecode(utf8.decode(nextResp.bodyBytes));
    final mplyId = _findMplyBrowseId(nextJson);
    if (mplyId == null || mplyId.isEmpty) return null;

    final browseResp = await _http
        .post(
          Uri.parse(
            'https://music.youtube.com/youtubei/v1/browse?prettyPrint=false',
          ),
          headers: ytmHeaders,
          body: jsonEncode({
            'context': ctx,
            'browseId': mplyId,
          }),
        )
        .timeout(const Duration(seconds: 4));
    if (browseResp.statusCode != 200) return null;
    final browseJson = jsonDecode(utf8.decode(browseResp.bodyBytes));
    if (browseJson is! Map) return null;

    final parsed = parseYtmLyricsBrowsePayload(
      Map<String, dynamic>.from(browseJson),
    );
    if (parsed == null || parsed.isEmpty) return null;

    // YTM lyrics come directly from the exact playing `videoId`, so timing is authoritative.
    final score = parsed.synced.isNotEmpty ? 1.32 : 0.92;
    return _LyricsCandidate(provider: 'ytm', data: parsed, score: score);
  } catch (_) {
    return null;
  }
}

// ───────────────────────── Provider 4: NetEase Cloud Music

Future<_LyricsCandidate?> _fetchNeteaseCandidate(
  Track t,
  CleanedTrackQuery q,
) async {
  if (q.track.isEmpty) return null;
  final searchTerm = q.artist.isNotEmpty ? '${q.artist} ${q.track}' : q.track;
  const headers = {
    'User-Agent': kCatalogDesktopUa,
    'Referer': 'https://music.163.com/',
    'Origin': 'https://music.163.com',
    'Accept': 'application/json',
  };

  try {
    final formBody = Uri(queryParameters: {
      's': searchTerm,
      'type': '1',
      'offset': '0',
      'limit': '8',
    }).query;
    final searchResp = await _http
        .post(
          Uri.parse('https://music.163.com/api/search/get'),
          headers: {
            ...headers,
            'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8',
          },
          body: formBody,
        )
        .timeout(const Duration(seconds: 5));
    if (searchResp.statusCode != 200) return null;

    final searchJson =
        jsonDecode(utf8.decode(searchResp.bodyBytes, allowMalformed: true));
    if (searchJson is! Map) return null;
    final result = searchJson['result'];
    final songs = (result is Map) ? result['songs'] : null;
    if (songs is! List || songs.isEmpty) return null;

    int? bestId;
    double bestMetaScore = -999.0;
    double? bestDur;

    for (final raw in songs.take(8)) {
      if (raw is! Map) continue;
      final id = (raw['id'] as num?)?.toInt();
      final name = (raw['name'] as String? ?? '').trim();
      if (id == null || name.isEmpty) continue;
      final artistsRaw = raw['artists'];
      final artistNames = <String>[
        if (artistsRaw is List)
          for (final a in artistsRaw)
            if (a is Map && (a['name'] as String? ?? '').trim().isNotEmpty)
              (a['name'] as String).trim(),
      ];
      final artistStr = artistNames.join(', ');
      final durMs = (raw['duration'] as num?)?.toDouble();
      final durSec = (durMs != null && durMs > 0) ? durMs / 1000.0 : null;

      final sc = _scoreLyricsMetadata(
        q: q,
        candTitle: name,
        candArtist: artistStr,
        targetDur: t.durationSec,
        candDur: durSec,
        hasSynced: false,
        isInstrumental: false,
      );
      if (sc != null && sc > bestMetaScore) {
        bestMetaScore = sc;
        bestId = id;
        bestDur = durSec;
      }
    }

    if (bestId == null) return null;

    final lyrResp = await _http
        .get(
          Uri.https('music.163.com', '/api/song/lyric', {
            'id': '$bestId',
            'lv': '1',
            'kv': '1',
            'tv': '-1',
          }),
          headers: headers,
        )
        .timeout(const Duration(seconds: 5));
    if (lyrResp.statusCode != 200) return null;

    final lyrJson = jsonDecode(utf8.decode(lyrResp.bodyBytes));
    if (lyrJson is! Map) return null;
    if (lyrJson['uncollected'] == true) return null;

    if (lyrJson['pureMusic'] == true || lyrJson['nolyric'] == true) {
      return _LyricsCandidate(
        provider: 'netease',
        data: LyricsData(
          instrumental: true,
          duration: bestDur,
          provider: 'netease',
        ),
        score: bestMetaScore + 0.18,
      );
    }

    final lrcObj = lyrJson['lrc'];
    final lrcText = (lrcObj is Map) ? (lrcObj['lyric'] as String? ?? '').trim() : '';
    if (lrcText.isEmpty) return null;
    if (lrcText.contains('纯音乐，请欣赏')) {
      return _LyricsCandidate(
        provider: 'netease',
        data: LyricsData(
          instrumental: true,
          duration: bestDur,
          provider: 'netease',
        ),
        score: bestMetaScore + 0.18,
      );
    }

    final parsed = parseLrcContent(
      lrcText,
      trackDurationSec: t.durationSec > 0 ? t.durationSec : null,
    );
    if (parsed == null || parsed.isEmpty) return null;

    final nonEmptyLines = parsed.synced.isNotEmpty
        ? parsed.synced.where((l) => l.text.trim().isNotEmpty).length
        : parsed.plain
            .split('\n')
            .where((l) => l.trim().isNotEmpty)
            .length;
    if (nonEmptyLines < 3) return null;

    final withMeta = parsed.copyWith(
      duration: bestDur ?? parsed.duration,
      provider: 'netease',
    );
    final aligned = alignLyrics(withMeta, t);
    if (aligned.isEmpty) return null;

    final finalScore =
        bestMetaScore + (aligned.synced.isNotEmpty ? 0.30 : 0.0);
    return _LyricsCandidate(provider: 'netease', data: aligned, score: finalScore);
  } catch (_) {
    return null;
  }
}

// ───────────────────────── Provider 5: Genius Keyless HTML Extractor

const List<String> _kGeniusPseudoArtists = [
  'genius english translations',
  'genius romanizations',
  'genius translations',
  'genius russian translations',
  'genius tr',
  'genius brasil',
  'genius france',
  'genius deutschland',
  'genius italia',
  'genius polska',
  'genius japan',
  'genius korea',
  'genius türkçe',
  'genius espana',
  'genius español',
];

bool _isGeniusPseudoArtist(String artist) {
  final low = artist.trim().toLowerCase();
  if (low.isEmpty) return false;
  for (final p in _kGeniusPseudoArtists) {
    if (low == p || low.contains(p)) return true;
  }
  return low.startsWith('genius ') &&
      (low.contains('translation') || low.contains('romanization'));
}

const int _kMaxGeniusHtmlBytes = 2 * 1024 * 1024;

bool _isAllowedGeniusSongUrl(String raw) {
  final s = raw.trim();
  if (s.isEmpty || s.length > 1024) return false;
  for (final cu in s.codeUnits) {
    if (cu <= 0x20 || cu == 0x7F) return false;
  }
  final uri = Uri.tryParse(s);
  if (uri == null || uri.scheme.toLowerCase() != 'https') return false;
  if (uri.userInfo.isNotEmpty) return false;
  if (uri.hasPort && uri.port != 443) return false;
  final host = uri.host.toLowerCase();
  if (host.isEmpty || host.endsWith('.') || host.contains(':')) return false;
  return host == 'genius.com' || host.endsWith('.genius.com');
}

@visibleForTesting
bool isAllowedGeniusSongUrlForTest(String raw) => _isAllowedGeniusSongUrl(raw);

final RegExp _geniusContainerStartRe = RegExp(
  r'<div\b[^>]*data-lyrics-container\s*=\s*"true"[^>]*>',
  caseSensitive: false,
);
final RegExp _geniusDivTagRe = RegExp(r'<(/?)div\b([^>]*)>', caseSensitive: false);
final RegExp _geniusBrTagRe = RegExp(r'<br\s*/?>', caseSensitive: false);
final RegExp _geniusBlockEndRe = RegExp(r'</(p|div|li|h[1-6])>', caseSensitive: false);
final RegExp _geniusAnyTagRe = RegExp(r'<[^>]+>');

/// Extracts clean plain lyrics from a Genius song HTML page (`data-lyrics-container="true"`),
/// handling nested `<div>` blocks, skipping `data-exclude-from-selection="true"` headers,
/// decoding HTML entities, and stripping Genius contributor/Embed boilerplate.
@visibleForTesting
String? extractGeniusLyricsFromHtml(String html) {
  final chunks = <String>[];
  var searchFrom = 0;

  while (searchFrom < html.length) {
    final startIter = _geniusContainerStartRe.allMatches(html, searchFrom).iterator;
    if (!startIter.moveNext()) break;
    final startMatch = startIter.current;
    final contentStart = startMatch.end;

    // Walk nested divs zero-copy via `allMatches` to find the matching closing
    // `</div>`, skipping excluded subtrees in O(N) total time.
    var depth = 1;
    var excludeDepth = 0;
    var cursor = contentStart;
    final sb = StringBuffer();

    for (final tagMatch in _geniusDivTagRe.allMatches(html, contentStart)) {
      if (excludeDepth == 0) {
        sb.write(html.substring(cursor, tagMatch.start));
      }

      final isClose = tagMatch.group(1) == '/';
      final attrs = (tagMatch.group(2) ?? '').toLowerCase();
      if (!isClose) {
        depth++;
        if (excludeDepth > 0) {
          excludeDepth++;
        } else if (attrs.contains('data-exclude-from-selection="true"') ||
            attrs.contains("data-exclude-from-selection='true'")) {
          excludeDepth = 1;
        }
      } else {
        depth--;
        if (excludeDepth > 0) {
          excludeDepth--;
        } else if (depth > 0) {
          sb.write('\n');
        }
      }
      cursor = tagMatch.end;
      if (depth == 0) break;
    }

    if (depth > 0) {
      if (excludeDepth == 0 && cursor < html.length) {
        sb.write(html.substring(cursor));
      }
      cursor = html.length;
    }

    searchFrom = cursor;

    var rawBlock = sb.toString();
    rawBlock = rawBlock.replaceAll(_geniusBrTagRe, '\n');
    rawBlock = rawBlock.replaceAll(_geniusBlockEndRe, '\n');
    rawBlock = rawBlock.replaceAll(_geniusAnyTagRe, '');
    rawBlock = decodeHtmlEntities(rawBlock);
    final trimmed = rawBlock.trim();
    if (trimmed.isNotEmpty) chunks.add(trimmed);
  }

  if (chunks.isEmpty) return null;

  final combined = chunks
      .join('\n')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n');

  final outLines = <String>[];
  var nonEmptyCount = 0;

  for (var line in combined.split('\n')) {
    line = line.replaceAll('\u00A0', ' ').trim();
    if (line.isEmpty) {
      if (outLines.isNotEmpty && outLines.last.isNotEmpty) {
        outLines.add('');
      }
      continue;
    }

    // Strip Genius header banner (`12 ContributorsSong Title Lyrics` or `Read More`).
    if (nonEmptyCount < 3) {
      if (RegExp(r'^\d+\s+Contributors\b', caseSensitive: false).hasMatch(line) ||
          line.toLowerCase() == 'translations' ||
          line.toLowerCase() == 'read more' ||
          line.toLowerCase().endsWith(' lyrics')) {
        continue;
      }
    }

    // Strip inline or standalone trailing `You might also like` / `123Embed`.
    if (line.toLowerCase() == 'you might also like' ||
        line.toLowerCase() == 'see live' ||
        line.toLowerCase().startsWith('get tickets as low as')) {
      continue;
    }
    line = line.replaceFirst(RegExp(r'\d*Embed$'), '').trim();
    if (line.isEmpty) continue;

    outLines.add(line);
    nonEmptyCount++;
  }

  while (outLines.isNotEmpty && outLines.last.isEmpty) {
    outLines.removeLast();
  }

  if (nonEmptyCount < 3 || nonEmptyCount > 180) return null;
  final text = outLines.join('\n').trim();
  if (text.length < 20) return null;
  return text;
}

Future<_LyricsCandidate?> _fetchGeniusCandidate(
  Track t,
  CleanedTrackQuery q,
) async {
  if (q.track.isEmpty) return null;
  final searchTerm = q.artist.isNotEmpty ? '${q.artist} ${q.track}' : q.track;
  const jsonHeaders = {
    'User-Agent': kCatalogDesktopUa,
    'Accept': 'application/json',
  };

  List<Map<String, dynamic>> extractHits(dynamic decoded) {
    final hits = <Map<String, dynamic>>[];
    if (decoded is! Map) return hits;
    final resp = decoded['response'];
    if (resp is! Map) return hits;
    final sections = resp['sections'];
    if (sections is List) {
      for (final sec in sections) {
        if (sec is! Map) continue;
        final secType = (sec['type'] as String? ?? '').toLowerCase();
        if (secType.isNotEmpty && secType != 'song' && secType != 'top_hit') {
          continue;
        }
        final secHits = sec['hits'];
        if (secHits is! List) continue;
        for (final h in secHits) {
          if (h is! Map) continue;
          if (h['type'] != null && h['type'] != 'song') continue;
          final res = h['result'];
          if (res is Map) {
            hits.add(Map<String, dynamic>.from(res));
          }
        }
      }
    }
    final directHits = resp['hits'];
    if (directHits is List) {
      for (final h in directHits) {
        if (h is Map && h['result'] is Map) {
          hits.add(Map<String, dynamic>.from(h['result'] as Map));
        }
      }
    }
    return hits;
  }

  try {
    var hits = <Map<String, dynamic>>[];
    for (final ep in const ['/api/search/song', '/api/search/multi']) {
      final resp = await _http
          .get(
            Uri.https('genius.com', ep, {'q': searchTerm}),
            headers: jsonHeaders,
          )
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) continue;
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      hits = extractHits(decoded);
      if (hits.isNotEmpty) break;
    }
    if (hits.isEmpty) return null;

    String? bestUrl;
    double bestScore = -999.0;

    for (final hit in hits.take(10)) {
      final url = (hit['url'] as String? ?? '').trim();
      if (!_isAllowedGeniusSongUrl(url)) continue;

      final title = (hit['title'] as String? ??
              hit['title_with_featured'] as String? ??
              '')
          .trim();
      final primaryArtist = (hit['primary_artist'] is Map)
          ? ((hit['primary_artist'] as Map)['name'] as String? ?? '').trim()
          : '';
      final artistNames = (hit['artist_names'] as String? ?? primaryArtist).trim();

      if (title.isEmpty) continue;
      if (_isGeniusPseudoArtist(primaryArtist) ||
          _isGeniusPseudoArtist(artistNames)) {
        continue;
      }

      final sc = _scoreLyricsMetadata(
        q: q,
        candTitle: title,
        candArtist: artistNames.isNotEmpty ? artistNames : primaryArtist,
        targetDur: t.durationSec,
        candDur: null,
        hasSynced: false,
        isInstrumental: false,
      );
      if (sc != null && sc > bestScore) {
        bestScore = sc;
        bestUrl = url;
      }
    }

    if (bestUrl == null) return null;

    String? currentUrl = bestUrl;
    List<int>? pageBytes;
    for (var hop = 0; hop < 4; hop++) {
      if (currentUrl == null || !_isAllowedGeniusSongUrl(currentUrl)) {
        return null;
      }
      final uri = Uri.parse(currentUrl);
      final req = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll(const {
          'User-Agent': kCatalogDesktopUa,
          'Accept': 'text/html,application/xhtml+xml',
        });
      final res = await _http.send(req).timeout(const Duration(seconds: 6));
      final status = res.statusCode;
      if (status == 301 ||
          status == 302 ||
          status == 303 ||
          status == 307 ||
          status == 308) {
        unawaited(res.stream.drain<void>().catchError((_) {}));
        final loc = res.headers['location']?.trim();
        if (loc == null || loc.isEmpty) return null;
        currentUrl = uri.resolve(loc).toString();
        continue;
      }
      if (status != 200) {
        unawaited(res.stream.drain<void>().catchError((_) {}));
        return null;
      }
      final contentLength = res.contentLength;
      if (contentLength != null && contentLength > _kMaxGeniusHtmlBytes) {
        unawaited(res.stream.drain<void>().catchError((_) {}));
        return null;
      }
      final builder = BytesBuilder(copy: false);
      var total = 0;
      await for (final chunk in res.stream.timeout(const Duration(seconds: 6))) {
        total += chunk.length;
        if (total > _kMaxGeniusHtmlBytes) return null;
        builder.add(chunk);
      }
      pageBytes = builder.takeBytes();
      break;
    }
    if (pageBytes == null || pageBytes.isEmpty) return null;

    final html = utf8.decode(pageBytes, allowMalformed: true);
    final extracted = extractGeniusLyricsFromHtml(html);
    if (extracted == null) return null;

    return _LyricsCandidate(
      provider: 'genius',
      data: LyricsData(plain: extracted, provider: 'genius'),
      score: bestScore,
    );
  } catch (_) {
    return null;
  }
}

// ───────────────────────── Orchestrator (Stage 1 -> optional Stage 2 -> ranking)

List<_LyricsCandidate> _rankAndDedupe(List<_LyricsCandidate> raw) {
  if (raw.isEmpty) return const [];
  final sorted = List<_LyricsCandidate>.from(raw)
    ..sort((a, b) {
      // Synced cues always beat plain text.
      if (a.isSynced != b.isSynced) {
        return a.isSynced ? -1 : 1;
      }
      final sc = b.score.compareTo(a.score);
      if (sc.abs() > 0.02) return sc;
      return _providerPriority(b.provider).compareTo(_providerPriority(a.provider));
    });

  final primaryByProvider = <_LyricsCandidate>[];
  final secondaryByProvider = <_LyricsCandidate>[];
  final seenProviderKindFp = <String>{};
  final seenProvider = <String>{};

  for (final c in sorted) {
    final fp = _lyricsContentFingerprint(c.data);
    final kind = c.isSynced
        ? 's'
        : (c.data.instrumental ? 'i' : 'p');
    if (!seenProviderKindFp.add('${c.provider}|$kind|$fp')) continue;
    // Place the best candidate from each distinct provider ahead of secondary
    // variants from the same provider so `alt` cycling switches providers first.
    if (seenProvider.add(c.provider)) {
      primaryByProvider.add(c);
    } else {
      secondaryByProvider.add(c);
    }
  }
  return <_LyricsCandidate>[...primaryByProvider, ...secondaryByProvider];
}

void _putPoolCache(
  String trackKey,
  List<_LyricsCandidate> candidates,
  bool hasStage2,
) {
  _candidatePoolCache.remove(trackKey);
  while (_candidatePoolCache.length >= _kPoolCacheMaxTracks) {
    _candidatePoolCache.remove(_candidatePoolCache.keys.first);
  }
  _candidatePoolCache[trackKey] = _PoolCacheEntry(
    candidates,
    hasStage2,
    DateTime.now().millisecondsSinceEpoch,
  );
}

String _candidateKindKey(LyricsData data) =>
    data.synced.isNotEmpty ? 's' : (data.instrumental ? 'i' : 'p');

/// Ensures that the lyrics originally displayed on `alt == 0` stay pinned at
/// index `0` of the full Stage 1+2 pool so cycling `0 -> 1 -> ... -> 0` ALWAYS
/// yields genuinely different providers first and returns bit-for-bit to the
/// original lyrics on wrap-around.
List<_LyricsCandidate> _pinInitialCandidateAtZero(
  List<_LyricsCandidate> ranked,
  (LyricsData, String?)? anchorInitial,
) {
  if (anchorInitial == null || anchorInitial.$1.isEmpty) return ranked;
  final anchorData = anchorInitial.$1;
  final anchorKind = _candidateKindKey(anchorData);
  final anchorFp = _lyricsContentFingerprint(anchorData);
  final anchorProv = (anchorData.provider ?? anchorInitial.$2 ?? 'lrclib')
      .trim()
      .toLowerCase();

  final matchIdx = ranked.indexWhere((c) {
    final kind = _candidateKindKey(c.data);
    final fp = _lyricsContentFingerprint(c.data);
    return kind == anchorKind && fp == anchorFp;
  });

  if (matchIdx == 0) return ranked;
  if (matchIdx > 0) {
    final list = List<_LyricsCandidate>.from(ranked);
    final matched = list.removeAt(matchIdx);
    list.insert(0, matched);
    return list;
  }
  return <_LyricsCandidate>[
    _LyricsCandidate(
      provider: anchorProv.isEmpty ? 'lrclib' : anchorProv,
      data: anchorData,
      score: 99.0,
    ),
    ...ranked,
  ];
}

/// Resolves lyrics directly on the client device across LRCLIB, Musixmatch,
/// YouTube Music (`MPLY`), NetEase, and Genius — with 7-day persistent caching
/// and deterministic `alt` cycling across ranked providers.
///
/// Returns `(LyricsData, providerLabel)` or `null` if no client provider matched.
Future<(LyricsData, String?)?> resolveLyricsLocally(
  Track t, {
  bool refresh = false,
  int alt = 0,
  (LyricsData, String?)? anchorInitial,
  bool forceNetworkReload = false,
}) async {
  if (kIsWeb) return null;
  if (t.title.trim().isEmpty && t.artist.trim().isEmpty) return null;

  final trackKey = lyricsTrackKey(t);
  final normalizedAlt = alt < 0 ? 0 : alt;

  // 1. Persistent 7-day disk cache hit (only on initial `alt == 0` non-refresh calls).
  if (!refresh && !forceNetworkReload && normalizedAlt == 0) {
    final diskHit = await _readDiskLyrics(trackKey);
    if (diskHit != null && diskHit.isNotEmpty) {
      final aligned = alignLyrics(diskHit, t);
      if (aligned.isNotEmpty) {
        final label = formatLyricsProvider(aligned.provider) ?? 'LRCLIB';
        return (aligned, label);
      }
    }
  }

  // 2. Reuse warm full (Stage 1 + Stage 2) candidate pool for ANY `alt` —
  //    including wrapping back to `alt == 0` — so returning to the original
  //    provider is instant, deterministic, and never corrupts the lyrics or cache.
  final now = DateTime.now().millisecondsSinceEpoch;
  if (!forceNetworkReload) {
    final pooled = _candidatePoolCache[trackKey];
    if (pooled != null &&
        now - pooled.storedAtMs <= _kPoolCacheTtlMs &&
        pooled.hasStage2 &&
        pooled.candidates.isNotEmpty) {
      final chosen = pooled.candidates[normalizedAlt % pooled.candidates.length];
      final aligned = alignLyrics(chosen.data, t);
      final outData = aligned.isNotEmpty ? aligned : chosen.data;
      return (
        outData,
        formatLyricsProvider(outData.provider ?? chosen.provider) ?? chosen.provider,
      );
    }
  }

  final q = analyzeTrackQuery(t.title, t.artist);
  if (q.track.isEmpty) return null;

  // Test hook for deterministic multi-provider switching tests.
  final testOverride = debugClientLyricsCandidatesOverride;
  if (testOverride != null) {
    final stage1Raw = await testOverride(t, stage2: false) ?? const [];
    var collected = <_LyricsCandidate>[
      for (var i = 0; i < stage1Raw.length; i++)
        _LyricsCandidate(
          provider: stage1Raw[i].$2,
          data: alignLyrics(stage1Raw[i].$1, t),
          score: 1.0 - i * 0.05,
        ),
    ];
    collected = collected.where((c) => c.data.isNotEmpty).toList();
    var ranked = _rankAndDedupe(collected);
    if (normalizedAlt == 0 && !forceNetworkReload && ranked.isNotEmpty && ranked.first.isSynced) {
      _putPoolCache(trackKey, ranked, false);
      final top = ranked.first;
      return (top.data, formatLyricsProvider(top.provider) ?? top.provider);
    }
    final stage2Raw = await testOverride(t, stage2: true) ?? const [];
    for (var i = 0; i < stage2Raw.length; i++) {
      final aligned = alignLyrics(stage2Raw[i].$1, t);
      if (aligned.isNotEmpty) {
        collected.add(_LyricsCandidate(
          provider: stage2Raw[i].$2,
          data: aligned,
          score: 0.9 - i * 0.05,
        ));
      }
    }
    ranked = _pinInitialCandidateAtZero(_rankAndDedupe(collected), anchorInitial);
    _putPoolCache(trackKey, ranked, true);
    if (ranked.isEmpty) return null;
    final chosen = ranked[normalizedAlt % ranked.length];
    return (chosen.data, formatLyricsProvider(chosen.provider) ?? chosen.provider);
  }

  // Remember any Stage-1 fast-exit top candidate as an implicit anchor if the
  // caller did not provide one explicitly.
  final existingPooled = _candidatePoolCache[trackKey];
  final effectiveAnchor = anchorInitial ??
      (normalizedAlt > 0 &&
              existingPooled != null &&
              existingPooled.candidates.isNotEmpty
          ? (
              existingPooled.candidates.first.data,
              formatLyricsProvider(existingPooled.candidates.first.provider) ??
                  existingPooled.candidates.first.provider,
            )
          : null);

  // 3. Stage 1 (parallel): LRCLIB + Musixmatch + YouTube Music MPLY.
  final stage1Results = await Future.wait<List<_LyricsCandidate>>([
    _fetchLrclibCandidates(t, q).catchError((_) => <_LyricsCandidate>[]),
    _fetchMusixmatchCandidate(t, q)
        .then((c) => c == null ? <_LyricsCandidate>[] : <_LyricsCandidate>[c])
        .catchError((_) => <_LyricsCandidate>[]),
    if (t.source == 'youtube')
      _fetchYtmLyricsCandidate(t)
          .then((c) => c == null ? <_LyricsCandidate>[] : <_LyricsCandidate>[c])
          .catchError((_) => <_LyricsCandidate>[]),
  ]);

  final collected = <_LyricsCandidate>[
    for (final list in stage1Results) ...list,
  ];
  var ranked = _rankAndDedupe(collected);

  final hasStrongSynced =
      ranked.isNotEmpty && ranked.first.isSynced && ranked.first.score >= 0.85;
  final hasStrongInstrumental = ranked.isNotEmpty &&
      ranked.first.data.instrumental &&
      ranked.first.score >= 0.90;

  // Fast exit on `alt == 0` when Stage 1 already found strong synced/instrumental lyrics.
  if (normalizedAlt == 0 && (hasStrongSynced || hasStrongInstrumental)) {
    _putPoolCache(trackKey, ranked, false);
    final top = ranked.first;
    await _writeDiskLyrics(trackKey, top.data);
    return (top.data, formatLyricsProvider(top.provider) ?? 'LRCLIB');
  }

  // 4. Stage 2 (parallel): NetEase + Genius.
  final stage2Results = await Future.wait<_LyricsCandidate?>([
    _fetchNeteaseCandidate(t, q).catchError((_) => null),
    _fetchGeniusCandidate(t, q).catchError((_) => null),
  ]);
  for (final c in stage2Results) {
    if (c != null) collected.add(c);
  }

  ranked = _pinInitialCandidateAtZero(_rankAndDedupe(collected), effectiveAnchor);
  _putPoolCache(trackKey, ranked, true);

  if (ranked.isEmpty) return null;

  if (normalizedAlt == 0) {
    final top = ranked.first;
    await _writeDiskLyrics(trackKey, top.data);
    return (top.data, formatLyricsProvider(top.provider) ?? 'LRCLIB');
  }

  final chosen = ranked[normalizedAlt % ranked.length];
  return (
    chosen.data,
    formatLyricsProvider(chosen.provider) ?? chosen.provider,
  );
}
