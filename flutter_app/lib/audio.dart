// Playback lives here, in the audio_service handler: it owns the queue (one source of
// truth, survives the UI being killed), supports dual-deck equal-power crossfade,
// loudness normalization, next-track audio prewarming, endless My Wave refill,
// and Android Auto MediaBrowser navigation.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
// ignore: depend_on_referenced_packages
import 'package:audio_session/audio_session.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';

import 'album_page.dart' show prefetchTrackAlbum;
import 'api.dart' show Api;
import 'art.dart' show prefetchArt, sanitizeRemoteArtUrl;
import 'history.dart' show listenHistory, recordHistory;
import 'i18n.dart' show tr;
import 'listen_buckets.dart';
import 'local_http.dart' show createLocalDirectHttpClient;
import 'music_folder.dart' show isPlaceholderOfflineTrack;
import 'offline_manager.dart' show OfflineManager;
import 'settings_page.dart' show incognitoOn;
import 'smart_wave.dart' show isValidCatalogTrackId, recordWaveOutcome, smartWave;
import 'src/rust/api/core.dart';
import 'src/rust/api/core.dart' as core_api show search;
import 'src/rust/api/library.dart' show PlaylistInfo, favorites, getSetting, importedTracks, playlists, recordListen, setSetting;
import 'sync.dart' show scheduleSync;
import 'wave_feedback.dart' show WaveFeedback;

const String lastPlaybackSettingKey = 'last_playback_v1';
const String universalEqSettingKey = 'eq_gains_v1';
const String trackEqOverridesSettingKey = 'eq_track_overrides_v1';
const int maxTrackEqOverrides = 400;
const String trackSourceOverridesSettingKey = 'track_source_overrides_v1';
const int maxTrackSourceOverrides = 500;
const String nextTrackPrefetchModeSettingKey = 'next_track_prefetch_mode_v1';

/// Policy for automatic next-track disk prefetch on native clients.
enum NextTrackPrefetchMode {
  always('always'),
  wifi('wifi'),
  off('off');

  const NextTrackPrefetchMode(this.wire);
  final String wire;

  static NextTrackPrefetchMode parse(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'wifi':
        return NextTrackPrefetchMode.wifi;
      case 'off':
        return NextTrackPrefetchMode.off;
      case 'always':
      default:
        return NextTrackPrefetchMode.always;
    }
  }
}

/// Active next-track disk prefetch policy (`always` default | `wifi` | `off`).
final ValueNotifier<NextTrackPrefetchMode> nextTrackPrefetchMode =
    ValueNotifier<NextTrackPrefetchMode>(NextTrackPrefetchMode.always);

/// Persists [mode] into `next_track_prefetch_mode_v1` and notifies listeners.
Future<void> setNextTrackPrefetchMode(NextTrackPrefetchMode mode) async {
  nextTrackPrefetchMode.value = mode;
  try {
    await setSetting(key: nextTrackPrefetchModeSettingKey, value: mode.wire);
  } catch (_) {}
}

/// Outcome of [PolyAudioHandler.replaceTrackInQueue].
enum TrackSourceReplaceResult {
  /// Replaced the currently active track in-place (preserving wave/queue state).
  replacedCurrent,
  /// Replaced one or more queued/pending occurrences without interrupting audio.
  replacedQueued,
  /// Track was not in the active queue, so the chosen version was started standalone.
  playedStandalone,
}

/// Replaces every occurrence matching [original] (by `source:id`) inside [list]
/// with [replacement], returning how many elements were updated.
int replaceMatchingTracksInList(
  List<Track> list,
  Track original,
  Track replacement,
) {
  var count = 0;
  for (var i = 0; i < list.length; i++) {
    final t = list[i];
    if (t.source == original.source && t.id == original.id) {
      list[i] = replacement;
      count++;
    }
  }
  return count;
}

/// Canonical stable key for per-track equalizer overrides.
String trackEqKey(Track t) => '${t.source}:${t.id}';

/// Canonical stable key for per-track source overrides (`source:id`).
String trackSourceKey(Track t) => '${t.source}:${t.id}';

/// Compact persisted replacement target for a track source override
/// (`track_source_overrides_v1`), stored without ephemeral stream/proxy URLs.
class TrackSourceOverride {
  const TrackSourceOverride({
    required this.source,
    required this.id,
    required this.title,
    required this.artist,
    this.artwork,
    required this.durationSec,
  });

  factory TrackSourceOverride.fromTrack(Track t) => TrackSourceOverride(
        source: t.source.trim(),
        id: t.id.trim(),
        title: t.title,
        artist: t.artist,
        artwork: (t.artwork != null && t.artwork!.trim().isNotEmpty)
            ? t.artwork!.trim()
            : null,
        durationSec: (t.durationSec.isFinite && t.durationSec > 0)
            ? t.durationSec
            : 0.0,
      );

  final String source;
  final String id;
  final String title;
  final String artist;
  final String? artwork;
  final double durationSec;

  String get key => '$source:$id';
}

/// Decodes a persisted `'track_source_overrides_v1'` JSON map safely.
Map<String, TrackSourceOverride> decodeTrackSourceOverridesJson(
  String? raw, {
  int maxEntries = maxTrackSourceOverrides,
}) {
  final out = <String, TrackSourceOverride>{};
  if (raw == null || raw.trim().isEmpty) return out;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return out;
    for (final entry in decoded.entries) {
      final k = entry.key?.toString().trim() ?? '';
      final v = entry.value;
      if (k.isEmpty || v is! Map) continue;
      final source = v['s'] is String ? (v['s'] as String).trim() : '';
      final id = v['i'] is String ? (v['i'] as String).trim() : '';
      if (source.isEmpty || id.isEmpty) continue;
      final targetKey = '$source:$id';
      if (targetKey == k) continue;
      final title = v['t'] is String ? v['t'] as String : '';
      final artist = v['a'] is String ? v['a'] as String : '';
      final rawArt = v['w'] is String ? (v['w'] as String).trim() : null;
      final artwork = (rawArt != null && rawArt.isNotEmpty) ? rawArt : null;
      final rawDur = v['d'] is num ? (v['d'] as num).toDouble() : 0.0;
      final durationSec = (rawDur.isFinite && rawDur > 0) ? rawDur : 0.0;
      out[k] = TrackSourceOverride(
        source: source,
        id: id,
        title: title,
        artist: artist,
        artwork: artwork,
        durationSec: durationSec,
      );
    }
    while (out.length > maxEntries) {
      out.remove(out.keys.first);
    }
  } catch (_) {}
  return out;
}

/// Encodes per-track source overrides compactly without ephemeral stream URLs.
String encodeTrackSourceOverridesJson(Map<String, TrackSourceOverride> map) {
  final clean = <String, Map<String, dynamic>>{};
  for (final entry in map.entries) {
    final k = entry.key.trim();
    final v = entry.value;
    if (k.isEmpty || v.source.isEmpty || v.id.isEmpty || k == v.key) continue;
    clean[k] = <String, dynamic>{
      's': v.source,
      'i': v.id,
      't': v.title,
      'a': v.artist,
      if (v.artwork != null && v.artwork!.isNotEmpty) 'w': v.artwork,
      'd': (v.durationSec.isFinite && v.durationSec > 0)
          ? double.parse(v.durationSec.toStringAsFixed(2))
          : 0,
    };
  }
  return jsonEncode(clean);
}

/// Inserts or updates [originalKey] -> [replacement] inside [map], flattening
/// transitive chains (`A -> B -> C` rewrites `A` to `C`), removing cycles and
/// self-loops, and LRU-trimming to [maxEntries].
void putTrackSourceOverride(
  Map<String, TrackSourceOverride> map, {
  required String originalKey,
  required TrackSourceOverride replacement,
  int maxEntries = maxTrackSourceOverrides,
}) {
  final orig = originalKey.trim();
  if (orig.isEmpty || replacement.source.isEmpty || replacement.id.isEmpty) {
    return;
  }
  final replKey = replacement.key;
  if (orig == replKey) {
    map.remove(orig);
    return;
  }

  // Rewrite any existing entry pointing to `orig` so chains flatten directly to
  // `replacement` and any resulting self-loop (`replKey -> replKey`) is removed.
  final toRewrite = <String>[];
  for (final entry in map.entries) {
    if (entry.value.key == orig) {
      toRewrite.add(entry.key);
    }
  }
  for (final k in toRewrite) {
    if (k == replKey) {
      map.remove(k);
    } else {
      map[k] = replacement;
    }
  }

  // Refresh LRU recency by reinserting at the tail.
  map.remove(orig);
  map[orig] = replacement;
  while (map.length > maxEntries) {
    map.remove(map.keys.first);
  }
}

/// Resolves the final preferred [TrackSourceOverride] for [startKey], following
/// any chains safely with a cycle guard. Returns null if no override applies.
TrackSourceOverride? resolveTrackSourceOverrideFromMap(
  Map<String, TrackSourceOverride> overrides,
  String startKey,
) {
  if (startKey.isEmpty || overrides.isEmpty) return null;
  var curKey = startKey;
  TrackSourceOverride? resolved;
  final visited = <String>{startKey};
  for (var hops = 0; hops < 16; hops++) {
    final next = overrides[curKey];
    if (next == null) break;
    final nextKey = next.key;
    if (nextKey == startKey) return null;
    if (!visited.add(nextKey)) break;
    resolved = next;
    curKey = nextKey;
  }
  return resolved;
}

/// Persists an `Always` track source override directly into the shared settings
/// store (`track_source_overrides_v1`), preserving chaining & LRU trimming.
Future<void> persistTrackSourceOverrideSetting({
  required Track original,
  required Track replacement,
}) async {
  final raw = await getSetting(key: trackSourceOverridesSettingKey)
      .catchError((_) => null);
  final map = decodeTrackSourceOverridesJson(raw);
  putTrackSourceOverride(
    map,
    originalKey: trackSourceKey(original),
    replacement: TrackSourceOverride.fromTrack(replacement),
  );
  await setSetting(
    key: trackSourceOverridesSettingKey,
    value: encodeTrackSourceOverridesJson(map),
  );
}

/// Builds the next shuffled round of [base] tracks when queue shuffle is active
/// on a multi-track playlist/favorites list, ensuring the first track of the new
/// round does not immediately repeat [avoidFirstKey].
List<Track> buildNextShuffledRound(
  List<Track> base, {
  String? avoidFirstKey,
  math.Random? rng,
}) {
  if (base.length <= 1) return const <Track>[];
  final round = List<Track>.of(base)..shuffle(rng ?? math.Random());
  if (avoidFirstKey != null &&
      '${round.first.source}:${round.first.id}' == avoidFirstKey) {
    final swapIdx = round.indexWhere(
      (t) => '${t.source}:${t.id}' != avoidFirstKey,
    );
    if (swapIdx > 0) {
      final tmp = round[0];
      round[0] = round[swapIdx];
      round[swapIdx] = tmp;
    }
  }
  return round;
}

/// Computes whether a queue should refill itself with another shuffled round of
/// its base playlist/favorites instead of appending radio recommendations.
bool shouldLoopShuffledBaseQueue({
  required bool shuffleOn,
  required bool isWave,
  required bool hasMoreCallback,
  required bool inRoom,
  required int baseLen,
}) =>
    shuffleOn && !isWave && !hasMoreCallback && !inRoom && baseLen > 1;

/// Decodes a persisted `'eq_track_overrides_v1'` JSON map safely.
Map<String, List<double>> decodeTrackEqOverridesJson(String? raw) {
  final out = <String, List<double>>{};
  if (raw == null || raw.trim().isEmpty) return out;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return out;
    for (final entry in decoded.entries) {
      final k = entry.key?.toString().trim() ?? '';
      final v = entry.value;
      if (k.isEmpty || v is! List || v.isEmpty) continue;
      final gains = <double>[];
      var ok = true;
      for (final x in v) {
        if (x is! num || !x.toDouble().isFinite) {
          ok = false;
          break;
        }
        gains.add(x.toDouble().clamp(-24.0, 24.0));
      }
      if (ok && gains.isNotEmpty) {
        out[k] = gains;
      }
    }
  } catch (_) {}
  return out;
}

/// Encodes per-track equalizer overrides compactly (2 decimal places).
String encodeTrackEqOverridesJson(Map<String, List<double>> map) {
  final clean = <String, List<double>>{};
  for (final entry in map.entries) {
    if (entry.key.isEmpty || entry.value.isEmpty) continue;
    clean[entry.key] = [
      for (final g in entry.value)
        double.parse(g.clamp(-24.0, 24.0).toStringAsFixed(2)),
    ];
  }
  return jsonEncode(clean);
}

/// Resolves effective equalizer band gains for [track]: returns the saved
/// per-track override when present, otherwise falls back to [universal].
List<double> resolveEffectiveEqGains({
  required Track? track,
  required List<double>? universal,
  required Map<String, List<double>> overrides,
  required int bandCount,
}) {
  if (bandCount <= 0) return const <double>[];
  final source = (track != null ? overrides[trackEqKey(track)] : null) ??
      universal ??
      const <double>[];
  return List<double>.generate(
    bandCount,
    (i) => i < source.length && source[i].isFinite ? source[i] : 0.0,
    growable: false,
  );
}

class SavedPlaybackTrack {
  const SavedPlaybackTrack({
    required this.source,
    required this.id,
    required this.title,
    required this.artist,
    this.artwork,
    required this.durationSec,
  });

  final String source;
  final String id;
  final String title;
  final String artist;
  final String? artwork;
  final double durationSec;
}

class SavedPlaybackState {
  const SavedPlaybackState({
    required this.index,
    required this.positionMs,
    required this.isWave,
    required this.shuffle,
    required this.loopMode,
    required this.tracks,
  });

  final int index;
  final int positionMs;
  final bool isWave;
  final bool shuffle;
  final String loopMode;
  final List<SavedPlaybackTrack> tracks;
}

/// Encodes a bounded playback snapshot (up to [maxBefore] tracks before +
/// current + up to [maxAfter] tracks after = max 51 tracks by default) into
/// compact JSON without ephemeral proxy URLs. Returns null when [queue] is empty.
String? encodeLastPlaybackJson({
  required List<Track> queue,
  required int currentIndex,
  required int positionMs,
  required bool isWave,
  required bool shuffle,
  required String loopMode,
  int maxBefore = 10,
  int maxAfter = 40,
}) {
  if (queue.isEmpty) return null;
  final safeBefore = math.max(0, maxBefore);
  final safeAfter = math.max(0, maxAfter);
  final activeIdx = currentIndex.clamp(0, queue.length - 1);
  final sliceStart = math.max(0, activeIdx - safeBefore);
  final sliceEnd = math.min(queue.length, activeIdx + 1 + safeAfter);
  final relIdx = activeIdx - sliceStart;
  final normalizedLoop = (loopMode == 'all' || loopMode == 'one') ? loopMode : 'off';
  final encodedTracks = <Map<String, dynamic>>[
    for (var k = sliceStart; k < sliceEnd; k++)
      {
        's': queue[k].source,
        'i': queue[k].id,
        't': queue[k].title,
        'a': queue[k].artist,
        'w': (queue[k].artwork != null && queue[k].artwork!.isNotEmpty) ? queue[k].artwork : null,
        'd': (queue[k].durationSec.isFinite && queue[k].durationSec > 0)
            ? double.parse(queue[k].durationSec.toStringAsFixed(2))
            : 0,
      },
  ];
  return jsonEncode({
    'v': 1,
    'idx': relIdx,
    'pos_ms': positionMs < 0 ? 0 : positionMs,
    'wave': isWave,
    'shuffle': shuffle,
    'loop': normalizedLoop,
    'tracks': encodedTracks,
  });
}

/// Decodes a persisted `'last_playback_v1'` JSON payload. Returns null on empty,
/// unsupported version, or malformed data.
SavedPlaybackState? decodeLastPlaybackJson(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    if (decoded['v'] != 1) return null;
    final rawTracks = decoded['tracks'];
    if (rawTracks is! List || rawTracks.isEmpty) return null;

    final rawIdx = (decoded['idx'] as num?)?.toInt() ?? 0;
    var adjustedIdx = rawIdx;
    final parsed = <SavedPlaybackTrack>[];
    for (var k = 0; k < rawTracks.length; k++) {
      final item = rawTracks[k];
      if (item is! Map) {
        if (k < rawIdx) adjustedIdx--;
        continue;
      }
      final source = item['s'] is String ? (item['s'] as String).trim() : '';
      final id = item['i'] is String ? (item['i'] as String).trim() : '';
      if (source.isEmpty || id.isEmpty) {
        if (k < rawIdx) adjustedIdx--;
        continue;
      }
      final title = item['t'] is String ? item['t'] as String : '';
      final artist = item['a'] is String ? item['a'] as String : '';
      final rawArt = item['w'] is String ? (item['w'] as String).trim() : null;
      final artwork = (rawArt != null && rawArt.isNotEmpty) ? rawArt : null;
      final rawDur = item['d'] is num ? (item['d'] as num).toDouble() : 0.0;
      final durationSec = (rawDur.isFinite && rawDur > 0) ? rawDur : 0.0;
      parsed.add(SavedPlaybackTrack(
        source: source,
        id: id,
        title: title,
        artist: artist,
        artwork: artwork,
        durationSec: durationSec,
      ));
    }
    if (parsed.isEmpty) return null;

    final idx = adjustedIdx.clamp(0, parsed.length - 1);
    final rawPos = (decoded['pos_ms'] as num?)?.toInt() ?? 0;
    final posMs = rawPos < 0 ? 0 : rawPos;
    final rawLoop = decoded['loop'];
    final loopMode = (rawLoop == 'all' || rawLoop == 'one') ? rawLoop as String : 'off';
    return SavedPlaybackState(
      index: idx,
      positionMs: posMs,
      isWave: decoded['wave'] == true,
      shuffle: decoded['shuffle'] == true,
      loopMode: loopMode,
      tracks: parsed,
    );
  } catch (_) {
    return null;
  }
}

/// Clamps a restored playback position safely within `[0, durMs]`, resetting to
/// `Duration.zero` if the track was already within 2.5 seconds of its end.
Duration clampRestoredPosition(int posMs, int durMs) {
  if (posMs <= 0) return Duration.zero;
  if (durMs > 0) {
    if (posMs >= durMs - 2500) return Duration.zero;
    return Duration(milliseconds: posMs.clamp(0, durMs));
  }
  return Duration(milliseconds: posMs);
}

final RegExp _legacyWinArtUriRe =
    RegExp(r'^file://([A-Za-z]:[/\\].*)$', caseSensitive: false);

bool _isConfinedImportedFilePath(String rawPath) {
  final norm = rawPath.replaceAll('\\', '/');
  if (norm.isEmpty || norm.startsWith('//')) return false;
  final segs = norm.split('/').where((seg) => seg.isNotEmpty).toList();
  if (segs.isEmpty) return false;
  for (final seg in segs) {
    if (seg == '..' || seg == '.') return false;
  }
  final importedIdx = segs.indexWhere((seg) => seg.toLowerCase() == 'imported');
  return importedIdx >= 0 && importedIdx < segs.length - 1;
}

Uri? _safeMediaArtUri(String? raw, {String? source}) {
  if (raw == null) return null;
  final s = raw.trim();
  if (s.isEmpty || s.length > 2048) return null;
  for (final cu in s.codeUnits) {
    if (cu < 0x20 || cu == 0x7F) return null;
  }
  if (s.toLowerCase().startsWith('file:')) {
    // Only local imported tracks may expose file:// artwork, strictly confined under imported/.
    if (source != 'local') return null;
    final legacyWin = _legacyWinArtUriRe.firstMatch(s);
    if (legacyWin != null) {
      final winPath = legacyWin.group(1)!;
      if (winPath.startsWith(r'\\') || winPath.startsWith('//')) return null;
      if (!_isConfinedImportedFilePath(winPath)) return null;
      try {
        return Uri.file(winPath, windows: true);
      } catch (_) {
        return null;
      }
    }
    final uri = Uri.tryParse(s);
    if (uri == null || uri.scheme.toLowerCase() != 'file' || uri.host.isNotEmpty) {
      return null;
    }
    if (uri.path.startsWith('//') || uri.path.startsWith(r'/\\')) return null;
    String decodedPath;
    try {
      decodedPath = Uri.decodeComponent(uri.path);
    } catch (_) {
      return null;
    }
    if (!_isConfinedImportedFilePath(decodedPath)) return null;
    return uri;
  }
  final safeRemote = sanitizeRemoteArtUrl(s);
  return safeRemote == null ? null : Uri.tryParse(safeRemote);
}

/// Builds an opaque MediaItem identifier that NEVER leaks loopback proxy URLs
/// (`127.0.0.1:<port>/t/<PROXY_TOKEN>/...`) or raw local filesystem paths.
String opaqueTrackMediaId(Track t) {
  final src = t.source.trim();
  final rawId = t.id.trim();
  final needsHash = src == 'local' ||
      rawId.isEmpty ||
      rawId.contains('127.0.0.1') ||
      rawId.contains('localhost') ||
      rawId.contains('\\') ||
      rawId.startsWith('/') ||
      rawId.length > 160;
  if (needsHash) {
    final digest = sha256
        .convert(utf8.encode('$src\x00$rawId'))
        .toString()
        .substring(0, 24);
    return 'poly:track:$src:$digest';
  }
  return 'poly:track:$src:$rawId';
}

Map<String, dynamic> _publicTrackExtras(Track t) {
  final src = t.source.trim();
  if (src == 'local') {
    return <String, dynamic>{'source': 'local'};
  }
  final rawId = t.id.trim();
  if (rawId.isEmpty ||
      rawId.contains('127.0.0.1') ||
      rawId.contains('localhost') ||
      rawId.contains('\\') ||
      rawId.startsWith('/')) {
    return <String, dynamic>{'source': src};
  }
  return <String, dynamic>{'source': src, 'id': rawId};
}

MediaItem toItem(Track t) => MediaItem(
      id: opaqueTrackMediaId(t),
      title: t.title,
      artist: t.artist,
      artUri: _safeMediaArtUri(t.artwork, source: t.source),
      duration: t.durationSec > 0 ? Duration(milliseconds: (t.durationSec * 1000).round()) : null,
      extras: _publicTrackExtras(t),
    );

/// «Слушать вместе» (together.dart) as the player sees it: what the user does here is
/// also sent to the room; what comes from the room is applied straight to [player].
abstract class RoomLink {
  void local(String action, {int? positionMs, int? index});
  void localQueue(List<Track> list, int index);
  Future<void> send(String action, [Map<String, dynamic> extra = const {}]);
  /// A track ended by itself: the queue moved on from global index [from].
  void advanced(int from);
  /// True while the room's state is being applied (its index changes aren't reported back).
  bool get applying;
}

/// Classified root cause of a playback failure across Windows, Android, Linux, and Web.
enum PlaybackFailureCode {
  noInternet,
  vpnBlocked,
  dpiBlocked,
  proxyError,
  geoOrUnavailable,
  sourceDown,
  timeout,
  decodeError,
  unknown,
}

/// Structured playback error diagnosis returned by [classifyPlaybackError].
class PlaybackFailure {
  const PlaybackFailure({
    required this.code,
    required this.message,
    required this.shouldAutoSkip,
    required this.shouldRetryOnce,
    int? maxRetries,
    this.detail,
  }) : maxRetries = maxRetries ?? (shouldRetryOnce ? 4 : 0);

  final PlaybackFailureCode code;
  final String message;
  final bool shouldAutoSkip;
  final bool shouldRetryOnce;
  final int maxRetries;
  final String? detail;
}

final RegExp _polyErrorTagRe =
    RegExp(r'\[poly:([a-z0-9_]+)\]', caseSensitive: false);
final RegExp _wordBotRe = RegExp(r'\bbot\b');
final RegExp _wordTlsRe = RegExp(r'\btls\b');
final RegExp _wordAgeRe = RegExp(r'\bage\b');
final RegExp _wordDrmRe = RegExp(r'\bdrm\b');
final RegExp _http407Re = RegExp(r'\b407\b');
final RegExp _http408Re = RegExp(r'\b408\b');
final RegExp _http403or429Re = RegExp(r'\b(?:403|429)\b');
final RegExp _http404or410Re = RegExp(r'\b(?:404|410)\b');
final RegExp _http5xxRe = RegExp(r'\b(?:500|502|503|504|52[0-9])\b');

/// Returns `true` when [error] already carries an explicit `[poly:<code>]` tag
/// emitted by the embedded Rust proxy or Windows downloader.
bool hasPolyErrorTag(Object error) =>
    _polyErrorTagRe.hasMatch(error.toString());

PlaybackFailureCode? _parseWireFailureCode(String? raw) {
  if (raw == null) return null;
  switch (raw.trim().toLowerCase()) {
    case 'no_internet':
      return PlaybackFailureCode.noInternet;
    case 'vpn_blocked':
      return PlaybackFailureCode.vpnBlocked;
    case 'dpi_blocked':
      return PlaybackFailureCode.dpiBlocked;
    case 'proxy_error':
      return PlaybackFailureCode.proxyError;
    case 'geo_or_unavailable':
      return PlaybackFailureCode.geoOrUnavailable;
    case 'source_down':
      return PlaybackFailureCode.sourceDown;
    case 'timeout':
      return PlaybackFailureCode.timeout;
    case 'decode_error':
      return PlaybackFailureCode.decodeError;
    case 'unknown':
      return PlaybackFailureCode.unknown;
    default:
      return null;
  }
}

PlaybackFailure _failureForCode(PlaybackFailureCode code, {String? detail}) {
  switch (code) {
    case PlaybackFailureCode.noInternet:
      return PlaybackFailure(
        code: code,
        message: tr('Нет подключения к интернету — проверь сеть'),
        shouldAutoSkip: false,
        shouldRetryOnce: false,
        detail: detail,
      );
    case PlaybackFailureCode.vpnBlocked:
      return PlaybackFailure(
        code: code,
        message: tr(
          'YouTube отклонил IP твоего VPN — смени сервер VPN или переключи источник',
        ),
        shouldAutoSkip: false,
        shouldRetryOnce: false,
        detail: detail,
      );
    case PlaybackFailureCode.dpiBlocked:
      return PlaybackFailure(
        code: code,
        message: tr(
          'YouTube ограничен провайдером — включи VPN или выбери SoundCloud',
        ),
        shouldAutoSkip: false,
        shouldRetryOnce: true,
        detail: detail,
      );
    case PlaybackFailureCode.proxyError:
      return PlaybackFailure(
        code: code,
        message: tr(
          'Конфликт с системным прокси или VPN — проверь настройки сети',
        ),
        shouldAutoSkip: false,
        shouldRetryOnce: false,
        detail: detail,
      );
    case PlaybackFailureCode.geoOrUnavailable:
      return PlaybackFailure(
        code: code,
        message: tr('Трек удалён или недоступен в этом регионе — пропускаю'),
        shouldAutoSkip: true,
        shouldRetryOnce: false,
        detail: detail,
      );
    case PlaybackFailureCode.sourceDown:
      return PlaybackFailure(
        code: code,
        message: tr('Сервер источника временно перегружен — попробуй позже'),
        shouldAutoSkip: false,
        shouldRetryOnce: true,
        detail: detail,
      );
    case PlaybackFailureCode.timeout:
      return PlaybackFailure(
        code: code,
        message: tr('Источник слишком долго отвечает — проверь сеть или VPN'),
        shouldAutoSkip: false,
        shouldRetryOnce: true,
        detail: detail,
      );
    case PlaybackFailureCode.decodeError:
      return PlaybackFailure(
        code: code,
        message: tr('Повреждённый аудиопоток — пропускаю трек'),
        shouldAutoSkip: true,
        shouldRetryOnce: false,
        detail: detail,
      );
    case PlaybackFailureCode.unknown:
      return PlaybackFailure(
        code: code,
        message: tr('Не удалось загрузить трек — проверь сеть или источник'),
        shouldAutoSkip: false,
        shouldRetryOnce: true,
        maxRetries: 4,
        detail: detail,
      );
  }
}

/// Classifies a playback error into an actionable [PlaybackFailure], checking
/// explicit `[poly:<code>]` tags first, then `/e/` [proxyCode], then error text.
PlaybackFailure classifyPlaybackError(
  Object error, {
  String? proxyCode,
  String? proxyDetail,
  String? source,
}) {
  final raw = error.toString();
  final detail = (proxyDetail != null && proxyDetail.trim().isNotEmpty)
      ? proxyDetail.trim()
      : raw;

  final tagMatch = _polyErrorTagRe.firstMatch(raw);
  final taggedCode = _parseWireFailureCode(tagMatch?.group(1));
  if (taggedCode != null && taggedCode != PlaybackFailureCode.unknown) {
    return _failureForCode(taggedCode, detail: detail);
  }

  final explicitCode = _parseWireFailureCode(proxyCode);
  if (explicitCode != null && explicitCode != PlaybackFailureCode.unknown) {
    return _failureForCode(explicitCode, detail: detail);
  }

  final text =
      '${raw.toLowerCase()} ${(proxyDetail ?? '').toLowerCase()}'.trim();
  final isYt = (source ?? '').toLowerCase() == 'youtube';

  // 1. Offline / DNS errors
  final isDnsOrOffline = text.contains('failed host lookup') ||
      text.contains('unknownhostexception') ||
      text.contains('dns error') ||
      text.contains('nodename nor servname') ||
      text.contains('name or service not known') ||
      text.contains('network is unreachable') ||
      text.contains('no route to host') ||
      text.contains('os error: 11001') ||
      text.contains('os error 11001') ||
      text.contains('os error: 10051') ||
      text.contains('os error 10051') ||
      text.contains('os error: 10065') ||
      text.contains('os error 10065') ||
      text.contains('no address associated') ||
      text.contains('no such host is known') ||
      text.contains('no internet') ||
      text.contains('нет подключения') ||
      text.contains('нет сети');
  final isProxyHint = _http407Re.hasMatch(text) ||
      text.contains('proxy') ||
      text.contains('tunnel') ||
      text.contains('socks') ||
      (text.contains('127.0.0.1') &&
          (text.contains('refused') ||
              text.contains('10061') ||
              text.contains('error trying to connect')));
  final isTimeoutHint = _http408Re.hasMatch(text) ||
      text.contains('timed out') ||
      text.contains('timeout') ||
      text.contains('sockettimeoutexception') ||
      text.contains('timeoutexception');
  final isResetOrTlsHint = text.contains('connection reset') ||
      text.contains('reset by peer') ||
      text.contains('unexpected eof') ||
      text.contains('early eof') ||
      text.contains('broken pipe') ||
      _wordTlsRe.hasMatch(text) ||
      text.contains('rustls') ||
      text.contains('handshake') ||
      text.contains('sslhandshakeexception') ||
      text.contains('10054') ||
      text.contains('10053') ||
      text.contains('connection closed before message completed') ||
      text.contains('stream failed before first byte');

  if (isDnsOrOffline ||
      (text.contains('socketexception') &&
          !isProxyHint &&
          !isTimeoutHint &&
          !isResetOrTlsHint &&
          !text.contains('refused'))) {
    return _failureForCode(PlaybackFailureCode.noInternet, detail: detail);
  }

  // 2. System/VPN proxy conflict
  if (isProxyHint) {
    return _failureForCode(PlaybackFailureCode.proxyError, detail: detail);
  }

  // 3. YouTube VPN IP bot-check / 403 / 429
  final looksLikeBot = text.contains('login_required') ||
      text.contains('not a bot') ||
      text.contains('sign in') ||
      text.contains('войдите') ||
      text.contains('просит войти') ||
      text.contains('не робот') ||
      text.contains('антибот') ||
      text.contains('confirm you') ||
      text.contains('bot check') ||
      text.contains('bot_check') ||
      _wordBotRe.hasMatch(text);
  if (looksLikeBot ||
      (isYt &&
          (_http403or429Re.hasMatch(text) ||
              text.contains('forbidden') ||
              text.contains('too many requests')))) {
    return _failureForCode(PlaybackFailureCode.vpnBlocked, detail: detail);
  }

  // 4. YouTube ISP DPI block / throttle
  if (isYt && (isTimeoutHint || isResetOrTlsHint)) {
    return _failureForCode(PlaybackFailureCode.dpiBlocked, detail: detail);
  }

  // 5. Corrupt/unsupported audio decode error
  if (text.contains('unrecognizedinputformatexception') ||
      text.contains('decoderinitexception') ||
      text.contains('mediacodec') ||
      text.contains('audio_sink') ||
      text.contains('decode') ||
      text.contains('corrupt') ||
      text.contains('invalid audio') ||
      text.contains('unsupported format') ||
      text.contains('format error') ||
      text.contains('no audio track') ||
      text.contains('malformed') ||
      text.contains('downloaded audio stream was empty') ||
      text.contains('media_err_decode') ||
      text.contains('media_err_src_not_supported')) {
    return _failureForCode(PlaybackFailureCode.decodeError, detail: detail);
  }

  // 6. Upstream server 5xx overload (must precede geoOrUnavailable so "503 Service Unavailable" isn't misclassified)
  if (_http5xxRe.hasMatch(text) ||
      text.contains('bad gateway') ||
      text.contains('service unavailable') ||
      text.contains('internal server error') ||
      text.contains('gateway timeout')) {
    return _failureForCode(PlaybackFailureCode.sourceDown, detail: detail);
  }

  // 7. Track removed / region-blocked / unavailable
  if (_http404or410Re.hasMatch(text) ||
      text.contains('unavailable') ||
      text.contains('недоступ') ||
      text.contains('private') ||
      text.contains('removed') ||
      text.contains('age-restricted') ||
      text.contains('age restricted') ||
      text.contains('age_restricted') ||
      text.contains('age gate') ||
      text.contains('confirm your age') ||
      text.contains('возраст') ||
      _wordAgeRe.hasMatch(text) ||
      text.contains('region') ||
      text.contains('country') ||
      text.contains('copyright') ||
      text.contains('playableinembed') ||
      text.contains('unplayable') ||
      text.contains('not found') ||
      text.contains('preview only') ||
      _wordDrmRe.hasMatch(text) ||
      text.contains('catalog-only')) {
    return _failureForCode(PlaybackFailureCode.geoOrUnavailable, detail: detail);
  }

  // 8. General timeout on non-YouTube sources
  if (isTimeoutHint) {
    return _failureForCode(PlaybackFailureCode.timeout, detail: detail);
  }

  return _failureForCode(PlaybackFailureCode.unknown, detail: detail);
}

/// Action decided by [PlaybackErrorCoordinator] for a playback error event.
enum PlaybackErrorAction {
  /// Ignore benign, interrupted, switching, or stale/recovered errors.
  ignore,
  /// Attempt one clean retry of the current track before considering it unavailable.
  retryCurrent,
  /// Skip once to the next track and notify with a throttled snackbar.
  skipNext,
  /// Too many consecutive failures (e.g. offline) or no next track — pause cleanly.
  pauseCascade,
}

/// Deterministic error-recovery & snackbar throttling coordinator shared by
/// [PolyAudioHandler] and unit tests.
class PlaybackErrorCoordinator {
  PlaybackErrorCoordinator({DateTime Function()? now})
      : _now = now ?? DateTime.now;

  static const Duration snackBarCooldown = Duration(seconds: 4);
  static const int maxConsecutiveSkips = 2;
  static const List<Duration> defaultRetryBackoff = <Duration>[
    Duration(milliseconds: 1500),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
  ];

  final DateTime Function() _now;
  String? _retriedTrackToken;
  int _retryAttemptCount = 0;
  int _consecutiveErrors = 0;
  DateTime? _lastSnackBarAt;

  int get consecutiveErrors => _consecutiveErrors;
  String? get retriedTrackToken => _retriedTrackToken;
  int get retryAttemptCount => _retryAttemptCount;

  Duration retryDelayForCurrentAttempt([
    List<Duration> schedule = defaultRetryBackoff,
  ]) {
    if (schedule.isEmpty) return const Duration(milliseconds: 1500);
    final idx = (_retryAttemptCount - 1).clamp(0, schedule.length - 1);
    return schedule[idx];
  }

  /// Returns `true` for cancellation/interruption/teardown errors that occur
  /// normally on rapid track switches, seeks, queue reloads, or player disposal.
  static bool isBenignPlaybackError(Object err) {
    if (err is PlayerInterruptedException) return true;
    final msg = err.toString().toLowerCase();
    if (msg.isEmpty) return false;
    const benignNeedles = <String>[
      'loading interrupted',
      'connection aborted',
      'media_err_aborted',
      'aborted',
      'cancelled',
      'canceled',
      'interrupted',
      'disposed',
      'platformexception(abort',
      'code: abort',
    ];
    for (final needle in benignNeedles) {
      if (msg.contains(needle)) return true;
    }
    return false;
  }

  void resetForHealthyPlayback() {
    _consecutiveErrors = 0;
    _retriedTrackToken = null;
    _retryAttemptCount = 0;
  }

  void resetForUserAction() {
    _consecutiveErrors = 0;
    _retriedTrackToken = null;
    _retryAttemptCount = 0;
  }

  void resetForTrackChange() {
    _retriedTrackToken = null;
    _retryAttemptCount = 0;
  }

  PlaybackErrorAction evaluate({
    required Object error,
    required bool isLoadingQueue,
    required bool isSwitchingTrack,
    required bool isPlayingAndReady,
    required int gen,
    required int? currentIndex,
    int? errorIndex,
    required String? trackKey,
    required bool hasNext,
    PlaybackFailure? failure,
  }) {
    if (isBenignPlaybackError(error)) return PlaybackErrorAction.ignore;
    if (isLoadingQueue || isSwitchingTrack) return PlaybackErrorAction.ignore;
    if (errorIndex != null && currentIndex != null && errorIndex != currentIndex) {
      return PlaybackErrorAction.ignore;
    }
    if (isPlayingAndReady) return PlaybackErrorAction.ignore;

    final maxRetries = failure != null ? failure.maxRetries : 1;
    final shouldAutoSkip = failure?.shouldAutoSkip ?? true;

    final token = '$gen:${currentIndex ?? -1}:${trackKey ?? ''}';
    if (_retriedTrackToken != token) {
      _retriedTrackToken = token;
      _retryAttemptCount = 0;
    }
    if (maxRetries > 0 && _retryAttemptCount < maxRetries) {
      _retryAttemptCount++;
      return PlaybackErrorAction.retryCurrent;
    }

    if (!shouldAutoSkip) {
      _consecutiveErrors = 0;
      return PlaybackErrorAction.pauseCascade;
    }

    _consecutiveErrors++;
    if (_consecutiveErrors > maxConsecutiveSkips || !hasNext) {
      _consecutiveErrors = 0;
      return PlaybackErrorAction.pauseCascade;
    }
    return PlaybackErrorAction.skipNext;
  }

  /// Returns `true` when an error snackbar should be displayed right now,
  /// enforcing cooldown >= 4s and suppressing toasts during manual skips or queue loads.
  bool consumeSnackBarSlot({
    required bool isManualSkip,
    required bool isLoadingQueue,
  }) {
    if (isManualSkip || isLoadingQueue) return false;
    final now = _now();
    if (_lastSnackBarAt != null &&
        now.difference(_lastSnackBarAt!) < snackBarCooldown) {
      return false;
    }
    _lastSnackBarAt = now;
    return true;
  }
}

/// Stable facade exposed as `PolyAudioHandler.player` so callers & widgets stay
/// subscribed smoothly even when dual-deck crossfade swaps the active AudioPlayer.
class PolyPlayerView {
  PolyPlayerView(this._h);
  final PolyAudioHandler _h;

  bool get playing => _h._restoredUnloaded ? false : _h._ap.playing;
  Stream<bool> get playingStream => _h._playingCtrl.stream;
  Duration get position => _h._currentPosition;
  Stream<Duration> get positionStream => _h._posCtrl.stream;
  Duration? get duration => _h._currentDuration;
  Stream<Duration?> get durationStream => _h._durationCtrl.stream;
  int? get currentIndex =>
      _h._currentIdx ?? (_h.tracks.isNotEmpty ? _h._activeIdx : null);
  Stream<int?> get currentIndexStream => _h._indexCtrl.stream;
  LoopMode get loopMode => _h._effectiveLoopMode;
  Stream<LoopMode> get loopModeStream => _h._loopModeCtrl.stream;
  double get speed => _h._ap.speed;
  ProcessingState get processingState => _h._restoredUnloaded
      ? (_h._materializing != null ? ProcessingState.loading : ProcessingState.idle)
      : _h._ap.processingState;
  Duration get bufferedPosition => _h._restoredUnloaded ? Duration.zero : _h._ap.bufferedPosition;
  bool get hasNext {
    if (_h._restoredUnloaded) {
      final i = _h._restoredIdx;
      if (i == null || _h.tracks.isEmpty) return false;
      if (_h._effectiveLoopMode == LoopMode.all) return _h.tracks.length > 1;
      return i + 1 < _h.tracks.length;
    }
    return _h._hasNextTrack;
  }

  bool get hasPrevious {
    if (_h._restoredUnloaded) {
      final i = _h._restoredIdx;
      if (i == null || _h.tracks.isEmpty) return false;
      if (_h._effectiveLoopMode == LoopMode.all) return _h.tracks.length > 1;
      return i > 0;
    }
    return _h._ap.hasPrevious || (_h._resolvePrevQueueIndex() != null);
  }

  Future<void> play() async {
    final resumePos =
        !_h._restoredUnloaded &&
                _h._ap.processingState == ProcessingState.idle &&
                _h.tracks.isNotEmpty
            ? _h._savedResumePosition()
            : Duration.zero;
    _h._errorCoordinator.resetForUserAction();
    _h._cancelPendingErrorRecovery();
    _h._cancelNetworkRecovery();
    _h._userWantsPlaying = true;
    _h._cancelAutoAdvanceWatchdog();
    if (_h._restoredUnloaded) {
      await _h._materializeRestored(autoPlay: true);
      return;
    }
    if (_h._ap.processingState == ProcessingState.idle && _h.tracks.isNotEmpty) {
      final idx = (_h._currentIdx ?? _h._activeIdx ?? 0).clamp(0, _h.tracks.length - 1);
      await _h._reloadTrackFromIdle(
        expectedGen: _h._gen,
        targetIdx: idx,
        initialPosition: resumePos,
        resumePlayback: true,
      );
      return;
    }
    if (_h._ap.processingState == ProcessingState.completed &&
        _h.tracks.isNotEmpty) {
      final idx = (_h._currentIdx ?? _h._activeIdx ?? _h.tracks.length - 1)
          .clamp(0, _h.tracks.length - 1);
      if (idx >= _h.tracks.length - 1 &&
          !_h._loopAll &&
          !_h._shouldLoopShuffledBase) {
        unawaited(_h._fetchMore(idx));
      }
    }
    await _h._startDeckPlay(_h._ap);
  }

  Future<void> pause() async {
    _h._userWantsPlaying = false;
    _h._cancelAutoAdvanceWatchdog();
    _h._cancelNetworkRecovery();
    _h._cancelPendingErrorRecovery();
    _h._cancelCrossfade();
    if (_h._restoredUnloaded) {
      _h._pauseRestored();
      return;
    }
    await _h._ap.pause();
    _h._broadcast(_h._ap.playbackEvent);
    _h._scheduleSavePlayback();
  }

  Future<void> seek(Duration? position, {int? index}) async {
    _h._cancelCrossfade();
    _h._resetPreparedCrossfade();
    if (_h._restoredUnloaded) {
      _h._seekRestored(position, index: index);
      return;
    }
    Duration? effectivePos = position;
    if (index == null && position != null) {
      final dur = _h._effectiveTrackDuration();
      effectivePos = PolyAudioHandler.clampManualSeekPosition(position, dur);
      _h._lastManualSeekAt = effectivePos > Duration.zero ? DateTime.now() : null;
      _h._lastPosMs = effectivePos.inMilliseconds;
      _h._lastPlayingPosMs = effectivePos.inMilliseconds;
      _h._lastPlayingPosTrackKey =
          _h.current != null ? PolyAudioHandler._key(_h.current!) : null;
      _h._savedErrorResumePos = Duration.zero;
      _h._savedErrorResumeTrackKey = null;
    } else if (index != null) {
      final targetIdx = _h.tracks.isEmpty
          ? index
          : index.clamp(0, _h.tracks.length - 1);
      final resetPos = position ?? Duration.zero;
      _h._markTrackSwitch();
      _h._cancelPendingErrorRecovery();
      _h._cancelNetworkRecovery();
      _h._errorCoordinator.resetForUserAction();
      _h._lastManualSeekAt = resetPos > Duration.zero ? DateTime.now() : null;
      _h._lastPosMs = resetPos.inMilliseconds;
      _h._lastPlayingPosMs = resetPos.inMilliseconds;
      _h._lastPlayingPosTrackKey =
          (targetIdx >= 0 && targetIdx < _h.tracks.length)
              ? PolyAudioHandler._key(_h.tracks[targetIdx])
              : null;
      _h._savedErrorResumePos = Duration.zero;
      _h._savedErrorResumeTrackKey = null;
      await _h._ensureAndroidDeckLoadedThrough(targetIdx, expectedGen: _h._gen);
    }
    await _h._ap.seek(effectivePos, index: index);
    _h._scheduleSavePlayback();
  }

  Future<void> setSpeed(double s) async {
    await _h._ap.setSpeed(s);
    if (_h._fadingDeck != null) {
      unawaited(_h._fadingDeck!.setSpeed(s).catchError((_) {}));
    }
  }

  Future<void> setLoopMode(LoopMode m) async {
    _h._loopAll = m == LoopMode.all;
    if (m == LoopMode.one) {
      final c = _h.current;
      _h.loopKey = c != null ? PolyAudioHandler._key(c) : '__one__';
    } else {
      _h.loopKey = null;
    }
    if (!_h._restoredUnloaded) {
      await _h._ap.setLoopMode(_h._deckLoopModeFor(m));
    }
    _h._loopModeCtrl.add(m);
    _h._scheduleSavePlayback();
  }

  Future<void> seekToNext() async {
    if (_h._restoredUnloaded) {
      _h._stepRestored(1);
      return;
    }
    await _h._seekToNextSafe(
      expectedGen: _h._gen,
      resumePlayback: _h._userWantsPlaying,
    );
  }

  Future<void> seekToPrevious() async {
    if (_h._restoredUnloaded) {
      _h._stepRestored(-1);
      return;
    }
    await _h._seekToPreviousSafe(
      expectedGen: _h._gen,
      resumePlayback: _h._userWantsPlaying,
    );
  }
}

class PolyAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  RoomLink? room;

  bool _userWantsPlaying = false;
  Timer? _autoAdvanceTimer;
  bool _pendingAutoAdvanceResume = false;
  int _pendingAutoAdvanceGen = -1;
  int _pendingAutoAdvanceIdx = -1;
  DateTime _lastTrackTransitionAt = DateTime.fromMillisecondsSinceEpoch(0);

  void _cancelAutoAdvanceWatchdog() {
    _autoAdvanceTimer?.cancel();
    _autoAdvanceTimer = null;
    _pendingAutoAdvanceResume = false;
    _pendingAutoAdvanceGen = -1;
    _pendingAutoAdvanceIdx = -1;
  }

  void _scheduleAutoAdvanceResumeCheck(int expectedGen, int expectedIdx) {
    _cancelAutoAdvanceWatchdog();
    if (!_userWantsPlaying || room != null || _restoredUnloaded) return;
    _pendingAutoAdvanceResume = true;
    _pendingAutoAdvanceGen = expectedGen;
    _pendingAutoAdvanceIdx = expectedIdx;
    _autoAdvanceTimer = Timer(const Duration(milliseconds: 650), () {
      _autoAdvanceTimer = null;
      if (expectedGen != _gen ||
          !_userWantsPlaying ||
          room != null ||
          _restoredUnloaded ||
          _currentIdx != expectedIdx ||
          _ap.playing) {
        return;
      }
      final st = _ap.processingState;
      if (st == ProcessingState.ready || st == ProcessingState.idle) {
        _pendingAutoAdvanceResume = false;
        _logDiag('auto_advance_resume #${windowStart + expectedIdx} state=${st.name}');
        unawaited(_startDeckPlay(_ap));
      }
    });
  }

  Future<void> _startDeckPlay(dynamic deck, {void Function(Object)? onError}) async {
    final fut = (deck.play() as Future<void>).catchError((Object e) {
      onError?.call(e);
    });
    await Future.any<void>([
      fut,
      Future<void>.delayed(const Duration(milliseconds: 50)),
    ]);
  }

  // Deferred playback restore state (lazy materialization without eager audio/network I/O)
  bool _restoredUnloaded = false;
  int? _restoredIdx;
  Duration _restoredPos = Duration.zero;
  Duration? _restoredDuration;
  Future<void>? _materializing;

  // Persistent last-playback state
  Timer? _savePlaybackDebounce;
  DateTime? _lastPeriodicSaveAt;
  String? _lastSavedPlaybackJson;
  int _saveEpoch = 0;
  Future<void> _saveChain = Future<void>.value();

  int? get _currentIdx => _restoredUnloaded ? _restoredIdx : _ap.currentIndex;
  Duration get _currentPosition => _restoredUnloaded ? _restoredPos : _ap.position;
  Duration? get _currentDuration => _restoredUnloaded ? _restoredDuration : _ap.duration;

  bool get _isAndroidDeckPartial =>
      _useAndroidSourceIsolation && _apSourceCount < tracks.length;

  LoopMode get _effectiveLoopMode {
    final i = _restoredUnloaded ? _restoredIdx : _currentIdx;
    final t = i != null && i >= 0 && i < tracks.length ? tracks[i] : null;
    if (loopKey != null &&
        (loopKey == '__one__' || (t != null && loopKey == _key(t)))) {
      return LoopMode.one;
    }
    if (_loopAll) return LoopMode.all;
    if (_restoredUnloaded) return LoopMode.off;
    return _ap.loopMode;
  }

  /// Under Android source isolation with a partially loaded deck
  /// (`_apSourceCount < tracks.length`), setting ExoPlayer to `LoopMode.all`
  /// would loop only the loaded prefix (`0.._apSourceCount-1`) forever and
  /// block `ProcessingState.completed` from advancing to uncached tracks.
  LoopMode _deckLoopModeFor(LoopMode logical) {
    if (logical == LoopMode.all && _isAndroidDeckPartial) {
      return LoopMode.off;
    }
    return logical;
  }

  String get _loopModeTag => switch (_effectiveLoopMode) {
        LoopMode.one => 'one',
        LoopMode.all => 'all',
        LoopMode.off => 'off',
      };

  int windowStart = 0;
  int get globalIndex => windowStart + (_currentIdx ?? 0);
  List<Track> get queueFromWindow => [...tracks, ..._pending];

  static const AudioLoadConfiguration _kAudioLoadConfig =
      AudioLoadConfiguration(
    androidLoadControl: AndroidLoadControl(
      minBufferDuration: Duration(seconds: 25),
      maxBufferDuration: Duration(seconds: 45),
      bufferForPlaybackDuration: Duration(milliseconds: 1500),
      bufferForPlaybackAfterRebufferDuration: Duration(milliseconds: 3000),
      backBufferDuration: Duration(seconds: 15),
      prioritizeTimeOverSizeThresholds: true,
    ),
  );

  // Android ExoPlayer gapless pre-buffer isolation [A4]: keep only tracks
  // `0..activeIdx` (plus `activeIdx + 1` ONLY once cached on disk) in ExoPlayer
  // so uncached `i+1` network/proxy errors can NEVER abort playing track `i`!
  @visibleForTesting
  bool? debugForceAndroidSourceIsolation;

  bool get _useAndroidSourceIsolation =>
      debugForceAndroidSourceIsolation ??
      (!kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android &&
          room == null);

  int _apSourceCount = 0;

  bool _isTrackCachedForGapless(Track t) =>
      t.source == 'local' || _prefetchedKeys.contains(_key(t));

  List<AudioSource> _buildDeckSources(
    List<Track> list, {
    required int activeIdx,
  }) {
    if (list.isEmpty) {
      _apSourceCount = 0;
      return const <AudioSource>[];
    }
    if (!_useAndroidSourceIsolation) {
      _apSourceCount = list.length;
      return list.map(_source).toList();
    }
    var endCount = (activeIdx + 1).clamp(1, list.length);
    if (endCount < list.length && _isTrackCachedForGapless(list[endCount])) {
      endCount++;
    }
    _apSourceCount = endCount;
    return list.sublist(0, endCount).map(_source).toList();
  }

  Future<void> _ensureAndroidDeckLoadedThrough(
    int targetIdx, {
    required int expectedGen,
  }) async {
    if (!_useAndroidSourceIsolation ||
        _restoredUnloaded ||
        expectedGen != _gen ||
        tracks.isEmpty) {
      return;
    }
    var wantEnd = (targetIdx + 1).clamp(1, tracks.length);
    if (wantEnd < tracks.length && _isTrackCachedForGapless(tracks[wantEnd])) {
      wantEnd++;
    }
    if (_apSourceCount >= wantEnd) return;
    final start = _apSourceCount.clamp(0, tracks.length);
    if (start >= wantEnd) return;
    final toAdd = tracks.sublist(start, wantEnd);
    _apSourceCount = wantEnd;
    unawaited(_registerTracksMeta(toAdd));
    try {
      await _ap.addAudioSources(toAdd.map(_source).toList());
      await _syncLoop();
    } catch (e) {
      _logDiag('android_deck_extend_err: $e');
    }
  }

  final List<AndroidEqualizer> _eqs = [AndroidEqualizer(), AndroidEqualizer()];
  final List<AndroidLoudnessEnhancer> _louds = [AndroidLoudnessEnhancer(), AndroidLoudnessEnhancer()];
  late final List<AudioPlayer> _decks = [
    AudioPlayer(
      audioPipeline: AudioPipeline(androidAudioEffects: [_eqs[0], _louds[0]]),
      audioLoadConfiguration: _kAudioLoadConfig,
      maxSkipsOnError: 0,
    ),
    AudioPlayer(
      audioPipeline: AudioPipeline(androidAudioEffects: [_eqs[1], _louds[1]]),
      audioLoadConfiguration: _kAudioLoadConfig,
      maxSkipsOnError: 0,
    ),
  ];

  // Controlled playback error recovery & snackbar throttling (replaces blind
  // just_audio maxSkipsOnError cascade).
  final PlaybackErrorCoordinator _errorCoordinator = PlaybackErrorCoordinator();
  int _loadingGen = -1;
  DateTime _switchingTrackUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _errorSettleTimer;
  Timer? _errorRetryTimer;
  Timer? _networkRecoveryTimer;
  int _networkRecoveryAttempt = 0;
  static const int _maxNetworkRecoveryAttempts = 15;
  static const List<Duration> _defaultNetworkRecoveryDelays = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 20),
  ];
  bool _isRetryingPlayback = false;
  Duration _savedErrorResumePos = Duration.zero;
  String? _savedErrorResumeTrackKey;
  int? _lastPlayingPosMs;
  String? _lastPlayingPosTrackKey;
  int? _lastNonNullIndex;

  @visibleForTesting
  List<Duration> debugErrorRetryDelays =
      PlaybackErrorCoordinator.defaultRetryBackoff;

  @visibleForTesting
  List<Duration>? debugNetworkRecoveryDelays;

  @visibleForTesting
  Duration debugStallRecoveryTimeout = const Duration(seconds: 12);

  @visibleForTesting
  Duration debugFetchMoreRetryInterval = const Duration(seconds: 10);

  @visibleForTesting
  static bool isBenignPlaybackError(Object err) =>
      PlaybackErrorCoordinator.isBenignPlaybackError(err);

  void _markTrackSwitch([Duration window = const Duration(milliseconds: 350)]) {
    final until = DateTime.now().add(window);
    if (until.isAfter(_switchingTrackUntil)) {
      _switchingTrackUntil = until;
    }
  }

  void _cancelNetworkRecovery() {
    _networkRecoveryTimer?.cancel();
    _networkRecoveryTimer = null;
    _networkRecoveryAttempt = 0;
  }

  void _cancelPendingErrorRecovery() {
    _errorSettleTimer?.cancel();
    _errorSettleTimer = null;
    _errorRetryTimer?.cancel();
    _errorRetryTimer = null;
    _isRetryingPlayback = false;
    _savedErrorResumePos = Duration.zero;
    _savedErrorResumeTrackKey = null;
    _cancelStallRecoveryWatchdog();
  }

  Duration _savedResumePosition() {
    final cur = current;
    final curKey = cur != null ? _key(cur) : null;
    final st = _ap.processingState;
    final livePos =
        (st == ProcessingState.ready || st == ProcessingState.buffering)
            ? _ap.position
            : Duration.zero;
    final lastTracked = _lastPosMs != null && _lastPosMs! > 0
        ? Duration(milliseconds: _lastPosMs!)
        : Duration.zero;
    final highWater = (_lastPlayingPosMs != null &&
            _lastPlayingPosMs! > 0 &&
            (curKey == null ||
                _lastPlayingPosTrackKey == null ||
                _lastPlayingPosTrackKey == curKey))
        ? Duration(milliseconds: _lastPlayingPosMs!)
        : Duration.zero;
    final savedErr = (_savedErrorResumePos > Duration.zero &&
            (curKey == null ||
                _savedErrorResumeTrackKey == null ||
                _savedErrorResumeTrackKey == curKey))
        ? _savedErrorResumePos
        : Duration.zero;
    var best = livePos;
    if (lastTracked > best) best = lastTracked;
    if (highWater > best) best = highWater;
    if (savedErr > best) best = savedErr;
    if (best <= const Duration(seconds: 3)) return Duration.zero;
    return clampManualSeekPosition(best, _effectiveTrackDuration());
  }

  Duration _snapshotSavedResumePos([Duration? explicitPos]) {
    final cur = current;
    final curKey = cur != null ? _key(cur) : null;
    var best = _savedResumePosition();
    if (explicitPos != null && explicitPos > best) {
      best = clampManualSeekPosition(explicitPos, _effectiveTrackDuration());
    }
    if (best > const Duration(seconds: 3) && best > _savedErrorResumePos) {
      _savedErrorResumePos = best;
      _savedErrorResumeTrackKey = curKey;
    }
    return best;
  }

  void _scheduleNetworkRecoveryBackoff({
    required int deckIdx,
    required int expectedGen,
    required int targetIdx,
    required String reason,
  }) {
    if (deckIdx != _activeDeck ||
        expectedGen != _gen ||
        _restoredUnloaded ||
        !_userWantsPlaying ||
        room != null ||
        tracks.isEmpty ||
        targetIdx < 0 ||
        targetIdx >= tracks.length) {
      return;
    }
    if (_networkRecoveryTimer != null) return;
    if (_networkRecoveryAttempt >= _maxNetworkRecoveryAttempts) {
      _logDiag('network_recovery_exhausted reason=$reason');
      _userWantsPlaying = false;
      _networkRecoveryAttempt = 0;
      return;
    }
    final schedule = debugNetworkRecoveryDelays ??
        (!identical(
          debugErrorRetryDelays,
          PlaybackErrorCoordinator.defaultRetryBackoff,
        )
            ? debugErrorRetryDelays
            : _defaultNetworkRecoveryDelays);
    final delay = schedule.isEmpty
        ? const Duration(seconds: 4)
        : schedule[_networkRecoveryAttempt.clamp(0, schedule.length - 1)];
    _networkRecoveryAttempt++;
    _snapshotSavedResumePos();
    _logDiag(
      'network_recovery_sched #$_networkRecoveryAttempt in ${delay.inMilliseconds}ms ($reason)',
    );
    _networkRecoveryTimer = Timer(delay, () {
      _networkRecoveryTimer = null;
      if (deckIdx != _activeDeck ||
          expectedGen != _gen ||
          _restoredUnloaded ||
          !_userWantsPlaying ||
          room != null ||
          tracks.isEmpty) {
        return;
      }
      if (_ap.playing && _ap.processingState == ProcessingState.ready) {
        _cancelNetworkRecovery();
        return;
      }
      final safeIdx =
          (_currentIdx ?? _activeIdx ?? targetIdx).clamp(0, tracks.length - 1);
      final resumePos = _savedResumePosition();
      _logDiag(
        'network_recovery_probe #$_networkRecoveryAttempt idx=$safeIdx pos=${resumePos.inSeconds}s',
      );
      unawaited(
        _reloadTrackFromIdle(
          expectedGen: expectedGen,
          targetIdx: safeIdx,
          initialPosition: resumePos,
          resumePlayback: true,
          fromErrorFlow: true,
        ),
      );
      final ahead = (tracks.length - 1 - safeIdx) + _pending.length;
      if (ahead <= 5 && !_loopAll && !_shouldLoopShuffledBase) {
        unawaited(_fetchMore(safeIdx));
      }
    });
  }

  int? _resolveNextQueueIndex() {
    if (tracks.isEmpty) return null;
    final cur = _currentIdx ?? _activeIdx;
    if (cur == null) return null;
    if (cur + 1 < tracks.length) return cur + 1;
    if (_effectiveLoopMode == LoopMode.all && tracks.length > 1) return 0;
    return null;
  }

  int? _resolvePrevQueueIndex() {
    if (tracks.isEmpty) return null;
    final cur = _currentIdx ?? _activeIdx;
    if (cur == null) return null;
    if (cur > 0) return cur - 1;
    if (_effectiveLoopMode == LoopMode.all && tracks.length > 1) {
      return tracks.length - 1;
    }
    return null;
  }

  bool get _hasNextTrack =>
      _ap.hasNext ||
      (_resolveNextQueueIndex() != null);

  Future<void> _reloadTrackFromIdle({
    required int expectedGen,
    required int targetIdx,
    required Duration initialPosition,
    required bool resumePlayback,
    bool fromErrorFlow = false,
  }) async {
    if (expectedGen != _gen ||
        _restoredUnloaded ||
        targetIdx < 0 ||
        targetIdx >= tracks.length) {
      return;
    }
    final targetTrack = tracks[targetIdx];
    final targetKey = _key(targetTrack);
    _activeIdx = targetIdx;
    _lastIndex = targetIdx;
    _lastNonNullIndex = targetIdx;
    _activeTrack = targetTrack;
    _playedMs = 0;
    _lastPosMs = initialPosition.inMilliseconds;
    _lastPlayingPosMs = initialPosition.inMilliseconds;
    _lastPlayingPosTrackKey = targetKey;
    if (initialPosition > const Duration(seconds: 3)) {
      _savedErrorResumePos = initialPosition;
      _savedErrorResumeTrackKey = targetKey;
    }
    _knownDurMs = (targetTrack.durationSec * 1000).round();
    _finalized = false;
    if (targetIdx < _items.length) mediaItem.add(_items[targetIdx]);
    unawaited(_registerTracksMeta([targetTrack]));
    _loadingGen = expectedGen;
    try {
      if (kIsWeb) await Api.instance.ensureStreamTicket();
      if (expectedGen != _gen || _restoredUnloaded || targetIdx >= tracks.length) {
        return;
      }
      await _ap.setAudioSources(
        _buildDeckSources(tracks, activeIdx: targetIdx),
        initialIndex: targetIdx,
        initialPosition: initialPosition,
      );
    } catch (e) {
      if (expectedGen != _gen || isBenignPlaybackError(e)) return;
      if (_loadingGen == expectedGen) _loadingGen = -1;
      _logDiag('reload_from_idle_err [${_safeKeyString(targetKey)}]: $e');
      await _handleSettledPlaybackError(
        deckIdx: _activeDeck,
        errGen: expectedGen,
        errIdx: targetIdx,
        errKey: targetKey,
        err: e,
        errorIndex: targetIdx,
        fromInitialLoad: true,
      );
      return;
    } finally {
      if (_loadingGen == expectedGen) _loadingGen = -1;
    }
    if (expectedGen != _gen || _restoredUnloaded) return;
    unawaited(applyEffectiveEqForTrack(_activeTrack, deckIdx: _activeDeck));
    eqVersion.value++;
    await _applyDeckGain(_activeDeck, _activeTrack, fadeFactor: 1.0);
    unawaited(_ensureLoudnessHint(targetTrack));
    _prefetchActiveAlbum(_activeTrack);
    await _syncLoop();
    _emitDeckSnapshot();
    _scheduleSavePlayback();
    if (resumePlayback && _userWantsPlaying && !_ap.playing) {
      await _startDeckPlay(_ap);
    }
    if (!fromErrorFlow) {
      _schedulePrewarm(targetIdx);
      _extend(targetIdx);
    }
  }

  Future<void> _seekToNextSafe({
    required int expectedGen,
    required bool resumePlayback,
  }) async {
    if (expectedGen != _gen || _restoredUnloaded || tracks.isEmpty) return;
    final nextIdx = _resolveNextQueueIndex();
    if (nextIdx != null && nextIdx >= 0 && nextIdx < tracks.length) {
      _cancelPrewarm(keepTrack: tracks[nextIdx]);
    }
    if (_ap.processingState == ProcessingState.idle) {
      if (nextIdx == null || nextIdx < 0 || nextIdx >= tracks.length) return;
      _logDiag('seek_next_from_idle idx=$nextIdx ${_safeTrackKey(tracks[nextIdx])}');
      await _reloadTrackFromIdle(
        expectedGen: expectedGen,
        targetIdx: nextIdx,
        initialPosition: Duration.zero,
        resumePlayback: resumePlayback,
      );
      return;
    }
    if (nextIdx != null &&
        _useAndroidSourceIsolation &&
        (nextIdx >= _apSourceCount || !_ap.hasNext)) {
      await _ensureAndroidDeckLoadedThrough(nextIdx, expectedGen: expectedGen);
      if (expectedGen != _gen || _restoredUnloaded) return;
      await _ap.seek(Duration.zero, index: nextIdx);
    } else {
      await _ap.seekToNext();
    }
    if (resumePlayback &&
        _userWantsPlaying &&
        expectedGen == _gen &&
        !_restoredUnloaded &&
        !_ap.playing &&
        tracks.isNotEmpty) {
      await _startDeckPlay(_ap);
    }
  }

  Future<void> _seekToPreviousSafe({
    required int expectedGen,
    required bool resumePlayback,
  }) async {
    if (expectedGen != _gen || _restoredUnloaded || tracks.isEmpty) return;
    final prevIdx = _resolvePrevQueueIndex();
    if (_ap.processingState == ProcessingState.idle) {
      final curIdx = (_currentIdx ?? _activeIdx ?? 0).clamp(0, tracks.length - 1);
      final targetIdx = prevIdx ?? curIdx;
      _logDiag('seek_prev_from_idle idx=$targetIdx ${_safeTrackKey(tracks[targetIdx])}');
      _cancelPrewarm(keepTrack: tracks[targetIdx]);
      await _reloadTrackFromIdle(
        expectedGen: expectedGen,
        targetIdx: targetIdx,
        initialPosition: Duration.zero,
        resumePlayback: resumePlayback,
      );
      return;
    }
    if (prevIdx != null &&
        _useAndroidSourceIsolation &&
        (prevIdx >= _apSourceCount || !_ap.hasPrevious)) {
      await _ensureAndroidDeckLoadedThrough(prevIdx, expectedGen: expectedGen);
      if (expectedGen != _gen || _restoredUnloaded) return;
      await _ap.seek(Duration.zero, index: prevIdx);
    } else {
      await _ap.seekToPrevious();
    }
    if (resumePlayback &&
        _userWantsPlaying &&
        expectedGen == _gen &&
        !_restoredUnloaded &&
        !_ap.playing &&
        tracks.isNotEmpty) {
      await _startDeckPlay(_ap);
    }
  }

  Duration? _effectiveTrackDuration() {
    final playerDur = _ap.duration;
    final itemDur = mediaItem.valueOrNull?.duration;
    final trackDur = (current != null && current!.durationSec > 0)
        ? Duration(milliseconds: (current!.durationSec * 1000).round())
        : null;
    if (playerDur != null && playerDur > Duration.zero) return playerDur;
    if (itemDur != null && itemDur > Duration.zero) return itemDur;
    return trackDur;
  }

  void _showPlaybackErrorSnackBar(String text) {
    final messenger = _messenger;
    if (messenger == null) return;
    if (!_errorCoordinator.consumeSnackBarSlot(
      isManualSkip: _manualSkip,
      isLoadingQueue: _loadingGen != -1,
    )) {
      return;
    }
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _retryCurrentTrackAfterError({
    required int deckIdx,
    required int errGen,
    required int errIdx,
    required String? errKey,
    required Object originalErr,
  }) async {
    final effectiveIdx = _currentIdx ?? _activeIdx;
    if (deckIdx != _activeDeck ||
        _restoredUnloaded ||
        !_userWantsPlaying ||
        errGen != _gen ||
        effectiveIdx != errIdx ||
        errIdx < 0 ||
        errIdx >= tracks.length) {
      _isRetryingPlayback = false;
      return;
    }
    if (_ap.playing && _ap.processingState == ProcessingState.ready) {
      _isRetryingPlayback = false;
      _errorCoordinator.resetForHealthyPlayback();
      return;
    }
    final resumePos = _savedResumePosition();
    _snapshotSavedResumePos(resumePos);
    _logDiag(
      'playback_retry #${_errorCoordinator.retryAttemptCount} [${_safeKeyString(errKey)}] pos=${resumePos.inSeconds}s: $originalErr',
    );
    _activeIdx = errIdx;
    _activeTrack = tracks[errIdx];
    if (errIdx < _items.length) mediaItem.add(_items[errIdx]);
    _loadingGen = errGen;
    try {
      if (kIsWeb) await Api.instance.ensureStreamTicket();
      if (errGen != _gen ||
          deckIdx != _activeDeck ||
          _restoredUnloaded ||
          !_userWantsPlaying ||
          errIdx >= tracks.length) {
        return;
      }
      await _ap.setAudioSources(
        _buildDeckSources(tracks, activeIdx: errIdx),
        initialIndex: errIdx,
        initialPosition: resumePos,
      );
      if (errGen != _gen ||
          deckIdx != _activeDeck ||
          _restoredUnloaded ||
          !_userWantsPlaying) {
        return;
      }
      await _syncLoop();
      _lastTrackTransitionAt = DateTime.now();
      await _startDeckPlay(_ap);
    } catch (retryErr) {
      if (errGen != _gen || deckIdx != _activeDeck || _restoredUnloaded) return;
      if (isBenignPlaybackError(retryErr)) return;
      _logDiag('playback_retry_failed [${_safeKeyString(errKey)}]: $retryErr');
      if (_loadingGen == errGen) _loadingGen = -1;
      await _handleSettledPlaybackError(
        deckIdx: deckIdx,
        errGen: errGen,
        errIdx: errIdx,
        errKey: errKey,
        err: retryErr,
        errorIndex: errIdx,
        fromInitialLoad: true,
      );
      return;
    } finally {
      if (_loadingGen == errGen) _loadingGen = -1;
    }
  }

  Future<(String, String)?> _fetchLocalProxyError(Track? track) async {
    if (kIsWeb || track == null || track.url.isEmpty) return null;
    final uri = Uri.tryParse(track.url);
    if (uri == null ||
        (uri.host != '127.0.0.1' && uri.host != 'localhost') ||
        uri.port <= 0 ||
        uri.pathSegments.length < 4 ||
        uri.pathSegments[0] != 't' ||
        uri.pathSegments[1].length < 16) {
      return null;
    }
    final eUri = Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.port,
      path: uri.path.replaceFirst('/t/', '/e/'),
    );
    try {
      final resp = await _localProxyClient
          .get(eUri)
          .timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(resp.body);
      if (decoded is Map) {
        final code = (decoded['code'] as String?)?.trim() ?? '';
        final detail = (decoded['detail'] as String?)?.trim() ?? '';
        if (code.isNotEmpty) return (code, detail);
      }
    } catch (_) {}
    return null;
  }

  String _pauseMessageForFailure(PlaybackFailure failure, {required bool hasNext}) {
    if (!failure.shouldAutoSkip) return failure.message;
    if (tracks.length > 1 && hasNext) {
      return tr('Треки недоступны — воспроизведение остановлено');
    }
    switch (failure.code) {
      case PlaybackFailureCode.geoOrUnavailable:
        return tr('Трек удалён или недоступен в этом регионе');
      case PlaybackFailureCode.decodeError:
        return tr('Повреждённый аудиопоток');
      default:
        return failure.message;
    }
  }

  Future<void> _handleSettledPlaybackError({
    required int deckIdx,
    required int errGen,
    required int? errIdx,
    required String? errKey,
    required Object err,
    int? errorIndex,
    bool fromInitialLoad = false,
  }) async {
    if (deckIdx != _activeDeck || _restoredUnloaded || errGen != _gen) return;
    final resolvedIdx = errIdx ?? _currentIdx ?? _activeIdx;
    final liveIdx = _currentIdx ?? _activeIdx;
    if (!fromInitialLoad && liveIdx != resolvedIdx) return;
    final switchingNow =
        !fromInitialLoad && DateTime.now().isBefore(_switchingTrackUntil);
    if (isBenignPlaybackError(err) ||
        _loadingGen != -1 ||
        switchingNow ||
        (_ap.playing && _ap.processingState == ProcessingState.ready) ||
        (errorIndex != null && resolvedIdx != null && errorIndex != resolvedIdx)) {
      _logDiag('playback_err_ignored [${_safeKeyString(errKey)}]: $err');
      return;
    }

    final track = (resolvedIdx != null && resolvedIdx >= 0 && resolvedIdx < tracks.length)
        ? tracks[resolvedIdx]
        : current;
    if (track != null && resolvedIdx != null && resolvedIdx >= 0 && resolvedIdx < tracks.length) {
      _activeIdx = resolvedIdx;
      _activeTrack = track;
    }
    String? proxyCode;
    String? proxyDetail;
    if (!hasPolyErrorTag(err) && track != null) {
      final fetched = await _fetchLocalProxyError(track);
      if (fetched != null) {
        proxyCode = fetched.$1;
        proxyDetail = fetched.$2;
      }
      if (deckIdx != _activeDeck || _restoredUnloaded || errGen != _gen) return;
      if (!fromInitialLoad && (_currentIdx ?? _activeIdx) != resolvedIdx) return;
    }

    final failure = classifyPlaybackError(
      err,
      proxyCode: proxyCode,
      proxyDetail: proxyDetail,
      source: track?.source,
    );
    _logDiag(
      'playback_classified [${_safeKeyString(errKey)}] code=${failure.code.name} msg=${failure.message}',
    );

    final action = _errorCoordinator.evaluate(
      error: err,
      isLoadingQueue: _loadingGen != -1,
      isSwitchingTrack:
          !fromInitialLoad && DateTime.now().isBefore(_switchingTrackUntil),
      isPlayingAndReady: _ap.playing && _ap.processingState == ProcessingState.ready,
      gen: errGen,
      currentIndex: resolvedIdx,
      errorIndex: errorIndex,
      trackKey: errKey ?? (track != null ? _key(track) : null),
      hasNext: _hasNextTrack,
      failure: failure,
    );
    switch (action) {
      case PlaybackErrorAction.ignore:
        _logDiag('playback_err_ignored [${_safeKeyString(errKey)}]: $err');
        return;
      case PlaybackErrorAction.retryCurrent:
        if (resolvedIdx == null || resolvedIdx < 0 || resolvedIdx >= tracks.length) {
          _isRetryingPlayback = false;
          unawaited(_ap.pause().catchError((_) {}));
          return;
        }
        _isRetryingPlayback = true;
        _snapshotSavedResumePos();
        final delay = _errorCoordinator.retryDelayForCurrentAttempt(
          debugErrorRetryDelays,
        );
        _logDiag(
          'playback_retry_sched #${_errorCoordinator.retryAttemptCount} in ${delay.inMilliseconds}ms [${_safeKeyString(errKey)}]',
        );
        _errorRetryTimer?.cancel();
        _errorRetryTimer = Timer(delay, () {
          _errorRetryTimer = null;
          unawaited(
            _retryCurrentTrackAfterError(
              deckIdx: deckIdx,
              errGen: errGen,
              errIdx: resolvedIdx,
              errKey: errKey ?? (track != null ? _key(track) : null),
              originalErr: err,
            ),
          );
        });
        return;
      case PlaybackErrorAction.skipNext:
        _isRetryingPlayback = false;
        _savedErrorResumePos = Duration.zero;
        _savedErrorResumeTrackKey = null;
        _logDiag(
          'playback_error_skip [${_safeKeyString(errKey)}] code=${failure.code.name}: $err',
        );
        // Broken track must not count as a user dislike/skip in My Wave.
        _finalized = true;
        _showPlaybackErrorSnackBar(failure.message);
        final resumeAfterSkip = _userWantsPlaying;
        _lastTrackTransitionAt = DateTime.now();
        unawaited(
          _seekToNextSafe(
            expectedGen: errGen,
            resumePlayback: resumeAfterSkip,
          ).catchError((_) {}),
        );
        return;
      case PlaybackErrorAction.pauseCascade:
        _isRetryingPlayback = false;
        _logDiag(
          'playback_error_pause [${_safeKeyString(errKey)}] code=${failure.code.name}: $err',
        );
        _showPlaybackErrorSnackBar(
          _pauseMessageForFailure(failure, hasNext: _hasNextTrack),
        );
        if (failure.code == PlaybackFailureCode.noInternet &&
            _userWantsPlaying &&
            room == null &&
            resolvedIdx != null &&
            resolvedIdx >= 0 &&
            resolvedIdx < tracks.length) {
          // [B1] Keep `_userWantsPlaying = true` and preserve exact position across
          // transient blackouts so playback auto-resumes when signal returns!
          _snapshotSavedResumePos();
          _cancelAutoAdvanceWatchdog();
          unawaited(_ap.pause().catchError((_) {}));
          _scheduleNetworkRecoveryBackoff(
            deckIdx: deckIdx,
            expectedGen: errGen,
            targetIdx: resolvedIdx,
            reason: 'no_internet',
          );
          return;
        }
        _savedErrorResumePos = Duration.zero;
        _savedErrorResumeTrackKey = null;
        _userWantsPlaying = false;
        _cancelAutoAdvanceWatchdog();
        _cancelNetworkRecovery();
        unawaited(_ap.pause().catchError((_) {}));
        _broadcast(_ap.playbackEvent);
        return;
    }
  }

  int _activeDeck = 0;
  AudioPlayer get _ap => _decks[_activeDeck];
  AudioPlayer get _standby => _decks[1 - _activeDeck];

  /// Active deck equalizer manipulated by the UI sheet (replicated cleanly to standby deck).
  AndroidEqualizer get equalizer => _eqs[_activeDeck];
  late final PolyPlayerView player = PolyPlayerView(this);

  final _playingCtrl = StreamController<bool>.broadcast();
  final _posCtrl = StreamController<Duration>.broadcast();
  final _durationCtrl = StreamController<Duration?>.broadcast();
  final _indexCtrl = StreamController<int?>.broadcast();
  final _loopModeCtrl = StreamController<LoopMode>.broadcast();

  /// User master volume (`0.0..1.0`) & mute state (used primarily by desktop UI/shortcuts).
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(1.0);
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);
  double _lastNonZeroVolume = 1.0;
  Timer? _volSaveDebounce;

  Future<void> setMasterVolume(double v) async {
    final clamped = v.isNaN ? 1.0 : v.clamp(0.0, 1.0);
    masterVolume.value = clamped;
    if (clamped > 0.0) {
      _lastNonZeroVolume = clamped;
      if (muted.value) muted.value = false;
    }
    _volSaveDebounce?.cancel();
    _volSaveDebounce = Timer(const Duration(milliseconds: 300), () {
      setSetting(key: 'audio_master_volume', value: clamped.toStringAsFixed(3)).catchError((_) {});
    });
    if (!_restoredUnloaded) {
      await _applyDeckGain(_activeDeck, current, fadeFactor: _xfadeInFactor);
      if (_fadingDeck != null) {
        await _applyDeckGain(1 - _activeDeck, null, fadeFactor: _xfadeOutFactor);
      }
    }
  }

  Future<void> toggleMute() async {
    if (muted.value) {
      muted.value = false;
      if (masterVolume.value <= 0.0) {
        masterVolume.value = _lastNonZeroVolume > 0.0 ? _lastNonZeroVolume : 0.5;
      }
    } else if (masterVolume.value <= 0.0) {
      masterVolume.value = _lastNonZeroVolume > 0.0 ? _lastNonZeroVolume : 0.5;
    } else {
      _lastNonZeroVolume = masterVolume.value;
      muted.value = true;
    }
    if (!_restoredUnloaded) {
      await _applyDeckGain(_activeDeck, current, fadeFactor: _xfadeInFactor);
      if (_fadingDeck != null) {
        await _applyDeckGain(1 - _activeDeck, null, fadeFactor: _xfadeOutFactor);
      }
    }
  }

  List<double>? _savedEqGains;
  final Map<String, List<double>> _trackEqOverrides = <String, List<double>>{};
  final ValueNotifier<int> eqVersion = ValueNotifier<int>(0);
  final List<AndroidEqualizerParameters?> _cachedEqParams =
      <AndroidEqualizerParameters?>[null, null];
  final List<Future<void>> _eqDeckChain = <Future<void>>[
    Future<void>.value(),
    Future<void>.value(),
  ];
  final List<int> _eqDeckSeq = <int>[0, 0];
  Timer? _eqSaveDebounce;
  Timer? _trackEqSaveDebounce;
  bool _eqPrimaryHooked = false;
  int _eqApplyDepth = 0;
  DateTime _eqIgnoreStreamUntil = DateTime.fromMillisecondsSinceEpoch(0);

  /// Non-blocking snapshot of equalizer parameters: returns cached params
  /// immediately or waits briefly (never deadlocks when the active deck is idle/paused).
  Future<AndroidEqualizerParameters?> peekEqualizerParameters({
    Duration timeout = const Duration(milliseconds: 180),
  }) async {
    if (kIsWeb) return null;
    final deck = _activeDeck;
    if (_cachedEqParams[deck] != null) return _cachedEqParams[deck];
    try {
      final p = await _eqs[deck].parameters.timeout(timeout);
      _cachedEqParams[deck] = p;
      return p;
    } catch (_) {
      return null;
    }
  }

  bool hasTrackEq(Track? track) =>
      track != null && _trackEqOverrides.containsKey(_key(track));

  int get trackEqOverrideCount => _trackEqOverrides.length;

  List<double> universalEqGains(int bandCount) {
    if (bandCount <= 0) return const <double>[];
    final src = _savedEqGains ?? const <double>[];
    return List<double>.generate(
      bandCount,
      (i) => i < src.length && src[i].isFinite ? src[i] : 0.0,
      growable: false,
    );
  }

  List<double>? trackEqGains(Track? track, int bandCount) {
    if (track == null || bandCount <= 0) return null;
    final src = _trackEqOverrides[_key(track)];
    if (src == null) return null;
    return List<double>.generate(
      bandCount,
      (i) => i < src.length && src[i].isFinite ? src[i] : 0.0,
      growable: false,
    );
  }

  List<double> effectiveEqGainsFor(Track? track, int bandCount) =>
      resolveEffectiveEqGains(
        track: track,
        universal: _savedEqGains,
        overrides: _trackEqOverrides,
        bandCount: bandCount,
      );

  /// Loudness normalization across YouTube / SoundCloud / local tracks.
  static const int _maxGainCacheEntries = 500;
  bool normLoudness = true;
  final Map<String, double> _gainCache = {};
  final http.Client _localProxyClient = createLocalDirectHttpClient();

  void _putGainCache(String key, double gainDb) {
    _gainCache.remove(key);
    while (_gainCache.length >= _maxGainCacheEntries) {
      _gainCache.remove(_gainCache.keys.first);
    }
    _gainCache[key] = gainDb;
  }

  Future<void> setLoudnessNorm(bool on) async {
    if (normLoudness == on) return;
    normLoudness = on;
    await setSetting(key: 'audio_norm_loudness', value: on ? '1' : '0').catchError((_) {});
    if (!_restoredUnloaded) {
      await _applyDeckGain(_activeDeck, current);
      if (_fadingDeck != null) {
        await _applyDeckGain(1 - _activeDeck, null);
      }
    }
  }

  List<MediaItem> _items = [];
  List<Track> tracks = [];
  bool _trimmingPrefix = false;
  Track? get current {
    if (_trimmingPrefix) return _activeTrack;
    final i = _currentIdx;
    if (i != null && i >= 0 && i < tracks.length) return tracks[i];
    if (tracks.isNotEmpty) {
      final ai = _activeIdx;
      if (ai != null && ai >= 0 && ai < tracks.length) {
        return _activeTrack ?? tracks[ai];
      }
      if (_activeTrack != null) return _activeTrack;
    }
    return null;
  }

  static const int _maxPlayerLogs = 25;
  final List<String> recentPlayerLogs = <String>[];
  DateTime? _bufferingSince;
  Timer? _stallTimer;
  Timer? _stallRecoveryTimer;
  Duration _stallAnchorPos = Duration.zero;
  Duration _stallAnchorBuf = Duration.zero;
  int _stallRecoveryAttempts = 0;
  static const int _maxStallRecoveryAttempts = 3;

  void _cancelStallRecoveryWatchdog({bool resetAttempts = false}) {
    _stallRecoveryTimer?.cancel();
    _stallRecoveryTimer = null;
    if (resetAttempts) _stallRecoveryAttempts = 0;
  }

  void _armStallRecoveryWatchdog(int deckIdx, int expectedGen) {
    _stallRecoveryTimer?.cancel();
    if (deckIdx != _activeDeck ||
        _restoredUnloaded ||
        expectedGen != _gen ||
        !_userWantsPlaying ||
        tracks.isEmpty) {
      return;
    }
    // [A1] Snapshot resume position synchronously on entering buffering/loading.
    _snapshotSavedResumePos();
    _stallAnchorPos = _ap.position;
    _stallAnchorBuf = _ap.bufferedPosition;
    _stallRecoveryTimer = Timer(debugStallRecoveryTimeout, () {
      _stallRecoveryTimer = null;
      if (deckIdx != _activeDeck ||
          _restoredUnloaded ||
          expectedGen != _gen ||
          !_userWantsPlaying ||
          _loadingGen != -1 ||
          _errorRetryTimer != null ||
          tracks.isEmpty) {
        return;
      }
      final curSt = _ap.processingState;
      if (curSt != ProcessingState.buffering && curSt != ProcessingState.loading) {
        return;
      }
      final posNow = _ap.position;
      final bufNow = _ap.bufferedPosition;
      // [A6] Never abort an actively progressing slow load/stream: any meaningful
      // playback or buffer advance re-arms cleanly instead of tearing down TCP/.part!
      final posAdvanced = posNow > _stallAnchorPos + const Duration(milliseconds: 500);
      final bufAdvanced = bufNow > _stallAnchorBuf + const Duration(milliseconds: 250);
      if (posAdvanced || bufAdvanced) {
        _armStallRecoveryWatchdog(deckIdx, expectedGen);
        return;
      }
      final targetIdx = _currentIdx ?? _activeIdx;
      if (targetIdx == null || targetIdx < 0 || targetIdx >= tracks.length) {
        return;
      }
      if (_stallRecoveryAttempts >= _maxStallRecoveryAttempts) {
        _logDiag('audio_stall_exhausted attempts=$_stallRecoveryAttempts');
        // [A6] Enter bounded connectivity backoff recovery instead of permanent silent freeze!
        _scheduleNetworkRecoveryBackoff(
          deckIdx: deckIdx,
          expectedGen: expectedGen,
          targetIdx: targetIdx,
          reason: 'stall_exhausted',
        );
        return;
      }
      _stallRecoveryAttempts++;
      final resumePos = _snapshotSavedResumePos();
      _logDiag(
        'audio_stall_reload attempt=$_stallRecoveryAttempts pos=${resumePos.inSeconds}s ${_safeTrackKey(tracks[targetIdx])}',
      );
      unawaited(
        _reloadTrackFromIdle(
          expectedGen: expectedGen,
          targetIdx: targetIdx,
          initialPosition: resumePos,
          resumePlayback: true,
          fromErrorFlow: true,
        ),
      );
    });
  }

  static String _safeTrackKey(Track t) =>
      t.source == 'local' ? 'local:<redacted>' : '${t.source}:${t.id}';

  static String _safeKeyString(String? key) {
    if (key == null || key.isEmpty) return 'none';
    return key.startsWith('local:') ? 'local:<redacted>' : key;
  }

  static String _scrubDiag(String raw) {
    var s = raw
        .replaceAll(RegExp(r'https?://[^\s,)\]]+'), '<url>')
        .replaceAll(RegExp(r'file://[^\s,)\]]+', caseSensitive: false), '<file>')
        .replaceAll(RegExp(r'local:[^\s,)\]]+'), 'local:<redacted>')
        .replaceAll(RegExp(r'(?:Bearer\s+)[A-Za-z0-9._\-~+/=]+', caseSensitive: false), 'Bearer <redacted>')
        .replaceAll(RegExp(r'(?:[?&](?:t|token|key|sig|signature|auth)=)[^&\s]+', caseSensitive: false), '?<redacted>')
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .trim();
    if (s.length > 140) s = '${s.substring(0, 140)}…';
    return s;
  }

  void _logDiag(String msg) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    recentPlayerLogs.add('$hh:$mm:$ss ${_scrubDiag(msg)}');
    while (recentPlayerLogs.length > _maxPlayerLogs) {
      recentPlayerLogs.removeAt(0);
    }
  }

  static String _fmtDiagDur(Duration? d) {
    if (d == null || d.isNegative) return '--:--';
    final total = d.inSeconds;
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String diagnosticSummary() {
    final cur = current;
    final pos = _fmtDiagDur(_currentPosition);
    final dur = _fmtDiagDur(
      _currentDuration ??
          (cur != null && cur.durationSec > 0
              ? Duration(milliseconds: (cur.durationSec * 1000).round())
              : null),
    );
    final state = '${player.playing ? 'playing' : 'paused'}/${player.processingState.name}';
    final repeat = _loopModeTag;
    final header = <String>[
      'state=$state pos=$pos/$dur speed=${_ap.speed.toStringAsFixed(2)}x${_restoredUnloaded ? ' restored=1' : ''}',
      'wave=${isWave ? 'on' : 'off'} shuffle=${shuffleOn.value ? 'on' : 'off'} repeat=$repeat'
          '${room != null ? ' room=on' : ''}${incognitoOn.value ? ' incognito=on' : ''}',
      'queue=${tracks.length}+${_pending.length} idx=${_currentIdx ?? -1} global=$globalIndex'
          '${cur != null ? ' cur=${cur.source}:${cur.source == 'local' ? '<redacted>' : cur.id}' : ''}',
    ].join('\n');
    if (recentPlayerLogs.isEmpty) return header;
    const maxChars = 850;
    final selected = <String>[];
    var used = header.length + 16;
    for (var i = recentPlayerLogs.length - 1; i >= 0; i--) {
      final line = recentPlayerLogs[i];
      if (used + line.length + 1 > maxChars) break;
      selected.add(line);
      used += line.length + 1;
    }
    if (selected.isEmpty) return header;
    return '$header\nlogs(${selected.length}/${recentPlayerLogs.length}):\n${selected.reversed.join('\n')}';
  }

  DateTime? sleepAt;
  Timer? _sleep;
  int? sleepAfterTracks;
  ScaffoldMessengerState? _messenger;
  set messenger(ScaffoldMessengerState? m) => _messenger = m;

  void setSleepAfterTracks(int? n) {
    _sleep?.cancel();
    sleepAt = null;
    sleepAfterTracks = n;
  }

  void setSleepTimer(Duration? d) {
    _sleep?.cancel();
    sleepAfterTracks = null;
    sleepAt = d == null ? null : DateTime.now().add(d);
    if (d != null) {
      _sleep = Timer(d, () {
        sleepAt = null;
        pause();
      });
    }
  }

  /// Crossfade duration in seconds (0 = off; >0 uses dual-deck equal-power overlap).
  int fadeSec = 0;

  // Dual-deck crossfade state
  double _xfadeInFactor = 1.0;
  double _xfadeOutFactor = 0.0;
  AudioPlayer? _fadingDeck;
  Timer? _xfadeTimer;
  int _prepGen = -1;
  int _prepForIdx = -1;
  int _prepEpoch = 0;
  int _prepFailedGen = -1;
  int _prepFailedIdx = -1;
  DateTime _prepCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _preparing = false;
  bool _prepReady = false;
  int _prepKeepBack = 0;
  List<Track> _prepSubTracks = const [];
  int _prepNewLocalIdx = 0;
  DateTime? _lastManualSeekAt;
  bool _suppressCrossfadeForCurrentTrack = false;

  /// Clamps manual seeks slightly inside the track duration so container/VBR
  /// duration jitter cannot land past EOF and skip to the next track.
  @visibleForTesting
  static Duration clampManualSeekPosition(Duration position, Duration? total) {
    if (position <= Duration.zero) return Duration.zero;
    if (total != null && total > const Duration(seconds: 3)) {
      final maxPos = total - const Duration(milliseconds: 1200);
      if (position > maxPos) return maxPos;
    }
    return position;
  }

  void _resetPreparedCrossfade() {
    _prepEpoch++;
    _prepGen = -1;
    _prepForIdx = -1;
    _prepFailedGen = -1;
    _prepFailedIdx = -1;
    _prepCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _preparing = false;
    _prepReady = false;
    _prepSubTracks = const [];
  }

  int _xfadeToken = 0;

  void _cancelCrossfade() {
    _xfadeToken++;
    _prepEpoch++;
    _xfadeTimer?.cancel();
    _xfadeTimer = null;
    _xfadeInFactor = 1.0;
    _xfadeOutFactor = 0.0;
    final old = _fadingDeck;
    _fadingDeck = null;
    if (old != null) {
      unawaited(old.stop().catchError((_) {}));
    }
    unawaited(_applyDeckGain(_activeDeck, current, fadeFactor: 1.0));
  }

  double _targetGainDbFor(Track? t) {
    if (!normLoudness || t == null) return 0.0;
    final raw = _gainCache[_key(t)];
    if (raw != null) return raw.clamp(-8.0, 6.0);
    // SoundCloud masters typically sit ~3 dB louder than YouTube's -14 LUFS target.
    if (t.source == 'soundcloud') return -2.5;
    return 0.0;
  }

  double _baseLinearVol(Track? t) {
    final db = _targetGainDbFor(t);
    if (db >= 0.0) return 1.0;
    return math.pow(10.0, db / 20.0).toDouble().clamp(0.35, 1.0);
  }

  Future<void> _applyDeckGain(
    int deckIdx,
    Track? t, {
    double fadeFactor = 1.0,
    bool fadeOnly = false,
  }) async {
    final userFactor = muted.value ? 0.0 : masterVolume.value.clamp(0.0, 1.0);
    final lin = _baseLinearVol(t) * fadeFactor * userFactor;
    try {
      await _decks[deckIdx].setVolume(lin.clamp(0.0, 1.0));
    } catch (_) {}
    if (fadeOnly || kIsWeb) return;
    final boostDb = (normLoudness && t != null && userFactor > 0.0)
        ? _targetGainDbFor(t).clamp(0.0, 6.0)
        : 0.0;
    try {
      final l = _louds[deckIdx];
      final wantOn = boostDb > 0.05;
      if (l.enabled != wantOn ||
          ((defaultTargetPlatform == TargetPlatform.windows ||
                  defaultTargetPlatform == TargetPlatform.linux) &&
              wantOn)) {
        await l.setEnabled(wantOn);
      }
      if (wantOn) await l.setTargetGain(boostDb);
    } catch (_) {}
  }

  static const int _maxRegisteredMetaKeys = 2000;
  final Set<String> _registeredMetaKeys = <String>{};

  /// Registers `(title, artist, duration)` with the local Rust proxy (`/m/...`)
  /// so cross-provider DPI fallback (`substitute_force`) always has track metadata
  /// even for playlists, favorites, restored queues, or external track links.
  Future<void> _registerTracksMeta(Iterable<Track> list) async {
    if (kIsWeb) return;
    final pending = <Future<void>>[];
    for (final t in list) {
      if (t.source == 'local' || t.title.trim().isEmpty || t.url.isEmpty) continue;
      final uri = Uri.tryParse(t.url);
      if (uri == null ||
          uri.host != '127.0.0.1' ||
          uri.port <= 0 ||
          uri.pathSegments.length < 4 ||
          uri.pathSegments[0] != 't' ||
          uri.pathSegments[1].length < 16) {
        continue;
      }
      final k = '${t.source}:${t.id}:${t.durationSec.round()}';
      if (!_registeredMetaKeys.add(k)) continue;
      if (_registeredMetaKeys.length > _maxRegisteredMetaKeys) {
        _registeredMetaKeys.clear();
        _registeredMetaKeys.add(k);
      }
      final mUri = uri.replace(
        path: uri.path.replaceFirst('/t/', '/m/'),
        queryParameters: <String, String>{
          't': t.title.length > 200 ? t.title.substring(0, 200) : t.title,
          if (t.artist.trim().isNotEmpty)
            'a': t.artist.length > 200 ? t.artist.substring(0, 200) : t.artist,
          if (t.durationSec.isFinite && t.durationSec > 0)
            'd': t.durationSec.toStringAsFixed(1),
        },
      );
      pending.add(
        _localProxyClient
            .get(mUri)
            .timeout(const Duration(seconds: 2))
            .then((_) {}, onError: (_) {}),
      );
    }
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
  }

  Future<void> _ensureLoudnessHint(Track t) async {
    if (kIsWeb || t.url.isEmpty || _gainCache.containsKey(_key(t))) return;
    final uri = Uri.tryParse(t.url);
    if (uri == null ||
        uri.scheme != 'http' ||
        (uri.host != '127.0.0.1' && uri.host != 'localhost') ||
        !uri.path.startsWith('/t/')) {
      return;
    }
    final lUri = uri.replace(
      path: uri.path.replaceFirst('/t/', '/l/'),
      queryParameters: t.title.trim().isEmpty
          ? null
          : <String, String>{
              't': t.title.length > 200 ? t.title.substring(0, 200) : t.title,
              if (t.artist.trim().isNotEmpty)
                'a': t.artist.length > 200 ? t.artist.substring(0, 200) : t.artist,
              if (t.durationSec.isFinite && t.durationSec > 0)
                'd': t.durationSec.toStringAsFixed(1),
            },
    );
    try {
      final resp = await _localProxyClient.get(lUri).timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) return;
      final decoded = jsonDecode(resp.body);
      if (decoded is Map && decoded['gain_db'] is num) {
        final g = (decoded['gain_db'] as num).toDouble().clamp(-14.0, 14.0);
        _putGainCache(_key(t), g);
        if (current != null && _key(current!) == _key(t)) {
          await _applyDeckGain(_activeDeck, t, fadeFactor: _xfadeInFactor);
        }
      }
    } catch (_) {}
  }

  // Smart next-track progressive disk prefetch (i + 1, plus i + 2 on Wi-Fi)
  static const int kWifiPrefetchMaxBytes = 36700160; // 35 MiB
  static const int kCellularPrefetchMaxBytes = 18874368; // 18 MiB
  static const int _maxPrefetchedKeys = 32;

  Timer? _prewarmTimer;
  http.Client? _prewarmClient;
  String? _prewarmedKey;
  String? _prewarmInFlightKey;
  String? _lastProxyTrackUrl;
  int _prewarmSeq = 0;
  final Set<String> _prefetchedKeys = <String>{};

  @visibleForTesting
  Duration debugPrefetchPollInterval = const Duration(milliseconds: 1200);

  @visibleForTesting
  Duration debugPrefetchTimeout = const Duration(seconds: 60);

  @visibleForTesting
  List<Duration> debugPrefetchRetryDelays = const <Duration>[
    Duration(seconds: 8),
    Duration(seconds: 20),
  ];

  @visibleForTesting
  http.Client Function()? debugPrefetchClientFactory;

  @visibleForTesting
  String? get debugPrewarmedKey => _prewarmedKey;

  @visibleForTesting
  String? get debugPrewarmInFlightKey => _prewarmInFlightKey;

  /// Returns `true` when the active track is stably playing and buffered enough
  /// that background next-track prefetch will not starve it on weak networks.
  @visibleForTesting
  static bool isCurrentTrackReadyForPrefetch({
    required bool playing,
    required ProcessingState processingState,
    required Duration position,
    required Duration bufferedPosition,
    Duration? duration,
    required Track? currentTrack,
    bool currentKnownCached = false,
  }) {
    if (!playing ||
        processingState != ProcessingState.ready ||
        currentTrack == null) {
      return false;
    }
    if (currentTrack.source == 'local' || currentKnownCached) return true;
    if (duration != null &&
        duration > Duration.zero &&
        bufferedPosition >= duration - const Duration(seconds: 1)) {
      return true;
    }
    final bufferedAhead = bufferedPosition - position;
    if (bufferedAhead >= const Duration(seconds: 25)) {
      return true;
    }
    if (duration != null &&
        duration > Duration.zero &&
        duration - position <= const Duration(seconds: 18) &&
        bufferedPosition >= duration - const Duration(seconds: 2)) {
      return true;
    }
    return false;
  }

  /// Builds the authenticated loopback cancel URI (`GET /c/<tok>`) for the
  /// local Rust proxy, optionally preserving [keepTrack] (`?keep_source=...&keep_id=...`).
  @visibleForTesting
  static Uri? buildProxyCancelUri(String? trackUrl, {Track? keepTrack}) {
    if (trackUrl == null || trackUrl.isEmpty) return null;
    final uri = Uri.tryParse(trackUrl);
    if (uri == null ||
        (uri.host != '127.0.0.1' && uri.host != 'localhost') ||
        uri.port <= 0 ||
        uri.pathSegments.length < 4 ||
        uri.pathSegments[0] != 't' ||
        uri.pathSegments[1].length < 16) {
      return null;
    }
    final tok = uri.pathSegments[1];
    Map<String, String>? qp;
    if (keepTrack != null && keepTrack.url.isNotEmpty) {
      final kUri = Uri.tryParse(keepTrack.url);
      if (kUri != null &&
          kUri.pathSegments.length >= 4 &&
          kUri.pathSegments[0] == 't' &&
          kUri.pathSegments[1] == tok) {
        qp = <String, String>{
          'keep_source': kUri.pathSegments[2],
          'keep_id': kUri.pathSegments[3],
        };
      }
    }
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.port,
      path: '/c/$tok',
      queryParameters: qp,
    );
  }

  void _rememberPrefetchedKey(String key) {
    _prefetchedKeys.remove(key);
    _prefetchedKeys.add(key);
    while (_prefetchedKeys.length > _maxPrefetchedKeys) {
      _prefetchedKeys.remove(_prefetchedKeys.first);
    }
  }

  Track? _trackAtQueueOffset(int idx, int offset) {
    final targetIdx = idx + offset;
    if (targetIdx < 0) return null;
    if (targetIdx < tracks.length) return tracks[targetIdx];
    final pendIdx = targetIdx - tracks.length;
    if (pendIdx >= 0 && pendIdx < _pending.length) return _pending[pendIdx];
    return null;
  }

  void _sendProxyCancel({Track? keepTrack, String? referenceUrl}) {
    if (kIsWeb) return;
    final ref = referenceUrl ?? _lastProxyTrackUrl ?? current?.url;
    final cancelUri = buildProxyCancelUri(ref, keepTrack: keepTrack);
    if (cancelUri == null) return;
    final client = debugPrefetchClientFactory?.call();
    if (client != null) {
      unawaited(
        client
            .get(cancelUri)
            .timeout(const Duration(seconds: 2))
            .then((_) {}, onError: (_) {})
            .whenComplete(() {
          try {
            client.close();
          } catch (_) {}
        }),
      );
      return;
    }
    unawaited(
      _localProxyClient
          .get(cancelUri)
          .timeout(const Duration(seconds: 2))
          .then((_) {}, onError: (_) {}),
    );
  }

  void _cancelPrewarm({Track? keepTrack, bool notifyProxy = true}) {
    _prewarmTimer?.cancel();
    _prewarmTimer = null;
    final keepKey = keepTrack != null ? _key(keepTrack) : null;
    // NEVER cancel an in-flight prefetch if the user skipped INTO that exact track:
    // let Rust `serve()` live-tail-read its `.prefetch.*` file directly!
    if (keepKey != null && _prewarmInFlightKey == keepKey) {
      return;
    }
    _prewarmSeq++;
    final hadInFlight = _prewarmClient != null || _prewarmInFlightKey != null;
    _prewarmInFlightKey = null;
    final oldClient = _prewarmClient;
    _prewarmClient = null;
    if (oldClient != null) {
      try {
        oldClient.close();
      } catch (_) {}
    }
    if (notifyProxy && hadInFlight) {
      _sendProxyCancel(keepTrack: keepTrack);
    }
  }

  /// Cancels any active next-track disk prefetch and notifies the local proxy.
  /// Call on cache clear, stream quality change, or switching prefetch mode off.
  void cancelPrefetch({bool clearCompletedKeys = false, bool forceProxyCancel = false}) {
    if (clearCompletedKeys) {
      _prewarmedKey = null;
      _prefetchedKeys.clear();
    }
    final hadInFlight = _prewarmClient != null || _prewarmInFlightKey != null;
    _cancelPrewarm(keepTrack: null, notifyProxy: true);
    if (forceProxyCancel && !hadInFlight) {
      _sendProxyCancel(keepTrack: null);
    }
  }

  /// Refreshes prefetch state after a user changes cache/quality/prefetch settings.
  void onPrefetchPolicyChanged({bool invalidateCache = false}) {
    if (invalidateCache) {
      cancelPrefetch(clearCompletedKeys: true, forceProxyCancel: true);
    } else if (nextTrackPrefetchMode.value == NextTrackPrefetchMode.off) {
      cancelPrefetch(clearCompletedKeys: false, forceProxyCancel: true);
      return;
    }
    final idx = _currentIdx;
    if (!_restoredUnloaded && idx != null && _ap.playing) {
      _schedulePrewarm(idx);
    }
  }

  void _prefetchActiveAlbum(Track? track) {
    try {
      prefetchTrackAlbum(track);
    } catch (_) {}
  }

  void _schedulePrewarm(int idx, {int lookahead = 1, int retryAttempt = 0}) {
    if (kIsWeb || nextTrackPrefetchMode.value == NextTrackPrefetchMode.off) {
      if (lookahead == 1 && retryAttempt == 0) {
        _cancelPrewarm(keepTrack: current, notifyProxy: true);
      } else {
        _prewarmTimer?.cancel();
        _prewarmTimer = null;
      }
      return;
    }

    // Resolve the desired prefetch target (`i+1`, or `i+2` if `i+1` is already
    // prefetched) BEFORE cancelling any active download so brief rebuffer
    // (`buffering -> ready`) or `playingStream` re-emissions never abort and
    // restart an in-flight prefetch for the exact same next track.
    var effectiveLookahead = lookahead;
    var next = _trackAtQueueOffset(idx, effectiveLookahead);
    if (next != null &&
        next.source != 'local' &&
        next.url.isNotEmpty &&
        _prefetchedKeys.contains(_key(next))) {
      if (effectiveLookahead == 1) {
        effectiveLookahead = 2;
        next = _trackAtQueueOffset(idx, 2);
        if (next != null &&
            next.source != 'local' &&
            next.url.isNotEmpty &&
            _prefetchedKeys.contains(_key(next))) {
          return;
        }
      } else {
        return;
      }
    }
    if (next == null || next.source == 'local' || next.url.isEmpty) {
      if (lookahead == 1 && retryAttempt == 0) {
        _cancelPrewarm(keepTrack: current, notifyProxy: true);
      }
      return;
    }
    final nk = _key(next);
    if (_prewarmInFlightKey == nk) return;

    if (lookahead == 1 && retryAttempt == 0) {
      _cancelPrewarm(keepTrack: current, notifyProxy: true);
    } else {
      _prewarmTimer?.cancel();
      _prewarmTimer = null;
    }

    final target = next;
    final gen = _gen;
    final mySeq = ++_prewarmSeq;
    final waitDelay = retryAttempt > 0 && debugPrefetchRetryDelays.isNotEmpty
        ? debugPrefetchRetryDelays[(retryAttempt - 1)
            .clamp(0, debugPrefetchRetryDelays.length - 1)]
        : debugPrefetchPollInterval;

    void schedulePoll(Duration delay) {
      _prewarmTimer?.cancel();
      _prewarmTimer = Timer(delay, () {
        _prewarmTimer = null;
        unawaited(_tryStartPrewarm(
          idx: idx,
          lookahead: effectiveLookahead,
          retryAttempt: retryAttempt,
          target: target,
          targetKey: nk,
          gen: gen,
          seq: mySeq,
          reschedule: schedulePoll,
        ));
      });
    }

    schedulePoll(waitDelay);
  }

  Future<void> _tryStartPrewarm({
    required int idx,
    required int lookahead,
    required int retryAttempt,
    required Track target,
    required String targetKey,
    required int gen,
    required int seq,
    required void Function(Duration) reschedule,
  }) async {
    if (kIsWeb ||
        gen != _gen ||
        seq != _prewarmSeq ||
        _restoredUnloaded ||
        nextTrackPrefetchMode.value == NextTrackPrefetchMode.off) {
      return;
    }
    final liveIdx = _currentIdx;
    if (liveIdx != idx || !_ap.playing) return;

    // Wait if a handed-off prefetch for the currently playing track is still finishing.
    final cur = current;
    final curKey = cur != null ? _key(cur) : null;
    if (_prewarmInFlightKey != null) {
      if (_prewarmInFlightKey == curKey) {
        reschedule(debugPrefetchPollInterval);
      }
      return;
    }

    // Never starve the active track on weak networks: wait until it is stably buffered.
    if (!isCurrentTrackReadyForPrefetch(
      playing: _ap.playing,
      processingState: _ap.processingState,
      position: _ap.position,
      bufferedPosition: _ap.bufferedPosition,
      duration: _effectiveTrackDuration(),
      currentTrack: cur,
      currentKnownCached: curKey != null && _prefetchedKeys.contains(curKey),
    )) {
      reschedule(debugPrefetchPollInterval);
      return;
    }

    final isWifi = await OfflineManager.instance
        .isUnmeteredWifi()
        .catchError((_) => false);
    if (gen != _gen ||
        seq != _prewarmSeq ||
        _restoredUnloaded ||
        _currentIdx != idx ||
        !_ap.playing) {
      return;
    }
    final mode = nextTrackPrefetchMode.value;
    if (mode == NextTrackPrefetchMode.off) return;
    if (mode == NextTrackPrefetchMode.wifi && !isWifi) return;
    if (lookahead > 1 && !isWifi) return;

    final maxBytes = isWifi ? kWifiPrefetchMaxBytes : kCellularPrefetchMaxBytes;
    final client =
        debugPrefetchClientFactory?.call() ?? createLocalDirectHttpClient();
    _prewarmClient = client;
    _prewarmInFlightKey = targetKey;
    _lastProxyTrackUrl = target.url;

    var shouldRetry = false;
    var succeeded = false;
    try {
      final req = http.Request('GET', Uri.parse(target.url))
        ..headers['X-Poly-Prewarm'] = 'full'
        ..headers['X-Poly-Max-Bytes'] = '$maxBytes';
      final resp = await client.send(req).timeout(debugPrefetchTimeout);
      final hdr = resp.headers['x-poly-gain-db'];
      if (hdr != null) {
        final parsed = double.tryParse(hdr);
        if (parsed != null && parsed.isFinite) {
          _putGainCache(targetKey, parsed.clamp(-14.0, 14.0));
        }
      }
      await resp.stream.drain<void>().catchError((_) {});
      if (resp.statusCode == 200 || resp.statusCode == 204) {
        if (seq == _prewarmSeq) {
          succeeded = true;
          _prewarmedKey = targetKey;
          _rememberPrefetchedKey(targetKey);
          _logDiag(
            'prefetch_ok ${_safeTrackKey(target)} mode=${resp.headers['x-poly-prefetch'] ?? 'ok'}',
          );
        }
      } else if (resp.statusCode == 409) {
        _logDiag('prefetch_cancelled ${_safeTrackKey(target)}');
      } else {
        shouldRetry = true;
        _logDiag('prefetch_http_${resp.statusCode} ${_safeTrackKey(target)}');
      }
    } catch (_) {
      shouldRetry = seq == _prewarmSeq && gen == _gen;
    } finally {
      if (identical(_prewarmClient, client)) {
        _prewarmClient = null;
        if (_prewarmInFlightKey == targetKey) _prewarmInFlightKey = null;
      }
      try {
        client.close();
      } catch (_) {}
    }

    if (gen != _gen ||
        seq != _prewarmSeq ||
        _restoredUnloaded ||
        _currentIdx != idx ||
        !_ap.playing) {
      return;
    }
    if (succeeded) {
      // [A4] On Android, once `i+1` is safely cached on disk, append it to ExoPlayer
      // so gapless playback works with zero network error risk to track `i`!
      if (lookahead == 1 &&
          _useAndroidSourceIsolation &&
          idx + 1 < tracks.length &&
          _key(tracks[idx + 1]) == targetKey) {
        unawaited(_ensureAndroidDeckLoadedThrough(idx, expectedGen: gen));
      }
      if (lookahead == 1 && isWifi) {
        _schedulePrewarm(idx, lookahead: 2, retryAttempt: 0);
      }
      return;
    }
    if (shouldRetry && retryAttempt < debugPrefetchRetryDelays.length) {
      _logDiag('prefetch_retry_${retryAttempt + 1} ${_safeTrackKey(target)}');
      _schedulePrewarm(
        idx,
        lookahead: lookahead,
        retryAttempt: retryAttempt + 1,
      );
    }
  }

  // Persistent per-track source overrides (`track_source_overrides_v1`)
  final Map<String, TrackSourceOverride> _trackSourceOverrides =
      <String, TrackSourceOverride>{};
  final Map<String, Track> _resolvedOverrideTracks = <String, Track>{};
  bool _sourceOverridesLoaded = false;
  Future<void>? _sourceOverridesLoading;

  Future<void> ensureSourceOverridesLoaded() {
    if (_sourceOverridesLoaded) return Future<void>.value();
    final inflight = _sourceOverridesLoading;
    if (inflight != null) return inflight;
    final op = () async {
      try {
        final raw = await getSetting(key: trackSourceOverridesSettingKey)
            .catchError((_) => null);
        final loaded = decodeTrackSourceOverridesJson(raw);
        if (loaded.isNotEmpty) {
          // Preserve any in-memory edits recorded while the initial load ran.
          final recent = Map<String, TrackSourceOverride>.of(_trackSourceOverrides);
          _trackSourceOverrides
            ..clear()
            ..addAll(loaded)
            ..addAll(recent);
          while (_trackSourceOverrides.length > maxTrackSourceOverrides) {
            _trackSourceOverrides.remove(_trackSourceOverrides.keys.first);
          }
        }
      } catch (_) {
      } finally {
        _sourceOverridesLoaded = true;
      }
    }();
    _sourceOverridesLoading = op.whenComplete(() {
      if (identical(_sourceOverridesLoading, op)) {
        _sourceOverridesLoading = null;
      }
    });
    return _sourceOverridesLoading!;
  }

  /// Saves a persistent `Always` source override (`original -> replacement`)
  /// in memory and in `track_source_overrides_v1` (with chain flattening & LRU).
  Future<void> saveTrackSourceOverride({
    required Track original,
    required Track replacement,
  }) async {
    await ensureSourceOverridesLoaded();
    final ov = TrackSourceOverride.fromTrack(replacement);
    putTrackSourceOverride(
      _trackSourceOverrides,
      originalKey: _key(original),
      replacement: ov,
    );
    if (replacement.url.isNotEmpty) {
      _resolvedOverrideTracks.remove(ov.key);
      _resolvedOverrideTracks[ov.key] = replacement;
      while (_resolvedOverrideTracks.length > maxTrackSourceOverrides) {
        _resolvedOverrideTracks.remove(_resolvedOverrideTracks.keys.first);
      }
    }
    await setSetting(
      key: trackSourceOverridesSettingKey,
      value: encodeTrackSourceOverridesJson(_trackSourceOverrides),
    );
  }

  /// Returns the saved override metadata for [track] synchronously if loaded.
  TrackSourceOverride? peekTrackSourceOverride(Track track) =>
      resolveTrackSourceOverrideFromMap(_trackSourceOverrides, _key(track));

  Future<Track> _materializeSourceOverride(
    Track original,
    TrackSourceOverride ov,
    Map<String, Track>? localById,
  ) async {
    final cached = _resolvedOverrideTracks[ov.key];
    if (cached != null && cached.url.isNotEmpty) return cached;
    if (ov.source == 'local') {
      final local = localById?[ov.id];
      if (local != null) {
        _resolvedOverrideTracks[ov.key] = local;
        return local;
      }
      return original;
    }
    try {
      final built = await trackFromLink(
        source: ov.source,
        id: ov.id,
        title: ov.title,
        artist: ov.artist,
        artwork: ov.artwork,
      );
      final resolved = (ov.durationSec > 0 && built.durationSec <= 0)
          ? Track(
              source: built.source,
              id: built.id,
              title: built.title,
              artist: built.artist,
              artwork: built.artwork,
              durationSec: ov.durationSec,
              url: built.url,
            )
          : built;
      if (resolved.url.isNotEmpty) {
        _resolvedOverrideTracks.remove(ov.key);
        _resolvedOverrideTracks[ov.key] = resolved;
        while (_resolvedOverrideTracks.length > maxTrackSourceOverrides) {
          _resolvedOverrideTracks.remove(_resolvedOverrideTracks.keys.first);
        }
      }
      return resolved;
    } catch (_) {
      return original;
    }
  }

  /// Resolves [track] against saved persistent source overrides, returning
  /// [track] unchanged when no override exists.
  Future<Track> resolveTrackWithSourceOverride(Track track) async {
    await ensureSourceOverridesLoaded();
    final ov = resolveTrackSourceOverrideFromMap(
      _trackSourceOverrides,
      _key(track),
    );
    if (ov == null) return track;
    Map<String, Track>? localById;
    if (ov.source == 'local' && !_resolvedOverrideTracks.containsKey(ov.key)) {
      try {
        final localList = await importedTracks();
        localById = {for (final t in localList) t.id: t};
      } catch (_) {}
    }
    return _materializeSourceOverride(track, ov, localById);
  }

  /// Resolves every track in [list] that has a saved persistent source override.
  /// Fast-paths without allocating when no tracks in [list] are overridden.
  Future<List<Track>> resolveTracksWithSourceOverrides(List<Track> list) async {
    if (list.isEmpty) return list;
    await ensureSourceOverridesLoaded();
    if (_trackSourceOverrides.isEmpty) return list;
    Map<int, TrackSourceOverride>? hits;
    var needLocal = false;
    for (var i = 0; i < list.length; i++) {
      final ov = resolveTrackSourceOverrideFromMap(
        _trackSourceOverrides,
        _key(list[i]),
      );
      if (ov != null) {
        (hits ??= <int, TrackSourceOverride>{})[i] = ov;
        if (ov.source == 'local' && !_resolvedOverrideTracks.containsKey(ov.key)) {
          needLocal = true;
        }
      }
    }
    if (hits == null) return list;
    Map<String, Track>? localById;
    if (needLocal) {
      try {
        final localList = await importedTracks();
        localById = {for (final t in localList) t.id: t};
      } catch (_) {}
    }
    final out = List<Track>.of(list);
    final entries = hits.entries.toList();
    final materialized = await Future.wait<Track>([
      for (final e in entries)
        _materializeSourceOverride(list[e.key], e.value, localById),
    ]);
    for (var k = 0; k < entries.length; k++) {
      out[entries[k].key] = materialized[k];
    }
    return out;
  }

  // Equalizer sync + persistence (universal + per-track overrides)
  Future<void> loadAudioSettings() async {
    try {
      final vals = await Future.wait<String?>([
        getSetting(key: 'audio_norm_loudness').catchError((_) => null),
        getSetting(key: 'audio_master_volume').catchError((_) => null),
        getSetting(key: universalEqSettingKey).catchError((_) => null),
        getSetting(key: trackEqOverridesSettingKey).catchError((_) => null),
        getSetting(key: trackSourceOverridesSettingKey).catchError((_) => null),
        getSetting(key: nextTrackPrefetchModeSettingKey).catchError((_) => null),
      ]);
      nextTrackPrefetchMode.value = NextTrackPrefetchMode.parse(vals[5]);
      normLoudness = vals[0] != '0';
      final rawVol = double.tryParse(vals[1] ?? '');
      if (rawVol != null && rawVol.isFinite) {
        final v = rawVol.clamp(0.0, 1.0);
        masterVolume.value = v;
        if (v > 0.0) _lastNonZeroVolume = v;
        if (_ap.processingState != ProcessingState.idle) {
          unawaited(_applyDeckGain(_activeDeck, current, fadeFactor: _xfadeInFactor));
        }
      }
      final rawEq = vals[2];
      if (rawEq != null && rawEq.isNotEmpty) {
        final decoded = jsonDecode(rawEq);
        if (decoded is List) {
          _savedEqGains = [for (final x in decoded) (x as num).toDouble()];
        }
      }
      final parsedOverrides = decodeTrackEqOverridesJson(vals[3]);
      if (parsedOverrides.isNotEmpty) {
        _trackEqOverrides
          ..clear()
          ..addAll(parsedOverrides);
      }
      final parsedSourceOverrides = decodeTrackSourceOverridesJson(vals[4]);
      if (parsedSourceOverrides.isNotEmpty) {
        final recent = Map<String, TrackSourceOverride>.of(_trackSourceOverrides);
        _trackSourceOverrides
          ..clear()
          ..addAll(parsedSourceOverrides)
          ..addAll(recent);
        while (_trackSourceOverrides.length > maxTrackSourceOverrides) {
          _trackSourceOverrides.remove(_trackSourceOverrides.keys.first);
        }
      }
      _sourceOverridesLoaded = true;
      eqVersion.value++;
      unawaited(applyEffectiveEqForTrack(current, deckIdx: _activeDeck));
    } catch (_) {}
  }

  void _scheduleSaveUniversalEq() {
    _eqSaveDebounce?.cancel();
    _eqSaveDebounce = Timer(const Duration(milliseconds: 350), () {
      final g = _savedEqGains;
      if (g != null) {
        setSetting(key: universalEqSettingKey, value: jsonEncode(g)).catchError((_) {});
      }
    });
  }

  void _scheduleSaveTrackEqOverrides() {
    _trackEqSaveDebounce?.cancel();
    _trackEqSaveDebounce = Timer(const Duration(milliseconds: 350), () {
      setSetting(
        key: trackEqOverridesSettingKey,
        value: encodeTrackEqOverridesJson(_trackEqOverrides),
      ).catchError((_) {});
    });
  }

  Future<void> setUniversalEqGains(List<double> gains) async {
    _savedEqGains = [
      for (final g in gains) g.isFinite ? g.clamp(-24.0, 24.0) : 0.0,
    ];
    _scheduleSaveUniversalEq();
    eqVersion.value++;
    final cur = current;
    if (!hasTrackEq(cur)) {
      await applyEffectiveEqForTrack(cur, deckIdx: _activeDeck);
      final standby = 1 - _activeDeck;
      if (_xfadeTimer == null && _cachedEqParams[standby] != null) {
        unawaited(applyEffectiveEqForTrack(cur, deckIdx: standby));
      }
    }
  }

  Future<void> setTrackEqGains(Track track, List<double> gains) async {
    final key = _key(track);
    final clean = <double>[
      for (final g in gains) g.isFinite ? g.clamp(-24.0, 24.0) : 0.0,
    ];
    // Refresh insertion order for simple LRU capping.
    _trackEqOverrides.remove(key);
    _trackEqOverrides[key] = clean;
    while (_trackEqOverrides.length > maxTrackEqOverrides) {
      _trackEqOverrides.remove(_trackEqOverrides.keys.first);
    }
    _scheduleSaveTrackEqOverrides();
    eqVersion.value++;
    final cur = current;
    if (cur != null && _key(cur) == key) {
      await applyEffectiveEqForTrack(cur, deckIdx: _activeDeck);
      final standby = 1 - _activeDeck;
      if (_xfadeTimer == null && _cachedEqParams[standby] != null) {
        unawaited(applyEffectiveEqForTrack(cur, deckIdx: standby));
      }
    }
  }

  Future<void> clearTrackEq(Track track) async {
    final key = _key(track);
    final removed = _trackEqOverrides.remove(key) != null;
    if (removed) {
      _scheduleSaveTrackEqOverrides();
    }
    eqVersion.value++;
    final cur = current;
    if (cur != null && _key(cur) == key) {
      await applyEffectiveEqForTrack(cur, deckIdx: _activeDeck);
      final standby = 1 - _activeDeck;
      if (_xfadeTimer == null && _cachedEqParams[standby] != null) {
        unawaited(applyEffectiveEqForTrack(cur, deckIdx: standby));
      }
    }
  }

  Future<void> applyEffectiveEqForTrack(Track? track, {int? deckIdx}) async {
    if (kIsWeb) return;
    final targetDeck = deckIdx ?? _activeDeck;
    if (targetDeck < 0 || targetDeck >= _eqs.length) return;
    final eq = _eqs[targetDeck];
    AndroidEqualizerParameters? params = _cachedEqParams[targetDeck];
    if (params == null) {
      try {
        params = await eq.parameters.timeout(const Duration(milliseconds: 120));
        _cachedEqParams[targetDeck] = params;
      } catch (_) {
        // Deck is not yet active; stored gains will auto-apply once it activates.
        return;
      }
    }
    final hasCustom = hasTrackEq(track);
    if (!hasCustom && (_savedEqGains == null || _savedEqGains!.isEmpty)) {
      await _applyGainsToDeck(
        targetDeck,
        const <double>[],
        preloadedParams: params,
      );
      return;
    }
    final gains = effectiveEqGainsFor(track, params.bands.length);
    await _applyGainsToDeck(targetDeck, gains, preloadedParams: params);
  }

  Future<void> _applyGainsToDeck(
    int deckIdx,
    List<double> gains, {
    AndroidEqualizerParameters? preloadedParams,
  }) {
    if (kIsWeb || deckIdx < 0 || deckIdx >= _eqs.length) {
      return Future<void>.value();
    }
    final seq = ++_eqDeckSeq[deckIdx];
    final snapshot = List<double>.of(gains);
    final op = _eqDeckChain[deckIdx].then((_) async {
      // Skip superseded intermediate drag frames so latest gains always win cleanly.
      if (seq != _eqDeckSeq[deckIdx]) return;
      await _applyGainsToDeckSerialized(
        deckIdx,
        snapshot,
        seq: seq,
        preloadedParams: preloadedParams,
      );
    });
    _eqDeckChain[deckIdx] = op.catchError((_) {});
    return op;
  }

  Future<void> _applyGainsToDeckSerialized(
    int deckIdx,
    List<double> gains, {
    required int seq,
    AndroidEqualizerParameters? preloadedParams,
  }) async {
    final eq = _eqs[deckIdx];
    AndroidEqualizerParameters? params =
        preloadedParams ?? _cachedEqParams[deckIdx];
    if (params == null) {
      try {
        params = await eq.parameters.timeout(const Duration(milliseconds: 120));
        _cachedEqParams[deckIdx] = params;
      } catch (_) {
        return;
      }
    }
    if (seq != _eqDeckSeq[deckIdx]) return;
    final resolvedParams = params;
    _eqApplyDepth++;
    if (deckIdx == 0) {
      _eqIgnoreStreamUntil =
          DateTime.now().add(const Duration(milliseconds: 300));
    }
    try {
      final effective = List<double>.generate(
        resolvedParams.bands.length,
        (i) => i < gains.length && gains[i].isFinite
            ? gains[i].clamp(resolvedParams.minDecibels, resolvedParams.maxDecibels)
            : 0.0,
        growable: false,
      );
      final anyActive = effective.any((g) => g.abs() > 0.05);
      if (anyActive) {
        await eq.setEnabled(true);
      }
      for (var i = 0; i < resolvedParams.bands.length; i++) {
        if (seq != _eqDeckSeq[deckIdx]) return;
        if ((resolvedParams.bands[i].gain - effective[i]).abs() > 0.01) {
          await resolvedParams.bands[i].setGain(effective[i]);
        }
      }
      if (!anyActive && seq == _eqDeckSeq[deckIdx]) {
        await eq.setEnabled(false);
      }
    } catch (_) {
    } finally {
      if (deckIdx == 0) {
        _eqIgnoreStreamUntil =
            DateTime.now().add(const Duration(milliseconds: 250));
      }
      _eqApplyDepth = math.max(0, _eqApplyDepth - 1);
    }
  }

  void _hookPrimaryEqSync() {
    if (kIsWeb || _eqPrimaryHooked) return;
    _eqPrimaryHooked = true;
    _eqs[0].parameters.then((params) async {
      _cachedEqParams[0] = params;
      await applyEffectiveEqForTrack(current, deckIdx: 0);
      for (final b in params.bands) {
        b.gainStream.listen((_) {
          if (_eqApplyDepth > 0 ||
              DateTime.now().isBefore(_eqIgnoreStreamUntil)) {
            return;
          }
          // Legacy fallback: only sync direct band writes when not using a per-track override.
          if (hasTrackEq(current)) return;
          _savedEqGains = [for (final x in params.bands) x.gain];
          if (_xfadeTimer == null && _cachedEqParams[1] != null) {
            unawaited(_applyGainsToDeck(1, _savedEqGains!));
          }
          _scheduleSaveUniversalEq();
          eqVersion.value++;
        });
      }
    }).catchError((_) {});
    _eqs[1].parameters.then((params) async {
      _cachedEqParams[1] = params;
      if (_activeDeck == 1) {
        await applyEffectiveEqForTrack(current, deckIdx: 1);
      }
    }).catchError((_) {});
  }

  void _checkCrossfade(Duration pos) {
    if (_suppressCrossfadeForCurrentTrack) return;
    if (_lastManualSeekAt != null &&
        DateTime.now().difference(_lastManualSeekAt!) < const Duration(milliseconds: 900)) {
      return;
    }
    final total = _ap.duration;
    if (kIsWeb || fadeSec <= 0 || room != null || loopKey != null || !_ap.playing || total == null) return;
    if (total.inSeconds <= fadeSec * 3) return;
    final curIdx = _ap.currentIndex;
    if (curIdx == null || curIdx < 0 || curIdx + 1 >= tracks.length) return;
    final nextTrack = tracks[curIdx + 1];
    // [B7] Skip dual-deck overlap unless `i+1` is already cached on disk (or local)
    // so weak networks don't starve track `i` with a competing standby stream.
    if (!_isTrackCachedForGapless(nextTrack)) return;
    final remMs = (total - pos).inMilliseconds;
    if (remMs < 0) return;

    final inPrepCooldown = _prepFailedGen == _gen &&
        _prepFailedIdx == curIdx &&
        DateTime.now().isBefore(_prepCooldownUntil);

    // 1. Prepare standby deck ~4 seconds before the fade window begins.
    if (remMs <= (fadeSec + 4) * 1000 &&
        !_preparing &&
        !_prepReady &&
        !inPrepCooldown &&
        _xfadeTimer == null &&
        (_prepGen != _gen || _prepForIdx != curIdx)) {
      _prepareStandbyForCrossfade(curIdx);
    }

    // 2. Start true dual-deck equal-power overlap when reaching the fade window.
    if (remMs <= fadeSec * 1000 &&
        _prepReady &&
        _prepGen == _gen &&
        _prepForIdx == curIdx &&
        _xfadeTimer == null) {
      unawaited(_beginCrossfadeOverlap(curIdx));
    }
  }

  Future<void> _prepareStandbyForCrossfade(int curIdx) async {
    _preparing = true;
    final gen = _gen;
    final prepEpoch = ++_prepEpoch;
    final keepBack = math.max(0, (curIdx + 1) - 5);
    final subTracks = List<Track>.of(tracks.sublist(keepBack));
    final nextLocalIdx = (curIdx + 1) - keepBack;
    try {
      final standby = _standby;
      await standby.pause();
      if (prepEpoch != _prepEpoch || gen != _gen) return;
      await standby.setVolume(0.0);
      await standby.setLoopMode(LoopMode.off);
      await standby.setSpeed(_ap.speed);
      final standbySources = _useAndroidSourceIsolation
          ? subTracks.sublist(0, nextLocalIdx + 1).map(_source).toList()
          : subTracks.map(_source).toList();
      await standby.setAudioSources(standbySources, initialIndex: nextLocalIdx);
      if (prepEpoch != _prepEpoch ||
          gen != _gen ||
          room != null ||
          !_ap.playing ||
          _ap.currentIndex != curIdx) {
        return;
      }
      unawaited(applyEffectiveEqForTrack(subTracks[nextLocalIdx], deckIdx: 1 - _activeDeck));
      unawaited(_ensureLoudnessHint(subTracks[nextLocalIdx]));
      _prepGen = gen;
      _prepForIdx = curIdx;
      _prepKeepBack = keepBack;
      _prepSubTracks = subTracks;
      _prepNewLocalIdx = nextLocalIdx;
      _prepReady = true;
    } catch (_) {
      if (prepEpoch == _prepEpoch && gen == _gen) {
        _prepFailedGen = gen;
        _prepFailedIdx = curIdx;
        _prepCooldownUntil = DateTime.now().add(const Duration(seconds: 15));
      }
    } finally {
      _preparing = false;
    }
  }

  Future<void> _beginCrossfadeOverlap(int curIdx) async {
    if (!_prepReady || _prepGen != _gen || _prepForIdx != curIdx || _xfadeTimer != null) return;
    _prepReady = false;
    final nextLocalIdx = _prepNewLocalIdx;
    final subTracks = _prepSubTracks;
    final keepBack = _prepKeepBack;
    if (nextLocalIdx < 0 || nextLocalIdx >= subTracks.length) return;

    _finalizePlay(endedNaturally: true);

    var sleepStopped = false;
    if (sleepAfterTracks != null) {
      sleepAfterTracks = sleepAfterTracks! - 1;
      if (sleepAfterTracks! <= 0) {
        sleepAfterTracks = null;
        sleepStopped = true;
      }
    }

    final outgoingDeckIdx = _activeDeck;
    final outgoingDeck = _decks[outgoingDeckIdx];
    final outgoingTrack = _activeTrack;
    final incomingDeckIdx = 1 - _activeDeck;
    final incomingDeck = _decks[incomingDeckIdx];

    _activeDeck = incomingDeckIdx;
    _fadingDeck = outgoingDeck;

    windowStart += keepBack;
    tracks = subTracks;
    _apSourceCount =
        _useAndroidSourceIsolation ? nextLocalIdx + 1 : subTracks.length;
    _items = tracks.map(toItem).toList();
    _activeIdx = nextLocalIdx;
    _lastIndex = nextLocalIdx;
    _lastNonNullIndex = nextLocalIdx;
    _activeTrack = tracks[nextLocalIdx];
    _playedMs = 0;
    _lastPosMs = 0;
    _lastPlayingPosMs = 0;
    _lastPlayingPosTrackKey = _key(_activeTrack!);
    _savedErrorResumePos = Duration.zero;
    _savedErrorResumeTrackKey = null;
    _knownDurMs = (_activeTrack!.durationSec * 1000).round();
    _finalized = false;
    _manualSkip = false;
    _counted = null;
    _lastManualSeekAt = null;
    _suppressCrossfadeForCurrentTrack = false;
    if (_userQueuedCount > 0) _userQueuedCount = math.max(0, _userQueuedCount - 1);

    if (sleepStopped) {
      _fadingDeck = null;
      unawaited(outgoingDeck.stop().catchError((_) {}));
      _userWantsPlaying = false;
      _cancelAutoAdvanceWatchdog();
      _cancelNetworkRecovery();
      if (nextLocalIdx < _items.length) mediaItem.add(_items[nextLocalIdx]);
      queue.add(List.of(_items));
      _emitDeckSnapshot();
      _scheduleSavePlayback();
      return;
    }

    _xfadeInFactor = 0.0;
    _xfadeOutFactor = 1.0;

    unawaited(applyEffectiveEqForTrack(_activeTrack, deckIdx: incomingDeckIdx));
    eqVersion.value++;
    await _applyDeckGain(incomingDeckIdx, _activeTrack, fadeFactor: 0.0);
    unawaited(_ensureLoudnessHint(_activeTrack!));

    if (nextLocalIdx < _items.length) mediaItem.add(_items[nextLocalIdx]);
    queue.add(List.of(_items));
    _emitDeckSnapshot();
    _scheduleSavePlayback();
    unawaited(_syncLoop());
    _extend(nextLocalIdx);
    _schedulePrewarm(nextLocalIdx);
    _prefetchActiveAlbum(_activeTrack);
    for (var k = 1; k <= 2 && nextLocalIdx + k < _items.length; k++) {
      final art = _items[nextLocalIdx + k].artUri?.toString();
      prefetchArt(art);
      prefetchArt(art, size: 52);
    }

    _userWantsPlaying = true;
    _lastTrackTransitionAt = DateTime.now();
    unawaited(_startDeckPlay(incomingDeck, onError: (Object e) {
      _logDiag('xfade_play_err: $e');
    }));

    final totalMs = (fadeSec * 1000).clamp(500, 12000);
    final startedAt = DateTime.now();
    final xfadeToken = ++_xfadeToken;
    var tickInFlight = false;
    var xfadeDone = false;
    _xfadeTimer = Timer.periodic(const Duration(milliseconds: 50), (t) {
      if (xfadeDone || xfadeToken != _xfadeToken) {
        t.cancel();
        return;
      }
      final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
      final frac = (elapsedMs / totalMs).clamp(0.0, 1.0);
      // Give the incoming deck 600ms to finish starting over the platform
      // channel before treating `!_ap.playing` as a user pause.
      if (frac >= 1.0 || (elapsedMs >= 600 && !_ap.playing)) {
        xfadeDone = true;
        t.cancel();
        _xfadeTimer = null;
        _xfadeInFactor = 1.0;
        _xfadeOutFactor = 0.0;
        _fadingDeck = null;
        unawaited(() async {
          await _applyDeckGain(incomingDeckIdx, _activeTrack, fadeFactor: 1.0);
          await outgoingDeck.stop().catchError((_) {});
        }());
        return;
      }
      if (tickInFlight) return;
      tickInFlight = true;
      // Equal-power crossfade curve: keeps perceived energy flat across transition.
      _xfadeOutFactor = math.cos(frac * math.pi / 2);
      _xfadeInFactor = math.sin(frac * math.pi / 2);
      final outF = _xfadeOutFactor;
      final inF = _xfadeInFactor;
      unawaited(
        Future.wait<void>([
          _applyDeckGain(outgoingDeckIdx, outgoingTrack, fadeFactor: outF, fadeOnly: true),
          _applyDeckGain(incomingDeckIdx, _activeTrack, fadeFactor: inF, fadeOnly: true),
        ]).whenComplete(() {
          tickInFlight = false;
          if (xfadeToken != _xfadeToken) {
            unawaited(_applyDeckGain(_activeDeck, current, fadeFactor: 1.0, fadeOnly: true));
          } else if (xfadeDone && _activeDeck == incomingDeckIdx) {
            unawaited(_applyDeckGain(incomingDeckIdx, _activeTrack, fadeFactor: 1.0, fadeOnly: true));
          }
        }),
      );
    });
  }

  void _emitDeckSnapshot() {
    _playingCtrl.add(_ap.playing);
    _posCtrl.add(_ap.position);
    _durationCtrl.add(_ap.duration);
    _indexCtrl.add(_ap.currentIndex);
    _loopModeCtrl.add(_effectiveLoopMode);
    _broadcast(_ap.playbackEvent);
  }

  /// Whether the active queue belongs to «Моя волна» (affects wave feedback & rebuilds).
  bool isWave = false;

  /// Streaming-style queue shuffle: keeps the currently playing track uninterrupted,
  /// shuffles upcoming items, and restores original playlist/album order when turned off.
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);
  List<Track>? _unshuffledFull;
  List<Track>? _preShuffleUpcoming;

  int? _counted;
  int? _lastIndex;
  int? _activeIdx;
  Track? _activeTrack;
  int _playedMs = 0;
  int? _lastPosMs;
  int _knownDurMs = 0;
  bool _finalized = false;
  bool _manualSkip = false;

  void suppressFinalizeFor(Track t) {
    if (_activeTrack != null && _activeTrack!.source == t.source && _activeTrack!.id == t.id) {
      _finalized = true;
    }
  }

  void suppressFinalizeWhere(bool Function(Track) test) {
    if (_activeTrack != null && test(_activeTrack!)) {
      _finalized = true;
    }
  }

  void _finalizePlay({required bool endedNaturally, bool manualSkip = false}) {
    if (_finalized || _activeTrack == null) return;
    _finalized = true;
    if (incognitoOn.value) return;
    final t = _activeTrack!;
    final durSec = _knownDurMs > 0 ? _knownDurMs / 1000.0 : t.durationSec;
    final playedSec = _playedMs / 1000.0;
    final frac = durSec > 0 ? (playedSec / durSec) : 0.0;
    final naturalComplete = endedNaturally && ((durSec > 0 && frac >= 0.50) || playedSec >= 30.0);
    String? outcome;
    if (naturalComplete || (durSec > 0 && frac >= 0.85) || (durSec <= 0 && playedSec >= 120.0)) {
      outcome = 'complete';
    } else if ((durSec > 0 && frac >= 0.40) || playedSec >= 90.0) {
      outcome = 'partial';
    } else if ((playedSec >= 1.5 || (manualSkip && isWave)) && (durSec <= 0 || frac < 0.30)) {
      outcome = 'skip';
    }
    if (outcome != null) {
      WaveFeedback.note(t.source, t.id, t.title, t.artist, outcome, inWave: isWave, listenedSec: playedSec);
      recordWaveOutcome(outcome, inWave: isWave);
    }
    final radioCb = _onRadioOutcome;
    if (radioCb != null) {
      final sessionOutcome = outcome ??
          (manualSkip && (durSec <= 0 || frac < 0.30) ? 'skip' : null);
      if (sessionOutcome != null) {
        radioCb(t, sessionOutcome, playedSec);
        final pruneFn = _shouldPruneOnSkip;
        if (sessionOutcome == 'skip' && playedSec < 18.0 && pruneFn != null) {
          unawaited(removeUpcomingWhere((cand) => pruneFn(cand, t)));
        }
      }
    }
  }

  DateTime? _lastFetchRetry;
  Timer? _fetchMoreRetryTimer;
  int _fetchMoreRetryCount = 0;
  static const int _maxFetchMoreRetries = 20;

  void _cancelFetchMoreRetry() {
    _fetchMoreRetryTimer?.cancel();
    _fetchMoreRetryTimer = null;
    _fetchMoreRetryCount = 0;
  }

  void _scheduleFetchMoreRetryIfStarved(int expectedGen) {
    if (expectedGen != _gen ||
        _restoredUnloaded ||
        room != null ||
        _loopAll ||
        _shouldLoopShuffledBase ||
        tracks.isEmpty) {
      return;
    }
    final curIdx = _currentIdx ?? _activeIdx ?? 0;
    final ahead = (tracks.length - 1 - curIdx) + _pending.length;
    if (ahead > 5) {
      _cancelFetchMoreRetry();
      return;
    }
    if (_fetchMoreRetryCount >= _maxFetchMoreRetries ||
        _fetchMoreRetryTimer != null) {
      return;
    }
    _fetchMoreRetryCount++;
    final baseDelay = debugFetchMoreRetryInterval;
    final delay = baseDelay >= const Duration(seconds: 1)
        ? Duration(
            milliseconds: math.min(
              const Duration(seconds: 30).inMilliseconds,
              baseDelay.inMilliseconds * math.min(_fetchMoreRetryCount, 3),
            ),
          )
        : baseDelay;
    _logDiag('wave_refill_retry_sched #$_fetchMoreRetryCount ahead=$ahead');
    _fetchMoreRetryTimer = Timer(delay, () {
      _fetchMoreRetryTimer = null;
      if (expectedGen != _gen ||
          _restoredUnloaded ||
          room != null ||
          tracks.isEmpty) {
        return;
      }
      final idx = _currentIdx ?? _activeIdx ?? 0;
      final curAhead = (tracks.length - 1 - idx) + _pending.length;
      if (curAhead <= 5) {
        unawaited(_fetchMore(idx));
      }
    });
  }

  void _hookAudioSessionInterruptions() {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    unawaited(() async {
      try {
        final session = await AudioSession.instance;
        session.becomingNoisyEventStream.listen((_) {
          _logDiag('audio_session_becoming_noisy');
          _userWantsPlaying = false;
          _cancelAutoAdvanceWatchdog();
          _cancelNetworkRecovery();
          _cancelPendingErrorRecovery();
          unawaited(pause());
        });
        session.interruptionEventStream.listen((event) {
          if (event.begin && event.type != AudioInterruptionType.duck) {
            _logDiag('audio_session_interruption_${event.type.name}');
            _userWantsPlaying = false;
            _cancelAutoAdvanceWatchdog();
            _cancelNetworkRecovery();
            _cancelPendingErrorRecovery();
            _cancelCrossfade();
            _broadcast(_ap.playbackEvent);
          }
        });
      } catch (_) {}
    }());
  }

  PolyAudioHandler() {
    _hookPrimaryEqSync();
    _hookAudioSessionInterruptions();
    for (var d = 0; d < 2; d++) {
      final deckIdx = d;
      final p = _decks[deckIdx];

      p.createPositionStream(minPeriod: const Duration(milliseconds: 120), maxPeriod: const Duration(milliseconds: 250)).listen((pos) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        _checkCrossfade(pos);
      });

      p.positionStream.listen((pos) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        _posCtrl.add(pos);
        if (_trimmingPrefix) return;
        final i = p.currentIndex;
        final t = current;
        if (i == null || t == null) return;
        final curMs = pos.inMilliseconds;
        final isReadyPlaying =
            p.playing && p.processingState == ProcessingState.ready;
        if (i == _activeIdx && _activeTrack != null && isReadyPlaying) {
          final activeKey = _key(_activeTrack!);
          if (_lastPosMs != null) {
            final delta = curMs - _lastPosMs!;
            if (delta > 0 && delta <= 2500) {
              _playedMs += delta;
            }
          }
          // [A1] Only track `_lastPosMs` & high-water `_lastPlayingPosMs` while
          // actively `ready && playing`, and never let a spurious 0ms tick wipe a
          // positive cursor (explicit seek(0) updates these fields directly).
          if (curMs > 0 || (_lastPosMs ?? 0) == 0) {
            _lastPosMs = curMs;
          }
          if (_lastPlayingPosTrackKey != activeKey) {
            _lastPlayingPosTrackKey = activeKey;
            _lastPlayingPosMs = curMs;
          } else if (curMs > (_lastPlayingPosMs ?? 0)) {
            _lastPlayingPosMs = curMs;
          }
          // Clear saved error resume position ONLY after sustained playback near saved pos.
          if (_savedErrorResumePos > Duration.zero &&
              pos >= _savedErrorResumePos - const Duration(seconds: 5)) {
            _savedErrorResumePos = Duration.zero;
            _savedErrorResumeTrackKey = null;
          }
        }
        if (p.playing && room == null && !incognitoOn.value && tracks.isNotEmpty) {
          final now = DateTime.now();
          if (_lastPeriodicSaveAt == null ||
              now.difference(_lastPeriodicSaveAt!).inMilliseconds >= 30000) {
            _lastPeriodicSaveAt = now;
            unawaited(_writePlaybackState());
          }
        }
        // Keep endless wave & normal radio buffered if a previous refill failed transiently.
        final ahead = (tracks.length - 1 - i) + _pending.length;
        if (ahead <= 5 &&
            !(_loadingMore && _loadingMoreGen == _refillGen) &&
            room == null &&
            !_loopAll &&
            !_shouldLoopShuffledBase &&
            (_lastFetchRetry == null || DateTime.now().difference(_lastFetchRetry!).inSeconds >= 6)) {
          _fetchMore(i);
        }
        if (_counted == i) return;
        final dur = p.duration?.inSeconds ?? t.durationSec.round();
        final needMs = ((dur > 0 && dur < 60 ? dur / 2.0 : 30.0) * 1000).round();
        if (_playedMs >= needMs) {
          _counted = i;
          if (!incognitoOn.value && !isPlaceholderOfflineTrack(t.title, t.artist)) {
            recordListen(artist: t.artist, seconds: dur > 0 ? dur.toDouble() : 30)
                .then((_) => scheduleSync(const Duration(seconds: 15)))
                .catchError((_) {});
            recordListenTime(dur > 0 ? dur.toDouble() : 30).catchError((_) {});
            recordHistory(t).catchError((_) {});
          }
        }
      });

      p.playbackEventStream.listen((e) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        _broadcast(e);
      });

      p.playingStream.listen((v) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        _playingCtrl.add(v);
        _broadcast(p.playbackEvent);
        if (v) {
          _cancelAutoAdvanceWatchdog();
          final idx = p.currentIndex;
          if (idx != null) _schedulePrewarm(idx);
        } else {
          final recentTransition =
              DateTime.now().difference(_lastTrackTransitionAt) <
                  const Duration(milliseconds: 1600);
          final atCompletedOrIdle =
              p.processingState == ProcessingState.completed ||
                  p.processingState == ProcessingState.idle;
          if (!recentTransition &&
              !atCompletedOrIdle &&
              _loadingGen == -1 &&
              !_isRetryingPlayback &&
              _errorSettleTimer == null &&
              _errorRetryTimer == null &&
              _networkRecoveryTimer == null) {
            _cancelPrewarm(keepTrack: current, notifyProxy: true);
            _userWantsPlaying = false;
            _cancelAutoAdvanceWatchdog();
            _cancelStallRecoveryWatchdog();
          }
        }
      });

      p.loopModeStream.listen((m) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        _loopModeCtrl.add(_effectiveLoopMode);
      });

      p.processingStateStream.distinct().listen((st) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        if (st == ProcessingState.buffering || st == ProcessingState.loading) {
          // [A5] Immediately cancel/pause competing background prefetch whenever
          // the active stream stalls into buffering so all bandwidth goes to active audio!
          if (st == ProcessingState.buffering) {
            _cancelPrewarm(keepTrack: current, notifyProxy: true);
          }
          _bufferingSince ??= DateTime.now();
          _stallTimer?.cancel();
          _stallTimer = Timer(const Duration(milliseconds: 3500), () {
            final curSt = _ap.processingState;
            if ((curSt == ProcessingState.buffering || curSt == ProcessingState.loading) && _ap.playing) {
              final cur = current;
              _logDiag(
                'audio_stall ${curSt.name}>3.5s ${cur != null ? _safeTrackKey(cur) : "none"} pos=${_ap.position.inSeconds}s',
              );
            }
          });
          _armStallRecoveryWatchdog(deckIdx, _gen);
        } else {
          _stallTimer?.cancel();
          _stallTimer = null;
          _cancelStallRecoveryWatchdog(
            resetAttempts: st == ProcessingState.ready && p.playing,
          );
          final since = _bufferingSince;
          _bufferingSince = null;
          // [B8] Auto-advance resume check on exit from buffering/loading to ready
          // (handles weak networks where buffering takes > 650ms).
          if (st == ProcessingState.ready &&
              _pendingAutoAdvanceResume &&
              _pendingAutoAdvanceGen == _gen &&
              _pendingAutoAdvanceIdx == _currentIdx &&
              _userWantsPlaying &&
              room == null &&
              !p.playing) {
            _pendingAutoAdvanceResume = false;
            _autoAdvanceTimer?.cancel();
            _autoAdvanceTimer = null;
            _logDiag('auto_advance_resume_on_ready #${windowStart + (_currentIdx ?? 0)}');
            unawaited(_startDeckPlay(_ap));
          }
          if (st == ProcessingState.ready && p.playing) {
            _isRetryingPlayback = false;
            _cancelNetworkRecovery();
            if (_savedErrorResumePos <= Duration.zero ||
                p.position >= _savedErrorResumePos - const Duration(seconds: 5)) {
              _savedErrorResumePos = Duration.zero;
              _savedErrorResumeTrackKey = null;
            }
            _errorCoordinator.resetForHealthyPlayback();
            final idx = p.currentIndex;
            if (idx != null) _schedulePrewarm(idx);
          }
          if (st == ProcessingState.completed) {
            // [A4] On Android source-isolated decks, if `i+1` wasn't cached yet
            // when track `i` ended (or RepeatAll wrapped to 0 while ExoPlayer
            // ran with LoopMode.off), advance seamlessly to `nextIdx` now!
            final nextIdx = _resolveNextQueueIndex();
            if (_useAndroidSourceIsolation &&
                _userWantsPlaying &&
                room == null &&
                nextIdx != null) {
              _lastTrackTransitionAt = DateTime.now();
              unawaited(
                _seekToNextSafe(
                  expectedGen: _gen,
                  resumePlayback: true,
                ).catchError((_) {}),
              );
            } else {
              _scheduleFetchMoreRetryIfStarved(_gen);
            }
          }
          if (since != null && st == ProcessingState.ready) {
            final waitMs = DateTime.now().difference(since).inMilliseconds;
            if (waitMs >= 3500) {
              _logDiag('stall_recovered ${waitMs}ms');
            }
          }
        }
      });

      p.errorStream.listen((Object err) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        if (isBenignPlaybackError(err)) {
          _logDiag('playback_err_ignored_benign: $err');
          return;
        }
        if (_loadingGen != -1) {
          _logDiag('playback_err_ignored_loading: $err');
          return;
        }
        final errIdxFromPlayer = err is PlayerException ? err.index : null;
        final curIdx = _currentIdx ?? _activeIdx;
        if (errIdxFromPlayer != null &&
            curIdx != null &&
            errIdxFromPlayer != curIdx) {
          _logDiag('playback_err_ignored_stale_idx($errIdxFromPlayer!=$curIdx): $err');
          return;
        }
        // [A1] Synchronously snapshot playback position right on error arrival
        // BEFORE `_errorSettleTimer` waits and BEFORE platform emits `idle + pos=0`!
        _snapshotSavedResumePos();
        final errGen = _gen;
        final cur = current;
        final errKey = cur != null ? _key(cur) : null;
        final now = DateTime.now();
        var settleDelay = const Duration(milliseconds: 280);
        if (now.isBefore(_switchingTrackUntil)) {
          final extra = _switchingTrackUntil.difference(now) +
              const Duration(milliseconds: 60);
          if (extra > settleDelay) {
            settleDelay = extra > const Duration(milliseconds: 600)
                ? const Duration(milliseconds: 600)
                : extra;
          }
        }
        _errorSettleTimer?.cancel();
        _errorSettleTimer = Timer(settleDelay, () {
          _errorSettleTimer = null;
          unawaited(
            _handleSettledPlaybackError(
              deckIdx: deckIdx,
              errGen: errGen,
              errIdx: curIdx,
              errKey: errKey,
              err: err,
              errorIndex: errIdxFromPlayer,
            ),
          );
        });
      });

      p.currentIndexStream.listen((i) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        _indexCtrl.add(i);
        // [A1] Ignore `idx -> null -> idx` bounces for the SAME track so error
        // recovery / resume position is never wiped mid-reload!
        if (i == null) {
          return;
        }
        final prevIdx = _lastNonNullIndex;
        final wasManual = _manualSkip;
        final sameTrackBounce = prevIdx != null &&
            i == prevIdx &&
            i < tracks.length &&
            _activeTrack != null &&
            _key(tracks[i]) == _key(_activeTrack!);
        if (prevIdx != null && i != prevIdx) {
          final prevDurSec = _knownDurMs > 0 ? _knownDurMs / 1000.0 : (_activeTrack?.durationSec ?? 0.0);
          final prevCursorSec = ((_lastPosMs ?? _lastPlayingPosMs ?? 0)) / 1000.0;
          final prevPlayedSec = _playedMs / 1000.0;
          final minPlayed = prevDurSec > 0 ? (prevDurSec * 0.5).clamp(5.0, 30.0) : 15.0;
          final endedNat = !_manualSkip &&
              prevPlayedSec >= minPlayed &&
              (prevDurSec <= 0 ? prevPlayedSec >= 15.0 : prevCursorSec >= prevDurSec - 3.0);
          _finalizePlay(endedNaturally: endedNat, manualSkip: _manualSkip);
          _manualSkip = false;
        }
        if (!sameTrackBounce && i < tracks.length && (i != prevIdx || _activeTrack == null)) {
          _cancelPendingErrorRecovery();
          _cancelNetworkRecovery();
          _errorCoordinator.resetForTrackChange();
          _activeIdx = i;
          _activeTrack = tracks[i];
          _playedMs = 0;
          _lastPosMs = null;
          _lastPlayingPosMs = null;
          _lastPlayingPosTrackKey = _key(_activeTrack!);
          _knownDurMs = (_activeTrack!.durationSec * 1000).round();
          _finalized = false;
          _lastManualSeekAt = null;
          _suppressCrossfadeForCurrentTrack = false;
          _resetPreparedCrossfade();
          unawaited(applyEffectiveEqForTrack(_activeTrack, deckIdx: _activeDeck));
          eqVersion.value++;
          unawaited(_applyDeckGain(_activeDeck, _activeTrack, fadeFactor: _xfadeInFactor));
          unawaited(_ensureLoudnessHint(_activeTrack!));
          _schedulePrewarm(i);
          _prefetchActiveAlbum(_activeTrack);
          if (prevIdx != null) {
            _logDiag('source_switch #${windowStart + i} ${_safeTrackKey(tracks[i])}${wasManual ? " (skip)" : ""}');
          }
          _scheduleSavePlayback();
        }
        var sleepStopped = false;
        if (prevIdx != null && i != prevIdx && sleepAfterTracks != null) {
          sleepAfterTracks = sleepAfterTracks! - 1;
          if (sleepAfterTracks! <= 0) {
            sleepAfterTracks = null;
            sleepStopped = true;
            pause();
          }
        }
        if (prevIdx != null && i != prevIdx && !sleepStopped) {
          _lastTrackTransitionAt = DateTime.now();
          if (_userWantsPlaying && room == null) {
            _scheduleAutoAdvanceResumeCheck(_gen, i);
          }
        }
        final r = room;
        if (r != null && prevIdx != null && i == prevIdx + 1 && !r.applying && !wasManual) {
          r.advanced(windowStart + prevIdx);
        }
        if (prevIdx != null && i > prevIdx && _userQueuedCount > 0) {
          _userQueuedCount = math.max(0, _userQueuedCount - (i - prevIdx));
        }
        _lastIndex = i;
        _lastNonNullIndex = i;
        _syncLoop();
        if (i < _items.length) {
          mediaItem.add(_items[i]);
        }
        _extend(i);
        for (var k = 1; k <= 2 && i + k < _items.length; k++) {
          final art = _items[i + k].artUri?.toString();
          prefetchArt(art);
          prefetchArt(art, size: 52);
        }
      });

      p.durationStream.listen((d) {
        if (deckIdx != _activeDeck || _restoredUnloaded) return;
        _durationCtrl.add(d);
        final i = p.currentIndex;
        if (d != null && d > Duration.zero && i != null && i < _items.length) {
          if (i == _activeIdx) _knownDurMs = d.inMilliseconds;
          _items[i] = _items[i].copyWith(duration: d);
          mediaItem.add(_items[i]);
        }
      });
    }
  }

  static const _chunk = 25;
  List<Track> _pending = [];
  int _gen = 0;
  int _userQueuedCount = 0;

  static String _key(Track t) => '${t.source}:${t.id}';

  static Map<String, dynamic> _trackJson(Track t) => {
        'source': t.source,
        'id': t.id,
        'title': t.title,
        'artist': t.artist,
        'artwork': t.artwork,
        'duration': t.durationSec,
      };

  static AudioSource _source(Track t) {
    var uri = Uri.parse(t.url);
    if (kIsWeb && uri.path.endsWith('/api/music/stream')) {
      final ticket = Api.instance.streamTicket ?? '';
      final qp = Map<String, String>.of(uri.queryParameters)..remove('token');
      if (ticket.isNotEmpty) qp['t'] = ticket;
      uri = uri.replace(queryParameters: qp);
    }
    return ProgressiveAudioSource(
      uri,
      tag: toItem(t),
      options: const ProgressiveAudioSourceOptions(
        androidExtractorOptions: AndroidExtractorOptions(
          constantBitrateSeekingEnabled: true,
          constantBitrateSeekingAlwaysEnabled: true,
        ),
      ),
    );
  }

  Future<List<Track>> Function()? _more;
  void Function(Track track, String outcome, double playedSec)? _onRadioOutcome;
  bool Function(Track candidate, Track skipped)? _shouldPruneOnSkip;
  bool _loadingMore = false;
  int _loadingMoreGen = -1;
  int _refillGen = 0;

  /// Notifies the active Track Radio session (if any) that the user liked [t].
  void notifyRadioTrackLiked(Track t) {
    _onRadioOutcome?.call(t, 'like', 0);
  }

  Future<List<Track>> _radio() {
    final last = tracks.last;
    return related(source: last.source, id: last.id);
  }

  // ───────────────────────── Persistent last-playback restore (deferred)

  String? _buildPlaybackSnapshotJson() {
    if (room != null || incognitoOn.value || tracks.isEmpty) return null;
    final fullQueue = queueFromWindow;
    if (fullQueue.isEmpty) return null;
    final idx = (_currentIdx ?? _activeIdx ?? 0).clamp(0, fullQueue.length - 1);
    final posMs = _currentPosition.inMilliseconds;
    return encodeLastPlaybackJson(
      queue: fullQueue,
      currentIndex: idx,
      positionMs: posMs,
      isWave: isWave,
      shuffle: shuffleOn.value,
      loopMode: _loopModeTag,
    );
  }

  void _scheduleSavePlayback() {
    if (room != null || incognitoOn.value || tracks.isEmpty) return;
    _savePlaybackDebounce?.cancel();
    _savePlaybackDebounce = Timer(const Duration(milliseconds: 250), () {
      _savePlaybackDebounce = null;
      unawaited(_writePlaybackState());
    });
  }

  Future<void> _writePlaybackState({bool force = false}) {
    _savePlaybackDebounce?.cancel();
    _savePlaybackDebounce = null;
    final encoded = _buildPlaybackSnapshotJson();
    if (encoded == null) return Future<void>.value();
    if (!force && encoded == _lastSavedPlaybackJson) return _saveChain;
    final epoch = _saveEpoch;
    _lastPeriodicSaveAt = DateTime.now();
    final op = _saveChain.then((_) async {
      if (epoch != _saveEpoch) return;
      try {
        await setSetting(key: lastPlaybackSettingKey, value: encoded);
        if (epoch == _saveEpoch) {
          _lastSavedPlaybackJson = encoded;
        }
      } catch (_) {}
    });
    _saveChain = op.catchError((_) {});
    return op;
  }

  Future<void> flushPlaybackState() => _writePlaybackState(force: false);

  Future<void> clearLastPlayback() {
    _savePlaybackDebounce?.cancel();
    _savePlaybackDebounce = null;
    _saveEpoch++;
    _lastSavedPlaybackJson = null;
    _lastPeriodicSaveAt = null;
    _gen++;
    _userWantsPlaying = false;
    _cancelAutoAdvanceWatchdog();
    _cancelNetworkRecovery();
    _cancelFetchMoreRetry();
    _cancelPrewarm(keepTrack: null, notifyProxy: true);
    _prewarmedKey = null;
    _prefetchedKeys.clear();
    _loadingGen = -1;
    _cancelPendingErrorRecovery();
    _errorCoordinator.resetForUserAction();
    _trimmingPrefix = false;
    _apSourceCount = 0;
    _autoPlayMap.clear();
    _opaqueTrackMap.clear();
    _trackEqSaveDebounce?.cancel();
    _trackEqSaveDebounce = null;
    _trackEqOverrides.clear();
    _trackSourceOverrides.clear();
    _resolvedOverrideTracks.clear();
    _sourceOverridesLoaded = false;
    _sourceOverridesLoading = null;
    _restoredUnloaded = false;
    _restoredIdx = null;
    _restoredPos = Duration.zero;
    _restoredDuration = null;
    _materializing = null;
    tracks = [];
    _pending = [];
    _items = [];
    windowStart = 0;
    _userQueuedCount = 0;
    _activeIdx = null;
    _activeTrack = null;
    _lastIndex = null;
    _lastNonNullIndex = null;
    _knownDurMs = 0;
    _lastPosMs = null;
    _lastPlayingPosMs = null;
    _lastPlayingPosTrackKey = null;
    _playedMs = 0;
    _finalized = true;
    _counted = null;
    isWave = false;
    _more = null;
    loopKey = null;
    _loopAll = false;
    shuffleOn.value = false;
    _unshuffledFull = null;
    _preShuffleUpcoming = null;
    queue.add(const []);
    mediaItem.add(null);
    _prefetchActiveAlbum(null);
    _indexCtrl.add(null);
    _posCtrl.add(Duration.zero);
    _durationCtrl.add(null);
    _playingCtrl.add(false);
    _loopModeCtrl.add(LoopMode.off);
    playbackState.add(playbackState.value.copyWith(
      controls: const [],
      processingState: AudioProcessingState.idle,
      playing: false,
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
      queueIndex: null,
    ));
    final epoch = _saveEpoch;
    final op = _saveChain.then((_) async {
      if (epoch != _saveEpoch) return;
      try {
        await setSetting(key: lastPlaybackSettingKey, value: '');
        await setSetting(key: trackEqOverridesSettingKey, value: '');
        await setSetting(key: trackSourceOverridesSettingKey, value: '');
      } catch (_) {}
    });
    _saveChain = op.catchError((_) {});
    return op;
  }

  Future<Track?> _rebuildSavedTrack(
    SavedPlaybackTrack st,
    Map<String, Track> localById,
  ) async {
    if (st.source == 'local') {
      final found = localById[st.id];
      if (found == null) return null;
      if (found.durationSec <= 0 && st.durationSec > 0) {
        return Track(
          source: found.source,
          id: found.id,
          title: found.title,
          artist: found.artist,
          artwork: found.artwork,
          durationSec: st.durationSec,
          url: found.url,
        );
      }
      return found;
    }
    if (st.source == 'youtube' ||
        st.source == 'soundcloud' ||
        st.source == 'bandcamp' ||
        st.source == 'spotify' ||
        st.source == 'external' ||
        (st.source == 'catalog' && isValidCatalogTrackId(st.id))) {
      try {
        final built = await trackFromLink(
          source: st.source,
          id: st.id,
          title: st.title,
          artist: st.artist,
          artwork: st.artwork,
        );
        if (st.durationSec > 0 && built.durationSec <= 0) {
          return Track(
            source: built.source,
            id: built.id,
            title: built.title,
            artist: built.artist,
            artwork: built.artwork,
            durationSec: st.durationSec,
            url: built.url,
          );
        }
        return built;
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  Future<void> restoreLastPlayback() async {
    if (tracks.isNotEmpty || _ap.playing || room != null) return;
    final startGen = _gen;
    final startSaveEpoch = _saveEpoch;
    String? raw;
    try {
      raw = await getSetting(key: lastPlaybackSettingKey);
    } catch (_) {
      return;
    }
    if (startGen != _gen || startSaveEpoch != _saveEpoch || tracks.isNotEmpty || _ap.playing || room != null) {
      return;
    }
    final saved = decodeLastPlaybackJson(raw);
    if (saved == null || saved.tracks.isEmpty) return;

    Map<String, Track> localById = const {};
    if (saved.tracks.any((t) => t.source == 'local')) {
      try {
        final localList = await importedTracks();
        localById = {for (final t in localList) t.id: t};
      } catch (_) {
        localById = const {};
      }
    }
    if (startGen != _gen || startSaveEpoch != _saveEpoch || tracks.isNotEmpty || _ap.playing || room != null) {
      return;
    }

    final resolved = await Future.wait<Track?>([
      for (final st in saved.tracks) _rebuildSavedTrack(st, localById),
    ]);
    if (startGen != _gen || startSaveEpoch != _saveEpoch || tracks.isNotEmpty || _ap.playing || room != null) {
      return;
    }

    var adjustedIdx = saved.index;
    var activeWasSkipped = false;
    final rebuilt = <Track>[];
    for (var i = 0; i < resolved.length; i++) {
      final t = resolved[i];
      if (t == null) {
        if (i < saved.index) {
          adjustedIdx--;
        } else if (i == saved.index) {
          activeWasSkipped = true;
        }
        continue;
      }
      rebuilt.add(t);
    }
    if (rebuilt.isEmpty) return;

    final resolvedRebuilt = await resolveTracksWithSourceOverrides(rebuilt);
    if (startGen != _gen || startSaveEpoch != _saveEpoch || tracks.isNotEmpty || _ap.playing || room != null) {
      return;
    }

    final idx = adjustedIdx.clamp(0, resolvedRebuilt.length - 1);
    final active = resolvedRebuilt[idx];
    final durMs = active.durationSec > 0 ? (active.durationSec * 1000).round() : 0;
    final pos = activeWasSkipped ? Duration.zero : clampRestoredPosition(saved.positionMs, durMs);
    final dur = durMs > 0 ? Duration(milliseconds: durMs) : null;

    _gen++;
    tracks = resolvedRebuilt;
    _pending = [];
    windowStart = 0;
    _userQueuedCount = 0;
    _items = tracks.map(toItem).toList();
    _activeIdx = idx;
    _activeTrack = active;
    _lastIndex = idx;
    _knownDurMs = durMs;
    _lastPosMs = pos.inMilliseconds;
    _playedMs = 0;
    _finalized = true;
    _counted = null;
    _manualSkip = false;
    _lastManualSeekAt = null;
    _suppressCrossfadeForCurrentTrack = false;
    isWave = saved.isWave;
    _more = saved.isWave ? smartWave : null;
    shuffleOn.value = saved.shuffle;
    _unshuffledFull = (saved.isWave || !saved.shuffle || rebuilt.length <= 1)
        ? null
        : List<Track>.of(rebuilt);
    _preShuffleUpcoming = null;

    final LoopMode restoredLoop;
    if (saved.loopMode == 'one') {
      _loopAll = false;
      loopKey = _key(active);
      restoredLoop = LoopMode.one;
    } else if (saved.loopMode == 'all') {
      _loopAll = true;
      loopKey = null;
      restoredLoop = LoopMode.all;
    } else {
      _loopAll = false;
      loopKey = null;
      restoredLoop = LoopMode.off;
    }

    _restoredUnloaded = true;
    _restoredIdx = idx;
    _restoredPos = pos;
    _restoredDuration = dur;
    _materializing = null;

    queue.add(List.of(_items));
    mediaItem.add(_items[idx]);
    _prefetchActiveAlbum(active);
    _indexCtrl.add(idx);
    _posCtrl.add(_restoredPos);
    _durationCtrl.add(_restoredDuration);
    _playingCtrl.add(false);
    _loopModeCtrl.add(restoredLoop);
    _emitRestoredPlaybackState();
    _logDiag('restored_queue len=${tracks.length} idx=$idx pos=${pos.inSeconds}s wave=${isWave ? 1 : 0}');
  }

  void _emitRestoredPlaybackState({
    AudioProcessingState processingState = AudioProcessingState.idle,
  }) {
    playbackState.add(playbackState.value.copyWith(
      controls: const [
        MediaControl.skipToPrevious,
        MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: processingState,
      playing: false,
      updatePosition: _restoredPos,
      bufferedPosition: Duration.zero,
      speed: _ap.speed,
      queueIndex: _restoredIdx,
    ));
  }

  void _selectRestoredTrack(int newIdx, {Duration pos = Duration.zero}) {
    if (!_restoredUnloaded || tracks.isEmpty) return;
    final clampedIdx = newIdx.clamp(0, tracks.length - 1);
    final track = tracks[clampedIdx];
    final durMs = track.durationSec > 0 ? (track.durationSec * 1000).round() : 0;
    final dur = durMs > 0 ? Duration(milliseconds: durMs) : null;
    final safePos = pos <= Duration.zero ? Duration.zero : clampManualSeekPosition(pos, dur);
    _restoredIdx = clampedIdx;
    _restoredPos = safePos;
    _restoredDuration = dur;
    _activeIdx = clampedIdx;
    _lastIndex = clampedIdx;
    _activeTrack = track;
    _knownDurMs = durMs;
    _lastPosMs = safePos.inMilliseconds;
    _playedMs = 0;
    _finalized = true;
    if (clampedIdx < _items.length) mediaItem.add(_items[clampedIdx]);
    _prefetchActiveAlbum(track);
    _indexCtrl.add(clampedIdx);
    _posCtrl.add(_restoredPos);
    _durationCtrl.add(_restoredDuration);
    _loopModeCtrl.add(_effectiveLoopMode);
    _emitRestoredPlaybackState();
    _scheduleSavePlayback();
  }

  void _seekRestored(Duration? position, {int? index}) {
    if (!_restoredUnloaded || tracks.isEmpty) return;
    final curIdx = (_restoredIdx ?? 0).clamp(0, tracks.length - 1);
    final targetIdx = (index ?? curIdx).clamp(0, tracks.length - 1);
    final indexChanged = targetIdx != curIdx;
    if (indexChanged && _materializing != null) {
      _gen++;
      _materializing = null;
    }
    final nextPos = position ?? (indexChanged ? Duration.zero : _restoredPos);
    _selectRestoredTrack(targetIdx, pos: nextPos);
    if (indexChanged) _extend(targetIdx);
  }

  void _stepRestored(int delta) {
    if (!_restoredUnloaded || tracks.isEmpty) return;
    final cur = (_restoredIdx ?? 0).clamp(0, tracks.length - 1);
    if (delta > 0 && cur + 1 >= tracks.length && _shouldLoopShuffledBase) {
      _extend(cur);
    }
    int? nextIdx;
    if (delta > 0) {
      if (cur + 1 < tracks.length) {
        nextIdx = cur + 1;
      } else if (_effectiveLoopMode == LoopMode.all && tracks.length > 1) {
        nextIdx = 0;
      }
    } else if (delta < 0) {
      if (cur > 0) {
        nextIdx = cur - 1;
      } else if (_effectiveLoopMode == LoopMode.all && tracks.length > 1) {
        nextIdx = tracks.length - 1;
      }
    }
    if (nextIdx != null) {
      if (_materializing != null) {
        _gen++;
        _materializing = null;
      }
      room?.local('jump', index: windowStart + nextIdx);
      _selectRestoredTrack(nextIdx, pos: Duration.zero);
      _extend(nextIdx);
    }
  }

  void _pauseRestored() {
    if (_materializing != null) {
      _gen++;
      _materializing = null;
      _emitRestoredPlaybackState(processingState: AudioProcessingState.idle);
    }
    _playingCtrl.add(false);
    _scheduleSavePlayback();
  }

  void _revertRestoredAfterError({
    required int idx,
    required Duration pos,
    required Duration? dur,
  }) {
    final safeIdx = idx.clamp(0, tracks.length - 1);
    _userWantsPlaying = false;
    _restoredUnloaded = true;
    _restoredIdx = safeIdx;
    _restoredPos = pos;
    _restoredDuration = dur;
    _activeIdx = safeIdx;
    _lastIndex = safeIdx;
    _activeTrack = tracks[safeIdx];
    _lastPosMs = pos.inMilliseconds;
    _finalized = true;
    _playingCtrl.add(false);
    _posCtrl.add(_restoredPos);
    _durationCtrl.add(_restoredDuration);
    _indexCtrl.add(_restoredIdx);
    _loopModeCtrl.add(_effectiveLoopMode);
    _emitRestoredPlaybackState(processingState: AudioProcessingState.idle);
  }

  Future<bool> _loadRestoredIntoDeck({
    required int gen,
    required int idx,
    required Duration pos,
    required Duration? dur,
  }) async {
    final list = List<Track>.of(tracks);
    if (list.isEmpty) return false;
    _emitRestoredPlaybackState(processingState: AudioProcessingState.loading);
    try {
      if (kIsWeb) await Api.instance.ensureStreamTicket();
      if (gen != _gen || !_restoredUnloaded || tracks.isEmpty) {
        if (_restoredUnloaded && tracks.isNotEmpty) {
          _emitRestoredPlaybackState(processingState: AudioProcessingState.idle);
        }
        return false;
      }
      final safeIdx = idx.clamp(0, list.length - 1);
      unawaited(_registerTracksMeta(list));
      _loadingGen = gen;
      try {
        await _ap.setAudioSources(
          _buildDeckSources(list, activeIdx: safeIdx),
          initialIndex: safeIdx,
          initialPosition: pos,
        );
      } finally {
        if (_loadingGen == gen) _loadingGen = -1;
      }
      if (gen != _gen || !_restoredUnloaded || tracks.isEmpty) {
        if (_restoredUnloaded && tracks.isNotEmpty) {
          _emitRestoredPlaybackState(processingState: AudioProcessingState.idle);
        }
        return false;
      }

      _restoredUnloaded = false;
      _restoredIdx = null;
      _restoredPos = Duration.zero;
      _restoredDuration = null;

      final active = safeIdx < tracks.length ? tracks[safeIdx] : null;
      _activeIdx = safeIdx;
      _lastIndex = safeIdx;
      _lastNonNullIndex = safeIdx;
      _activeTrack = active;
      _lastPosMs = pos.inMilliseconds;
      _lastPlayingPosMs = pos.inMilliseconds;
      _lastPlayingPosTrackKey = active != null ? _key(active) : null;
      _playedMs = 0;
      _counted = null;
      _finalized = false;
      final realDur = _ap.duration;
      if (realDur != null && realDur > Duration.zero) {
        _knownDurMs = realDur.inMilliseconds;
        if (safeIdx < _items.length) {
          _items[safeIdx] = _items[safeIdx].copyWith(duration: realDur);
          mediaItem.add(_items[safeIdx]);
        }
      } else if (active != null && active.durationSec > 0) {
        _knownDurMs = (active.durationSec * 1000).round();
      }
      unawaited(applyEffectiveEqForTrack(active, deckIdx: _activeDeck));
      eqVersion.value++;
      if (active != null) {
        await _applyDeckGain(_activeDeck, active, fadeFactor: 1.0);
        unawaited(_ensureLoudnessHint(active));
      }
      await _syncLoop();
      if (gen != _gen || tracks.isEmpty) return false;
      _emitDeckSnapshot();
      _schedulePrewarm(safeIdx);
      _prefetchActiveAlbum(active);
      _extend(safeIdx);
      _scheduleSavePlayback();
      return true;
    } catch (e) {
      _logDiag('restore_materialize_err: $e');
      if (gen == _gen && tracks.isNotEmpty) {
        _revertRestoredAfterError(idx: idx, pos: pos, dur: dur);
      }
      return false;
    }
  }

  Future<void> _materializeRestored({required bool autoPlay}) async {
    if (autoPlay) _userWantsPlaying = true;
    final inflight = _materializing;
    if (inflight != null) {
      await inflight;
      if (autoPlay && !_restoredUnloaded && !_ap.playing && tracks.isNotEmpty) {
        await _startDeckPlay(_ap);
      }
      return;
    }
    if (!_restoredUnloaded || tracks.isEmpty) {
      if (autoPlay) await _startDeckPlay(_ap);
      return;
    }
    final gen = _gen;
    final idx = (_restoredIdx ?? 0).clamp(0, tracks.length - 1);
    final pos = _restoredPos;
    final dur = _restoredDuration;
    final op = _loadRestoredIntoDeck(gen: gen, idx: idx, pos: pos, dur: dur);
    _materializing = op;
    var ok = false;
    try {
      ok = await op;
    } finally {
      if (identical(_materializing, op)) _materializing = null;
    }
    if (!ok || !autoPlay || gen != _gen || _restoredUnloaded || tracks.isEmpty) {
      return;
    }
    await _startDeckPlay(_ap, onError: (Object e) {
      _logDiag('restore_play_err: $e');
      if (gen == _gen && tracks.isNotEmpty) {
        _revertRestoredAfterError(idx: idx, pos: pos, dur: dur);
      }
    });
  }

  /// Starts an isolated Track Radio queue from [seed].
  ///
  /// When [seed] is already the active track in a local playback session,
  /// replaces only the upcoming queue seamlessly without restarting playback.
  Future<void> startRadioQueue(
    Track seed, {
    required Future<List<Track>> Function() more,
    void Function(Track track, String outcome, double playedSec)? onOutcome,
    bool Function(Track candidate, Track skipped)? shouldPruneOnSkip,
    bool seamless = true,
  }) async {
    final cur = current;
    final st = _ap.processingState;
    final alreadyPlayingSeed =
        seamless &&
        room == null &&
        !_restoredUnloaded &&
        _loadingGen == -1 &&
        tracks.isNotEmpty &&
        cur != null &&
        _key(cur) == _key(seed) &&
        (st == ProcessingState.ready || st == ProcessingState.buffering);

    if (alreadyPlayingSeed) {
      final safeIdx = (_currentIdx ?? _activeIdx ?? 0).clamp(0, tracks.length - 1);
      final gen = _gen;
      _refillGen++;
      _cancelCrossfade();
      _resetPreparedCrossfade();
      _cancelFetchMoreRetry();
      isWave = false;
      _loopAll = false;
      loopKey = null;
      shuffleOn.value = false;
      _unshuffledFull = null;
      _preShuffleUpcoming = null;
      _userQueuedCount = 0;
      _pending.clear();
      _more = more;
      _onRadioOutcome = onOutcome;
      _shouldPruneOnSkip = shouldPruneOnSkip;

      for (var idx = tracks.length - 1; idx > safeIdx; idx--) {
        if (gen != _gen || room != null || idx >= tracks.length) return;
        tracks.removeAt(idx);
        if (idx < _items.length) _items.removeAt(idx);
        try {
          await _ap.removeAudioSourceAt(idx);
        } catch (_) {}
      }
      if (gen != _gen || room != null) return;
      queue.add(List.of(_items));
      unawaited(_syncLoop());
      _scheduleSavePlayback();
      if (!_ap.playing) {
        _userWantsPlaying = true;
        await _startDeckPlay(_ap);
      }
      _extend(safeIdx);
      return;
    }

    await playList(
      [seed],
      0,
      more: more,
      wave: false,
      shuffle: false,
      onRadioOutcome: onOutcome,
      shouldPruneOnSkip: shouldPruneOnSkip,
    );
  }

  Future<void> playList(
    List<Track> list,
    int index, {
    Future<List<Track>> Function()? more,
    bool remote = false,
    bool wave = false,
    bool? shuffle,
    bool applySourceOverrides = true,
    bool autoPlay = true,
    Duration? initialPosition,
    void Function(Track track, String outcome, double playedSec)? onRadioOutcome,
    bool Function(Track candidate, Track skipped)? shouldPruneOnSkip,
  }) async {
    final playGen = ++_gen;
    _refillGen++;
    _markTrackSwitch();
    _cancelPendingErrorRecovery();
    _cancelNetworkRecovery();
    _errorCoordinator.resetForUserAction();
    var effectiveList = list;
    if (applySourceOverrides && !remote && effectiveList.isNotEmpty) {
      effectiveList = await resolveTracksWithSourceOverrides(effectiveList);
      if (playGen != _gen) return;
    }

    _cancelCrossfade();
    _resetPreparedCrossfade();
    _cancelFetchMoreRetry();
    _cancelStallRecoveryWatchdog(resetAttempts: true);
    final incomingTrack = effectiveList.isNotEmpty
        ? effectiveList[index.clamp(0, effectiveList.length - 1)]
        : null;
    _cancelPrewarm(keepTrack: incomingTrack, notifyProxy: true);
    _restoredUnloaded = false;
    _restoredIdx = null;
    _restoredPos = Duration.zero;
    _restoredDuration = null;
    _materializing = null;
    _finalizePlay(endedNaturally: false);
    _manualSkip = false;
    _lastManualSeekAt = null;
    _suppressCrossfadeForCurrentTrack = false;
    isWave = wave;
    _lastIndex = null;
    _lastNonNullIndex = null;
    _activeIdx = null;
    _activeTrack = null;
    _playedMs = 0;
    _lastPosMs = null;
    _lastPlayingPosMs = null;
    _lastPlayingPosTrackKey = null;
    _knownDurMs = 0;
    _finalized = false;
    _more = more ?? (wave ? smartWave : null);
    _onRadioOutcome = onRadioOutcome;
    _shouldPruneOnSkip = shouldPruneOnSkip;
    if (_more != null && effectiveList.length == 1 && _loopAll) {
      _loopAll = false;
    }
    _userQueuedCount = 0;
    loopKey = null;
    _preShuffleUpcoming = null;
    _unshuffledFull =
        (wave || remote || effectiveList.isEmpty) ? null : List<Track>.of(effectiveList);

    var working = effectiveList;
    var playIdx = effectiveList.isEmpty ? 0 : index.clamp(0, effectiveList.length - 1);
    if (wave || remote || room != null) {
      shuffleOn.value = false;
    } else {
      if (shuffle != null) shuffleOn.value = shuffle;
      if (shuffleOn.value && effectiveList.length > 1) {
        final rng = math.Random();
        if (shuffle == true && playIdx == 0) {
          working = List<Track>.of(effectiveList)..shuffle(rng);
          playIdx = 0;
        } else {
          final picked = effectiveList[playIdx];
          final rest = <Track>[
            for (var k = 0; k < effectiveList.length; k++)
              if (k != playIdx) effectiveList[k],
          ]..shuffle(rng);
          working = <Track>[picked, ...rest];
          playIdx = 0;
        }
      }
    }

    if (kIsWeb) await Api.instance.ensureStreamTicket();
    if (playGen != _gen) return;
    if (!remote) room?.localQueue(working, playIdx);
    final start = (playIdx - 5).clamp(0, working.length);
    final end = (playIdx + _chunk).clamp(0, working.length);
    final window = working.sublist(start, end);
    windowStart = start;
    _trimmingPrefix = false;
    _pending = working.sublist(end);
    tracks = List.of(window);
    _counted = null;
    _items = window.map(toItem).toList();
    queue.add(List.of(_items));
    final firstKey = (playIdx - start >= 0 && playIdx - start < window.length)
        ? _safeTrackKey(window[playIdx - start])
        : 'empty';
    _logDiag('queue_load len=${working.length} idx=$playIdx first=$firstKey wave=${wave ? 1 : 0}');
    unawaited(_registerTracksMeta(window));
    _userWantsPlaying = autoPlay;
    _loadingGen = playGen;
    try {
      await _ap.setAudioSources(
        _buildDeckSources(window, activeIdx: playIdx - start),
        initialIndex: playIdx - start,
        initialPosition: initialPosition,
      );
    } catch (e) {
      if (playGen != _gen || isBenignPlaybackError(e)) {
        _logDiag('set_sources_interrupted [$firstKey]: $e');
        return;
      }
      if (_loadingGen == playGen) _loadingGen = -1;
      _logDiag('set_sources_err [$firstKey]: $e');
      final initIdx = playIdx - start;
      if (initIdx >= 0 && initIdx < tracks.length) {
        _activeIdx = initIdx;
        _lastIndex = initIdx;
        _lastNonNullIndex = initIdx;
        _activeTrack = tracks[initIdx];
        _knownDurMs = (_activeTrack!.durationSec * 1000).round();
      }
      if (initIdx >= 0 && initIdx < _items.length) {
        mediaItem.add(_items[initIdx]);
      }
      _emitDeckSnapshot();
      await _handleSettledPlaybackError(
        deckIdx: _activeDeck,
        errGen: playGen,
        errIdx: initIdx,
        errKey: firstKey,
        err: e,
        errorIndex: initIdx,
        fromInitialLoad: true,
      );
      return;
    } finally {
      if (_loadingGen == playGen) _loadingGen = -1;
    }
    if (playGen != _gen) return;
    if (_activeTrack == null && playIdx - start < tracks.length) {
      _activeIdx = playIdx - start;
      _lastIndex = playIdx - start;
      _lastNonNullIndex = playIdx - start;
      _activeTrack = tracks[playIdx - start];
      _knownDurMs = (_activeTrack!.durationSec * 1000).round();
    }
    unawaited(applyEffectiveEqForTrack(_activeTrack, deckIdx: _activeDeck));
    eqVersion.value++;
    if (_activeTrack != null) {
      await _applyDeckGain(_activeDeck, _activeTrack, fadeFactor: 1.0);
      unawaited(_ensureLoudnessHint(_activeTrack!));
    }
    if (playIdx - start < _items.length) {
      mediaItem.add(_items[playIdx - start]);
    }
    _prefetchActiveAlbum(_activeTrack);
    await _syncLoop();
    _emitDeckSnapshot();
    _scheduleSavePlayback();
    // Never block indefinitely on `_ap.play()`: in just_audio its Future resolves only
    // when playback pauses or completes, which previously deadlocked Listen Together!
    _userWantsPlaying = autoPlay;
    _cancelAutoAdvanceWatchdog();
    if (autoPlay) {
      await _startDeckPlay(_ap);
    }
    _schedulePrewarm(playIdx - start);
    _extend(playIdx - start);
  }

  Future<void> toggleShuffle() async {
    if (room != null) {
      _messenger?.showSnackBar(SnackBar(content: Text(tr('В общей комнате порядок общий'))));
      return;
    }
    _resetPreparedCrossfade();
    final want = !shuffleOn.value;
    shuffleOn.value = want;
    if (tracks.isEmpty) return;

    final gen = ++_gen;
    _userQueuedCount = 0;
    final safeIdx = (_currentIdx ?? 0).clamp(0, tracks.length - 1);
    final cur = tracks[safeIdx];
    final rng = math.Random();

    List<Track> nextTracks;
    if (want) {
      if (_unshuffledFull != null && _unshuffledFull!.length > 1) {
        var skippedCur = false;
        nextTracks = <Track>[];
        for (final t in _unshuffledFull!) {
          if (!skippedCur && t.source == cur.source && t.id == cur.id) {
            skippedCur = true;
            continue;
          }
          nextTracks.add(t);
        }
        nextTracks.shuffle(rng);
      } else {
        final upcoming = <Track>[...tracks.sublist(safeIdx + 1), ..._pending];
        _preShuffleUpcoming ??= List<Track>.of(upcoming);
        nextTracks = List<Track>.of(upcoming)..shuffle(rng);
      }
    } else {
      if (_unshuffledFull != null && _unshuffledFull!.isNotEmpty) {
        final origIdx = _unshuffledFull!.indexWhere((t) => t.source == cur.source && t.id == cur.id);
        nextTracks = origIdx >= 0 && origIdx + 1 < _unshuffledFull!.length
            ? List<Track>.of(_unshuffledFull!.sublist(origIdx + 1))
            : const <Track>[];
      } else if (_preShuffleUpcoming != null) {
        final playedKeys = {
          for (var k = 0; k <= safeIdx; k++) '${tracks[k].source}:${tracks[k].id}',
        };
        nextTracks = _preShuffleUpcoming!
            .where((t) => !playedKeys.contains('${t.source}:${t.id}'))
            .toList();
        _preShuffleUpcoming = null;
      } else {
        nextTracks = <Track>[...tracks.sublist(safeIdx + 1), ..._pending];
      }
    }

    for (var idx = tracks.length - 1; idx > safeIdx; idx--) {
      if (gen != _gen || room != null || idx >= tracks.length) return;
      tracks.removeAt(idx);
      if (idx < _items.length) _items.removeAt(idx);
      if (!_restoredUnloaded && idx < _apSourceCount) {
        _apSourceCount = math.max(0, _apSourceCount - 1);
        try {
          await _ap.removeAudioSourceAt(idx);
        } catch (_) {}
      }
    }
    if (gen != _gen || room != null) return;

    final firstChunk = nextTracks.take(_chunk).toList();
    _pending = nextTracks.skip(_chunk).toList();
    tracks.addAll(firstChunk);
    _items.addAll(firstChunk.map(toItem));
    queue.add(List.of(_items));
    if (!_restoredUnloaded && firstChunk.isNotEmpty) {
      unawaited(_registerTracksMeta(firstChunk));
      if (_useAndroidSourceIsolation) {
        await _ensureAndroidDeckLoadedThrough(safeIdx, expectedGen: gen);
        await _syncLoop();
      } else {
        _apSourceCount = tracks.length;
        await _ap.addAudioSources(firstChunk.map(_source).toList()).catchError((_) {});
      }
    }
    _extend(safeIdx);
    _scheduleSavePlayback();
  }

  /// Trims already-played prefix entries when the active queue grows past 80 tracks
  /// (e.g. long `fadeSec == 0` wave/radio sessions) to bound RAM and Android
  /// MediaSession Binder IPC payloads while preserving 10 tracks of back-history.
  Future<void> _trimPlayedPrefix(int expectedGen) async {
    if (expectedGen != _gen ||
        _trimmingPrefix ||
        _restoredUnloaded ||
        room != null ||
        _loopAll ||
        _xfadeTimer != null ||
        _preparing ||
        _prepReady) {
      return;
    }
    final curIdx = _currentIdx;
    if (curIdx == null || curIdx <= 25 || tracks.length <= 80) return;
    final drop = curIdx - 10;
    if (drop <= 0 || drop >= tracks.length) return;
    _trimmingPrefix = true;
    try {
      tracks.removeRange(0, drop);
      if (_items.length >= drop) _items.removeRange(0, drop);
      windowStart += drop;
      if (_activeIdx != null) _activeIdx = math.max(0, _activeIdx! - drop);
      if (_lastIndex != null) _lastIndex = math.max(0, _lastIndex! - drop);
      if (_lastNonNullIndex != null) {
        _lastNonNullIndex = math.max(0, _lastNonNullIndex! - drop);
      }
      if (_counted != null) {
        _counted = _counted! >= drop ? _counted! - drop : null;
      }
      queue.add(List.of(_items));
      final apDrop = math.min(drop, _apSourceCount);
      if (apDrop > 0) {
        _apSourceCount = math.max(0, _apSourceCount - apDrop);
        await _ap.removeAudioSourceRange(0, apDrop);
      }
      if (expectedGen == _gen) {
        _indexCtrl.add(_ap.currentIndex);
        _scheduleSavePlayback();
      }
    } catch (e) {
      _logDiag('trim_prefix_err: $e');
    } finally {
      _trimmingPrefix = false;
    }
  }

  bool get _shouldLoopShuffledBase => shouldLoopShuffledBaseQueue(
        shuffleOn: shuffleOn.value,
        isWave: isWave,
        hasMoreCallback: _more != null,
        inRoom: room != null,
        baseLen: _unshuffledFull?.length ?? 0,
      );

  /// Appends pending tracks and triggers lookahead infinite wave / radio refill
  /// whenever remaining tracks drop <= 8.
  ///
  /// When queue shuffle is active on a multi-track playlist/favorites list,
  /// refills with a fresh shuffled round of [_unshuffledFull] instead of
  /// switching into radio recommendations at the end of the list.
  Future<void>? _extend(int i) {
    final gen = _gen;
    Future<void>? addFut;
    if (_shouldLoopShuffledBase) {
      var aheadNow = (tracks.length - 1 - i) + _pending.length;
      var safety = 0;
      while (aheadNow <= 8 && safety < 4) {
        final tailTrack = _pending.isNotEmpty
            ? _pending.last
            : (tracks.isNotEmpty ? tracks.last : null);
        final avoidKey = tailTrack != null ? _key(tailTrack) : null;
        final round = buildNextShuffledRound(
          _unshuffledFull!,
          avoidFirstKey: avoidKey,
        );
        if (round.isEmpty) break;
        _pending.addAll(round);
        aheadNow += round.length;
        safety++;
      }
    }
    final ahead = (tracks.length - 1 - i) + _pending.length;
    if (_pending.isNotEmpty && (tracks.length - 1 - i) <= 8) {
      final next = _pending.take(_chunk).toList();
      _pending = _pending.sublist(next.length);
      tracks.addAll(next);
      _items.addAll(next.map(toItem));
      queue.add(List.of(_items));
      if (gen != _gen) return null;
      if (!_restoredUnloaded) {
        unawaited(_registerTracksMeta(next));
        if (_useAndroidSourceIsolation) {
          addFut = _ensureAndroidDeckLoadedThrough(i, expectedGen: gen)
              .then((_) => _syncLoop());
        } else {
          _apSourceCount = tracks.length;
          addFut = _ap.addAudioSources(next.map(_source).toList()).catchError((Object e) {
            _logDiag('extend_sources_err: $e');
          });
        }
      }
      _scheduleSavePlayback();
    }
    if (!_restoredUnloaded &&
        !_trimmingPrefix &&
        room == null &&
        !_loopAll &&
        _xfadeTimer == null &&
        !_preparing &&
        !_prepReady &&
        i > 25 &&
        tracks.length > 80) {
      if (addFut != null) {
        unawaited(addFut.then((_) => _trimPlayedPrefix(gen)));
      } else {
        unawaited(_trimPlayedPrefix(gen));
      }
    }
    if (!_restoredUnloaded && !_loopAll && !_shouldLoopShuffledBase && ahead <= 8) {
      _fetchMore(i);
    }
    return addFut;
  }

  /// Endless lookahead refill: keeps >= 8 tracks queued ahead of current playback.
  Future<void> _fetchMore(int i) async {
    if (room != null ||
        (_loadingMore && _loadingMoreGen == _refillGen) ||
        tracks.isEmpty ||
        _restoredUnloaded) {
      return;
    }
    if (_loopAll || _shouldLoopShuffledBase) return;
    final curIdx = _currentIdx ?? i;
    final ahead = (tracks.length - 1 - curIdx) + _pending.length;
    if (ahead > 8) return;

    final gen = _gen;
    final refillGen = _refillGen;
    _loadingMore = true;
    _loadingMoreGen = refillGen;
    _lastFetchRetry = DateTime.now();
    final tailKey = _safeTrackKey(tracks.last);
    try {
      final rawFetched = await (_more ?? _radio)();
      if (gen != _gen || refillGen != _refillGen) return;
      final fetched = await resolveTracksWithSourceOverrides(rawFetched);
      if (gen != _gen || refillGen != _refillGen) return;

      final fullHave = <String>{
        for (final t in tracks) _key(t),
        for (final t in _pending) _key(t),
      };
      var fresh = fetched.where((t) => fullHave.add(_key(t))).toList();

      // In multi-hour wave sessions, fall back to deduplicating only the recent 120 tracks
      // + upcoming items, or fallback to related tracks so endless wave never runs dry.
      if (fresh.isEmpty && (isWave || _more != null)) {
        final recentStart = math.max(0, tracks.length - 120);
        final recentHave = <String>{
          for (final t in tracks.sublist(recentStart)) _key(t),
          for (final t in _pending) _key(t),
        };
        fresh = fetched.where((t) => recentHave.add(_key(t))).toList();
      }
      if (fresh.isEmpty && _more != null && isWave) {
        final rawRel = await _radio().catchError((_) => <Track>[]);
        if (gen != _gen) return;
        final rel = await resolveTracksWithSourceOverrides(rawRel);
        if (gen != _gen) return;
        final recentStart = math.max(0, tracks.length - 60);
        final recentHave = <String>{
          for (final t in tracks.sublist(recentStart)) _key(t),
          for (final t in _pending) _key(t),
        };
        fresh = rel.where((t) => recentHave.add(_key(t))).toList();
      }

      if (fresh.isEmpty) {
        _logDiag('fallback_empty after=$tailKey');
        _scheduleFetchMoreRetryIfStarved(gen);
        return;
      }
      _cancelFetchMoreRetry();
      _logDiag('fallback_loaded +${fresh.length} (${_more != null ? "wave" : "related"})');
      if (shuffleOn.value && fresh.length > 1) {
        fresh.shuffle(math.Random());
      }
      _pending.addAll(fresh);
      if ((tracks.length - 1 - (_currentIdx ?? curIdx)) <= 8) {
        final wasCompletedAtTail =
            !_restoredUnloaded &&
            _ap.processingState == ProcessingState.completed &&
            (_currentIdx ?? curIdx) >= tracks.length - 1;
        final resumeIdx = tracks.length;
        final addNow = _pending.take(_chunk).toList();
        _pending = _pending.sublist(addNow.length);
        tracks.addAll(addNow);
        _items.addAll(addNow.map(toItem));
        queue.add(List.of(_items));
        if (gen == _gen && addNow.isNotEmpty && !_restoredUnloaded) {
          unawaited(_registerTracksMeta(addNow));
          final Future<void> addFut;
          if (_useAndroidSourceIsolation) {
            addFut = _ensureAndroidDeckLoadedThrough(
              wasCompletedAtTail ? resumeIdx : (_currentIdx ?? curIdx),
              expectedGen: gen,
            );
          } else {
            _apSourceCount = tracks.length;
            addFut = _ap.addAudioSources(addNow.map(_source).toList()).catchError((Object e) {
              _logDiag('extend_sources_err: $e');
            });
          }
          if (wasCompletedAtTail && _userWantsPlaying && room == null) {
            _lastTrackTransitionAt = DateTime.now();
            unawaited(addFut.then((_) async {
              if (gen != _gen || !_userWantsPlaying || room != null || _restoredUnloaded) return;
              if (resumeIdx < tracks.length) {
                try {
                  await _ap.seek(Duration.zero, index: resumeIdx);
                  await _startDeckPlay(_ap);
                } catch (_) {}
              }
            }));
          }
          if (tracks.length > 80 && (_currentIdx ?? curIdx) > 25) {
            unawaited(addFut.then((_) => _trimPlayedPrefix(gen)));
          }
        }
      }
      _scheduleSavePlayback();
    } catch (e) {
      _logDiag('fallback_retry_err after=$tailKey: $e');
      _scheduleFetchMoreRetryIfStarved(gen);
    } finally {
      if (_loadingMoreGen == refillGen) _loadingMore = false;
    }
  }

  void _broadcast(PlaybackEvent e) {
    final rawState = _ap.processingState;
    if (rawState == ProcessingState.completed && !_finalized && _activeTrack != null) {
      final prevDurSec = _knownDurMs > 0 ? _knownDurMs / 1000.0 : _activeTrack!.durationSec;
      final minPlayed = prevDurSec > 0 ? (prevDurSec * 0.5).clamp(5.0, 30.0) : 15.0;
      _finalizePlay(endedNaturally: (_playedMs / 1000.0) >= minPlayed);
    }
    // Keep Android 12+ AudioService Foreground Service & PARTIAL_WAKE_LOCK alive
    // across transient mid-track error / stall / blackout recoveries (#1208):
    // never emit AudioProcessingState.idle or playing=false while recovery is in
    // progress or playback intent is active (except genuine end-of-queue completed).
    final recovering = _userWantsPlaying ||
        _isRetryingPlayback ||
        _errorSettleTimer != null ||
        _errorRetryTimer != null ||
        _networkRecoveryTimer != null ||
        (_loadingGen != -1 && _userWantsPlaying);
    final playing = _ap.playing ||
        (recovering && rawState != ProcessingState.completed);
    final mappedState = (recovering && rawState == ProcessingState.idle)
        ? AudioProcessingState.buffering
        : const {
            ProcessingState.idle: AudioProcessingState.idle,
            ProcessingState.loading: AudioProcessingState.loading,
            ProcessingState.buffering: AudioProcessingState.buffering,
            ProcessingState.ready: AudioProcessingState.ready,
            ProcessingState.completed: AudioProcessingState.completed,
          }[rawState]!;
    final reportedPos = (recovering &&
            rawState == ProcessingState.idle &&
            _ap.position == Duration.zero)
        ? _savedResumePosition()
        : _ap.position;
    playbackState.add(playbackState.value.copyWith(
      controls: [
        MediaControl.skipToPrevious,
        if (playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {MediaAction.seek, MediaAction.seekForward, MediaAction.seekBackward},
      androidCompactActionIndices: const [0, 1, 2],
      processingState: mappedState,
      playing: playing,
      updatePosition: reportedPos,
      bufferedPosition: _ap.bufferedPosition,
      speed: _ap.speed,
      queueIndex: e.currentIndex ?? (tracks.isNotEmpty ? _activeIdx : null),
    ));
  }

  @override
  Future<void> play() async {
    final resumePos = !_restoredUnloaded &&
            _ap.processingState == ProcessingState.idle &&
            tracks.isNotEmpty
        ? _savedResumePosition()
        : Duration.zero;
    _errorCoordinator.resetForUserAction();
    _cancelPendingErrorRecovery();
    _cancelNetworkRecovery();
    _userWantsPlaying = true;
    _cancelAutoAdvanceWatchdog();
    if (_restoredUnloaded) {
      room?.local('play', positionMs: _restoredPos.inMilliseconds);
      await _materializeRestored(autoPlay: true);
      return;
    }
    if (_ap.processingState == ProcessingState.idle && tracks.isNotEmpty) {
      final idx = (_currentIdx ?? _activeIdx ?? 0).clamp(0, tracks.length - 1);
      room?.local('play', positionMs: resumePos.inMilliseconds);
      await _reloadTrackFromIdle(
        expectedGen: _gen,
        targetIdx: idx,
        initialPosition: resumePos,
        resumePlayback: true,
      );
      return;
    }
    if (_ap.processingState == ProcessingState.completed && tracks.isNotEmpty) {
      final idx = (_currentIdx ?? _activeIdx ?? tracks.length - 1)
          .clamp(0, tracks.length - 1);
      if (idx >= tracks.length - 1 && !_loopAll && !_shouldLoopShuffledBase) {
        unawaited(_fetchMore(idx));
      }
    }
    room?.local('play', positionMs: _ap.position.inMilliseconds);
    await _startDeckPlay(_ap);
  }

  @override
  Future<void> pause() async {
    _userWantsPlaying = false;
    _cancelAutoAdvanceWatchdog();
    _cancelNetworkRecovery();
    _cancelPendingErrorRecovery();
    _cancelCrossfade();
    if (_restoredUnloaded) {
      room?.local('pause', positionMs: _restoredPos.inMilliseconds);
      _pauseRestored();
      return;
    }
    room?.local('pause', positionMs: _ap.position.inMilliseconds);
    await _ap.pause();
    _broadcast(_ap.playbackEvent);
    _scheduleSavePlayback();
  }

  final ValueNotifier<bool> fast = ValueNotifier(false);
  double _speedBeforeHold = 1;

  Future<void> holdFast(bool on) async {
    if (on == fast.value) return;
    fast.value = on;
    if (on) {
      _speedBeforeHold = _ap.speed;
      await player.setSpeed(2);
    } else {
      await player.setSpeed(_speedBeforeHold);
    }
  }

  @override
  Future<void> seek(Duration position) async {
    _cancelCrossfade();
    _resetPreparedCrossfade();
    if (_restoredUnloaded) {
      if (tracks.isEmpty) return;
      final dur = _restoredDuration;
      final safePos = position <= Duration.zero ? Duration.zero : clampManualSeekPosition(position, dur);
      _restoredPos = safePos;
      _lastPosMs = safePos.inMilliseconds;
      room?.local('seek', positionMs: safePos.inMilliseconds);
      _posCtrl.add(_restoredPos);
      _emitRestoredPlaybackState(
        processingState: _materializing != null ? AudioProcessingState.loading : AudioProcessingState.idle,
      );
      _scheduleSavePlayback();
      return;
    }
    final playerDur = _ap.duration;
    final itemDur = mediaItem.valueOrNull?.duration;
    final trackDur = (current != null && current!.durationSec > 0)
        ? Duration(milliseconds: (current!.durationSec * 1000).round())
        : null;
    final dur = (playerDur != null && playerDur > Duration.zero)
        ? playerDur
        : ((itemDur != null && itemDur > Duration.zero) ? itemDur : trackDur);
    final safePos = clampManualSeekPosition(position, dur);
    _lastManualSeekAt = safePos > Duration.zero ? DateTime.now() : null;
    if (dur != null &&
        fadeSec > 0 &&
        safePos > Duration.zero &&
        (dur - safePos).inMilliseconds <= (fadeSec + 2) * 1000) {
      _suppressCrossfadeForCurrentTrack = true;
    } else if (dur != null && (dur - safePos).inMilliseconds > (fadeSec + 4) * 1000) {
      _suppressCrossfadeForCurrentTrack = false;
    }
    _lastPosMs = safePos.inMilliseconds;
    _lastPlayingPosMs = safePos.inMilliseconds;
    _lastPlayingPosTrackKey = current != null ? _key(current!) : null;
    _savedErrorResumePos = Duration.zero;
    _savedErrorResumeTrackKey = null;
    room?.local('seek', positionMs: safePos.inMilliseconds);
    await _ap.seek(safePos);
    _scheduleSavePlayback();
  }

  @override
  Future<void> skipToNext() async {
    _cancelCrossfade();
    _markTrackSwitch();
    _cancelPendingErrorRecovery();
    _cancelNetworkRecovery();
    _errorCoordinator.resetForUserAction();
    if (_restoredUnloaded) {
      _stepRestored(1);
      return;
    }
    _manualSkip = true;
    final curIdx = _currentIdx ?? _activeIdx;
    if (!_hasNextTrack && _shouldLoopShuffledBase && curIdx != null) {
      final addFut = _extend(curIdx);
      if (addFut != null) await addFut;
    }
    if (_hasNextTrack) {
      room?.local('jump', index: globalIndex + 1);
    } else {
      _finalizePlay(endedNaturally: false);
      _manualSkip = false;
    }
    final wantResume = _userWantsPlaying;
    _lastTrackTransitionAt = DateTime.now();
    await _seekToNextSafe(
      expectedGen: _gen,
      resumePlayback: wantResume && room == null,
    );
  }

  @override
  Future<void> skipToPrevious() async {
    _cancelCrossfade();
    _markTrackSwitch();
    _cancelPendingErrorRecovery();
    _cancelNetworkRecovery();
    _errorCoordinator.resetForUserAction();
    if (_restoredUnloaded) {
      if (tracks.isEmpty) return;
      if (_restoredPos > const Duration(seconds: 3) || !player.hasPrevious) {
        room?.local('seek', positionMs: 0);
        _selectRestoredTrack((_restoredIdx ?? 0).clamp(0, tracks.length - 1), pos: Duration.zero);
      } else {
        _stepRestored(-1);
      }
      return;
    }
    final hasPrev = player.hasPrevious;
    final pos = _ap.processingState == ProcessingState.idle
        ? _savedResumePosition()
        : _ap.position;
    if (pos > const Duration(seconds: 3) || !hasPrev) {
      room?.local('seek', positionMs: 0);
      _lastPosMs = 0;
      _lastPlayingPosMs = 0;
      _savedErrorResumePos = Duration.zero;
      _savedErrorResumeTrackKey = null;
      if (_ap.processingState == ProcessingState.idle && tracks.isNotEmpty) {
        final idx = (_currentIdx ?? _activeIdx ?? 0).clamp(0, tracks.length - 1);
        await _reloadTrackFromIdle(
          expectedGen: _gen,
          targetIdx: idx,
          initialPosition: Duration.zero,
          resumePlayback: _userWantsPlaying && room == null,
        );
      } else {
        await _ap.seek(Duration.zero);
      }
      _scheduleSavePlayback();
    } else {
      _manualSkip = true;
      room?.local('jump', index: globalIndex - 1);
      _lastTrackTransitionAt = DateTime.now();
      await _seekToPreviousSafe(
        expectedGen: _gen,
        resumePlayback: _userWantsPlaying && room == null,
      );
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    _cancelCrossfade();
    _markTrackSwitch();
    _cancelPendingErrorRecovery();
    _cancelNetworkRecovery();
    _errorCoordinator.resetForUserAction();
    if (_restoredUnloaded) {
      if (tracks.isEmpty) return;
      final target = index.clamp(0, tracks.length - 1);
      if (_materializing != null) {
        _gen++;
        _materializing = null;
      }
      room?.local('jump', index: windowStart + target);
      _selectRestoredTrack(target, pos: Duration.zero);
      _extend(target);
      return;
    }
    if (tracks.isEmpty) return;
    final target = index.clamp(0, tracks.length - 1);
    _lastManualSeekAt = null;
    _lastPosMs = 0;
    _lastPlayingPosMs = 0;
    _lastPlayingPosTrackKey = _key(tracks[target]);
    _savedErrorResumePos = Duration.zero;
    _savedErrorResumeTrackKey = null;
    _cancelPrewarm(keepTrack: tracks[target], notifyProxy: true);
    if (target != (_currentIdx ?? _activeIdx)) _manualSkip = true;
    room?.local('jump', index: windowStart + target);
    if (_ap.processingState == ProcessingState.idle) {
      await _reloadTrackFromIdle(
        expectedGen: _gen,
        targetIdx: target,
        initialPosition: Duration.zero,
        resumePlayback: _userWantsPlaying && room == null,
      );
      return;
    }
    await _ensureAndroidDeckLoadedThrough(target, expectedGen: _gen);
    await _ap.seek(Duration.zero, index: target);
    _scheduleSavePlayback();
  }

  // ───────────────────────── Android Auto (MediaBrowserService)

  static const _rootId = AudioService.browsableRootId;
  static const _waveId = 'poly:wave';
  static const _favId = 'poly:fav';
  static const _playFavId = 'poly:play_fav';
  static const _playlistsId = 'poly:playlists';
  static const _recentId = 'poly:recent';

  final Map<String, (List<Track> list, int idx, bool shuffle)> _autoPlayMap = {};
  final Map<String, Track> _opaqueTrackMap = {};
  static const int _maxOpaqueTrackEntries = 500;

  void _rememberOpaqueTrack(Track t) {
    final oid = opaqueTrackMediaId(t);
    _opaqueTrackMap.remove(oid);
    _opaqueTrackMap[oid] = t;
    while (_opaqueTrackMap.length > _maxOpaqueTrackEntries) {
      _opaqueTrackMap.remove(_opaqueTrackMap.keys.first);
    }
  }

  MediaItem _autoTrackItem(String mediaId, Track t, List<Track> list, int idx) {
    _autoPlayMap[mediaId] = (list, idx, false);
    _rememberOpaqueTrack(t);
    return MediaItem(
      id: mediaId,
      title: t.title,
      artist: t.artist,
      artUri: _safeMediaArtUri(t.artwork, source: t.source),
      duration: t.durationSec > 0 ? Duration(milliseconds: (t.durationSec * 1000).round()) : null,
      playable: true,
      extras: _publicTrackExtras(t),
    );
  }

  @override
  Future<List<MediaItem>> getChildren(String parentMediaId, [Map<String, dynamic>? options]) async {
    if (!Api.instance.signedIn) return const [];
    try {
      if (parentMediaId == _rootId || parentMediaId == 'root') {
        return [
          MediaItem(
            id: _waveId,
            title: tr('Моя волна'),
            displaySubtitle: tr('Бесконечный поток под твой вкус'),
            playable: true,
          ),
          MediaItem(
            id: _favId,
            title: tr('Любимое'),
            playable: false,
          ),
          MediaItem(
            id: _playlistsId,
            title: tr('Плейлисты'),
            playable: false,
          ),
          MediaItem(
            id: _recentId,
            title: tr('Недавнее'),
            playable: false,
          ),
        ];
      }
      if (parentMediaId == _favId) {
        _autoPlayMap.removeWhere((k, _) => k.startsWith('poly:track:fav:'));
        final favs = await favorites().catchError((_) => <Track>[]);
        if (favs.isEmpty) return const [];
        return [
          MediaItem(
            id: _playFavId,
            title: tr('Перемешать любимое'),
            displaySubtitle: '${favs.length}',
            playable: true,
          ),
          for (var i = 0; i < favs.length; i++)
            _autoTrackItem('poly:track:fav:$i', favs[i], favs, i),
        ];
      }
      if (parentMediaId == _playlistsId) {
        final pls = await playlists().catchError((_) => <PlaylistInfo>[]);
        return [
          for (final p in pls)
            MediaItem(
              id: 'poly:pl:${p.id}',
              title: p.name,
              displaySubtitle: '${p.tracks.length}',
              artUri: p.tracks.isNotEmpty
                  ? _safeMediaArtUri(p.tracks.first.artwork, source: p.tracks.first.source)
                  : null,
              playable: false,
            ),
        ];
      }
      if (parentMediaId.startsWith('poly:pl:')) {
        final plId = parentMediaId.substring('poly:pl:'.length);
        _autoPlayMap.removeWhere((k, _) => k.startsWith('poly:track:pl:'));
        final pls = await playlists().catchError((_) => <PlaylistInfo>[]);
        final p = pls.where((x) => x.id == plId).firstOrNull;
        if (p == null || p.tracks.isEmpty) return const [];
        return [
          MediaItem(
            id: 'poly:play_pl:${p.id}',
            title: tr('Слушать'),
            displaySubtitle: p.name,
            playable: true,
          ),
          for (var i = 0; i < p.tracks.length; i++)
            _autoTrackItem('poly:track:pl:${p.id}:$i', p.tracks[i], p.tracks, i),
        ];
      }
      if (parentMediaId == _recentId) {
        _autoPlayMap.removeWhere((k, _) => k.startsWith('poly:track:recent:'));
        final hist = await listenHistory().catchError((_) => <(Track, DateTime)>[]);
        final tracksList = [for (final e in hist.take(50)) e.$1];
        return [
          for (var i = 0; i < tracksList.length; i++)
            _autoTrackItem('poly:track:recent:$i', tracksList[i], tracksList, i),
        ];
      }
    } catch (_) {}
    return const [];
  }

  @override
  Future<MediaItem?> getMediaItem(String mediaId) async {
    if (!Api.instance.signedIn) return null;
    final hit = _autoPlayMap[mediaId];
    if (hit != null && hit.$2 < hit.$1.length) {
      return _autoTrackItem(mediaId, hit.$1[hit.$2], hit.$1, hit.$2);
    }
    final opaque = _opaqueTrackMap[mediaId];
    if (opaque != null) return toItem(opaque);
    return null;
  }

  @override
  Future<void> playFromMediaId(String mediaId, [Map<String, dynamic>? extras]) async {
    if (!Api.instance.signedIn) return;
    if (mediaId == _waveId) {
      final list = await smartWave().catchError((_) => <Track>[]);
      if (list.isNotEmpty) {
        await playList(list, 0, more: smartWave, wave: true);
      }
      return;
    }
    if (mediaId == _playFavId) {
      final favs = await favorites().catchError((_) => <Track>[]);
      if (favs.isNotEmpty) {
        await playList(favs, 0, shuffle: true);
      }
      return;
    }
    if (mediaId.startsWith('poly:play_pl:')) {
      final plId = mediaId.substring('poly:play_pl:'.length);
      final pls = await playlists().catchError((_) => <PlaylistInfo>[]);
      final p = pls.where((x) => x.id == plId).firstOrNull;
      if (p != null && p.tracks.isNotEmpty) {
        await playList(p.tracks, 0, shuffle: false);
      }
      return;
    }
    final mapped = _autoPlayMap[mediaId];
    if (mapped != null && mapped.$1.isNotEmpty) {
      await playList(mapped.$1, mapped.$2, shuffle: mapped.$3);
      return;
    }
    if (mediaId.startsWith('poly:track:fav:')) {
      final idx = int.tryParse(mediaId.split(':').last) ?? 0;
      final favs = await favorites().catchError((_) => <Track>[]);
      if (favs.isNotEmpty) await playList(favs, idx.clamp(0, favs.length - 1));
    } else if (mediaId.startsWith('poly:track:pl:')) {
      final rest = mediaId.substring('poly:track:pl:'.length);
      final sep = rest.lastIndexOf(':');
      if (sep > 0) {
        final plId = rest.substring(0, sep);
        final idx = int.tryParse(rest.substring(sep + 1)) ?? 0;
        final pls = await playlists().catchError((_) => <PlaylistInfo>[]);
        final p = pls.where((x) => x.id == plId).firstOrNull;
        if (p != null && p.tracks.isNotEmpty) {
          await playList(p.tracks, idx.clamp(0, p.tracks.length - 1));
        }
      }
    } else if (mediaId.startsWith('poly:track:recent:')) {
      final idx = int.tryParse(mediaId.split(':').last) ?? 0;
      final hist = await listenHistory().catchError((_) => <(Track, DateTime)>[]);
      final list = [for (final e in hist) e.$1];
      if (list.isNotEmpty) await playList(list, idx.clamp(0, list.length - 1));
    } else if (mediaId.startsWith('poly:track:')) {
      // Resolve opaque track ID internally to the Track (and its internal proxy URL).
      final idxInQueue = tracks.indexWhere((t) => opaqueTrackMediaId(t) == mediaId);
      if (idxInQueue >= 0) {
        await skipToQueueItem(idxInQueue);
        return;
      }
      final cached = _opaqueTrackMap[mediaId];
      if (cached != null) {
        await playList([cached], 0);
        return;
      }
      final favs = await favorites().catchError((_) => <Track>[]);
      final favIdx = favs.indexWhere((t) => opaqueTrackMediaId(t) == mediaId);
      if (favIdx >= 0) {
        await playList(favs, favIdx);
        return;
      }
      final pls = await playlists().catchError((_) => <PlaylistInfo>[]);
      for (final p in pls) {
        final pIdx = p.tracks.indexWhere((t) => opaqueTrackMediaId(t) == mediaId);
        if (pIdx >= 0) {
          await playList(p.tracks, pIdx);
          return;
        }
      }
    }
  }

  @override
  Future<List<MediaItem>> search(String query, [Map<String, dynamic>? extras]) async {
    if (!Api.instance.signedIn) return const [];
    final q = query.trim();
    if (q.isEmpty) return getChildren(_waveId);
    try {
      _autoPlayMap.removeWhere((k, _) => k.startsWith('poly:search:'));
      final list = await coreSearch(q);
      return [
        for (var i = 0; i < list.length && i < 20; i++)
          _autoTrackItem('poly:search:$i', list[i], list, i),
      ];
    } catch (_) {
      return const [];
    }
  }

  static Future<List<Track>> coreSearch(String q) => core_api.search(query: q);

  @override
  Future<void> playFromSearch(String query, [Map<String, dynamic>? extras]) async {
    if (!Api.instance.signedIn) return;
    final q = query.trim();
    if (q.isEmpty) {
      await playFromMediaId(_waveId);
      return;
    }
    try {
      final list = await coreSearch(q);
      if (list.isNotEmpty) {
        await playList(list, 0);
      }
    } catch (_) {}
  }

  /// «Слушать по кругу»: the track to repeat after it finishes (null = off).
  String? loopKey;
  bool _loopAll = false;

  bool loopOn(Track t) => loopKey != null && loopKey == '${t.source}:${t.id}';

  Future<void> setLoopOne(Track t, {bool? on}) async {
    final key = '${t.source}:${t.id}';
    loopKey = on ?? loopKey != key ? key : null;
    if (loopKey != null) _loopAll = false;
    await _syncLoop();
    _scheduleSavePlayback();
  }

  Future<void> cycleRepeat() async {
    final cur = _effectiveLoopMode;
    final LoopMode nextMode;
    if (cur == LoopMode.off) {
      _loopAll = true;
      loopKey = null;
      nextMode = LoopMode.all;
    } else if (cur == LoopMode.all) {
      _loopAll = false;
      final track = current;
      loopKey = track != null ? _key(track) : '__one__';
      nextMode = LoopMode.one;
    } else {
      _loopAll = false;
      loopKey = null;
      nextMode = LoopMode.off;
    }
    if (!_restoredUnloaded) {
      await _ap.setLoopMode(_deckLoopModeFor(nextMode));
    }
    _loopModeCtrl.add(nextMode);
    _scheduleSavePlayback();
  }

  Future<void> _syncLoop() async {
    final i = _currentIdx;
    final t = i != null && i >= 0 && i < tracks.length ? tracks[i] : null;
    final LoopMode want;
    if (loopKey != null && (loopKey == '__one__' || (t != null && loopKey == '${t.source}:${t.id}'))) {
      want = LoopMode.one;
    } else if (_loopAll) {
      want = LoopMode.all;
    } else {
      want = LoopMode.off;
    }
    if (_restoredUnloaded) {
      _loopModeCtrl.add(want);
      return;
    }
    final deckWant = _deckLoopModeFor(want);
    if (_ap.loopMode != deckWant) {
      await _ap.setLoopMode(deckWant);
    }
    _loopModeCtrl.add(want);
  }

  Future<void> syncRemoteQueue(List<Track> q, int idx) async {
    if (q.isEmpty) return;
    _cancelCrossfade();
    _resetPreparedCrossfade();
    final targetIdx = idx.clamp(0, q.length - 1);
    final cur = current;
    final curPlayerIdx = _ap.currentIndex;
    if (_restoredUnloaded || cur == null || curPlayerIdx == null || _key(cur) != _key(q[targetIdx])) {
      await playList(q, targetIdx, remote: true);
      return;
    }

    final gen = ++_gen;
    _userQueuedCount = 0;
    final safeIdx = curPlayerIdx.clamp(0, tracks.length - 1);
    if (_apSourceCount > safeIdx + 1) {
      try {
        await _ap.removeAudioSourceRange(safeIdx + 1, _apSourceCount);
      } catch (_) {
        for (var k = _apSourceCount - 1; k > safeIdx; k--) {
          try {
            await _ap.removeAudioSourceAt(k);
          } catch (_) {}
        }
      }
      _apSourceCount = safeIdx + 1;
    }
    if (gen != _gen) return;

    final wantStart = (targetIdx - 5).clamp(0, targetIdx);
    final wantPrefix = q.sublist(wantStart, targetIdx);
    final curPrefix = tracks.sublist(0, safeIdx);
    final samePrefix = curPrefix.length == wantPrefix.length &&
        curPrefix.indexed.every((e) => _key(e.$2) == _key(wantPrefix[e.$1]));
    var newSafeIdx = safeIdx;
    if (!samePrefix) {
      _trimmingPrefix = true;
      try {
        if (safeIdx > 0) {
          try {
            await _ap.removeAudioSourceRange(0, safeIdx);
          } catch (_) {
            for (var k = safeIdx - 1; k >= 0; k--) {
              try {
                await _ap.removeAudioSourceAt(k);
              } catch (_) {}
            }
          }
          _apSourceCount = math.max(0, _apSourceCount - safeIdx);
        }
        if (gen != _gen) return;
        if (wantPrefix.isNotEmpty) {
          if (kIsWeb) await Api.instance.ensureStreamTicket();
          if (gen != _gen) return;
          unawaited(_registerTracksMeta(wantPrefix));
          await _ap.insertAudioSources(0, wantPrefix.map(_source).toList()).catchError((_) {});
          _apSourceCount += wantPrefix.length;
        }
        newSafeIdx = wantPrefix.length;
        windowStart = wantStart;
      } finally {
        _trimmingPrefix = false;
      }
    } else {
      windowStart = targetIdx - safeIdx;
    }

    final afterAll = q.sublist(targetIdx + 1);
    final firstChunk = afterAll.take(_chunk).toList();
    _pending = afterAll.skip(_chunk).toList();
    final keptPrefix = samePrefix ? curPrefix : wantPrefix;
    final curTrack = tracks[safeIdx];
    tracks = <Track>[...keptPrefix, curTrack, ...firstChunk];
    _activeIdx = newSafeIdx;
    _lastIndex = newSafeIdx;
    _lastNonNullIndex = newSafeIdx;
    if (_counted != null) _counted = newSafeIdx;
    _items = tracks.map(toItem).toList();
    queue.add(List.of(_items));
    if (firstChunk.isNotEmpty) {
      if (kIsWeb) await Api.instance.ensureStreamTicket();
      if (gen != _gen) return;
      unawaited(_registerTracksMeta(firstChunk));
      await _ap.addAudioSources(firstChunk.map(_source).toList()).catchError((_) {});
      _apSourceCount = tracks.length;
    }
  }

  Future<void> playNext(List<Track> add) async {
    if (add.isEmpty) return;
    final resolvedAdd = await resolveTracksWithSourceOverrides(add);
    _resetPreparedCrossfade();
    if (room != null) {
      final playable = [for (final t in resolvedAdd) if (t.source != 'local') _trackJson(t)];
      if (playable.isEmpty) {
        _messenger?.showSnackBar(SnackBar(content: Text(tr('Файлы с телефона недоступны в общей комнате'))));
        return;
      }
      await room!.send('add', {'tracks': playable, 'position': 'next'});
      return;
    }
    if (tracks.isEmpty) {
      await playList(resolvedAdd, 0, applySourceOverrides: false);
      return;
    }
    await _insertUpcomingLocal(resolvedAdd, next: true);
    final idx = _currentIdx;
    if (!_restoredUnloaded && idx != null) _schedulePrewarm(idx);
  }

  Future<void> addToQueue(List<Track> add, {bool afterNextInRoom = false}) async {
    if (add.isEmpty) return;
    final resolvedAdd = await resolveTracksWithSourceOverrides(add);
    _resetPreparedCrossfade();
    if (room != null) {
      final playable = [for (final t in resolvedAdd) if (t.source != 'local') _trackJson(t)];
      if (playable.isEmpty) {
        _messenger?.showSnackBar(SnackBar(content: Text(tr('Файлы с телефона недоступны в общей комнате'))));
        return;
      }
      await room!.send('add', {
        'tracks': playable,
        'position': afterNextInRoom ? 'after_next' : 'end',
      });
      return;
    }
    if (tracks.isEmpty) {
      await playList(resolvedAdd, 0, applySourceOverrides: false);
      return;
    }
    await _insertUpcomingLocal(resolvedAdd, next: false);
  }

  Future<void> _insertUpcomingLocal(List<Track> add, {required bool next}) async {
    final gen = ++_gen;
    if (kIsWeb && !_restoredUnloaded) await Api.instance.ensureStreamTicket();
    if (gen != _gen || room != null || tracks.isEmpty) return;

    final safeIdx = (_currentIdx ?? 0).clamp(0, tracks.length - 1);
    final loadedAfter = tracks.length - (safeIdx + 1);
    final totalAfter = loadedAfter + _pending.length;
    final offset = next ? 0 : _userQueuedCount.clamp(0, totalAfter);

    if (offset <= loadedAfter && loadedAfter + add.length <= _chunk * 2) {
      final insertAt = (safeIdx + 1 + offset).clamp(0, tracks.length);
      tracks.insertAll(insertAt, add);
      _items.insertAll(insertAt, add.map(toItem));
      _userQueuedCount += add.length;
      queue.add(List.of(_items));
      if (!_restoredUnloaded) {
        unawaited(_registerTracksMeta(add));
        if (_useAndroidSourceIsolation) {
          if (insertAt < _apSourceCount) {
            final dropFrom = insertAt;
            final dropEnd = _apSourceCount;
            _apSourceCount = dropFrom;
            await _ap.removeAudioSourceRange(dropFrom, dropEnd).catchError((_) {});
          }
          await _ensureAndroidDeckLoadedThrough(safeIdx, expectedGen: gen);
        } else {
          _apSourceCount = tracks.length;
          await _ap.insertAudioSources(insertAt, add.map(_source).toList()).catchError((_) {});
        }
      }
      _scheduleSavePlayback();
      return;
    }

    final upcoming = <Track>[...tracks.sublist(safeIdx + 1), ..._pending];
    upcoming.insertAll(offset.clamp(0, upcoming.length), add);
    _userQueuedCount += add.length;
    if (!_restoredUnloaded && _apSourceCount > safeIdx + 1) {
      final end = _apSourceCount;
      _apSourceCount = safeIdx + 1;
      try {
        await _ap.removeAudioSourceRange(safeIdx + 1, end);
      } catch (_) {
        for (var idx = end - 1; idx > safeIdx; idx--) {
          try {
            await _ap.removeAudioSourceAt(idx);
          } catch (_) {}
        }
      }
    }
    if (gen != _gen || room != null) return;
    final firstChunk = upcoming.take(_chunk).toList();
    _pending = upcoming.skip(_chunk).toList();
    tracks = <Track>[...tracks.sublist(0, safeIdx + 1), ...firstChunk];
    _items = tracks.map(toItem).toList();
    queue.add(List.of(_items));
    if (!_restoredUnloaded && firstChunk.isNotEmpty) {
      unawaited(_registerTracksMeta(firstChunk));
      if (_useAndroidSourceIsolation) {
        await _ensureAndroidDeckLoadedThrough(safeIdx, expectedGen: gen);
        await _syncLoop();
      } else {
        _apSourceCount = tracks.length;
        await _ap.addAudioSources(firstChunk.map(_source).toList()).catchError((_) {});
      }
    }
    _scheduleSavePlayback();
  }

  void removePendingWhere(bool Function(Track) test) {
    final before = _pending.length;
    _pending.removeWhere(test);
    if (_pending.length != before) _scheduleSavePlayback();
  }

  Future<void> removeUpcomingWhere(bool Function(Track) test) async {
    if (room != null) return;
    _resetPreparedCrossfade();
    final beforePending = _pending.length;
    _pending.removeWhere(test);
    var changed = _pending.length != beforePending;
    if (tracks.isEmpty) return;
    final gen = _gen;
    final safeIdx = (_currentIdx ?? 0).clamp(0, tracks.length - 1);
    for (var idx = tracks.length - 1; idx > safeIdx; idx--) {
      if (gen != _gen || room != null || idx >= tracks.length) return;
      if (test(tracks[idx])) {
        if (idx <= safeIdx + _userQueuedCount && _userQueuedCount > 0) {
          _userQueuedCount--;
        }
        tracks.removeAt(idx);
        if (idx < _items.length) _items.removeAt(idx);
        changed = true;
        if (!_restoredUnloaded && idx < _apSourceCount) {
          _apSourceCount = math.max(0, _apSourceCount - 1);
          try {
            await _ap.removeAudioSourceAt(idx);
          } catch (_) {}
        }
      }
    }
    if (changed && gen == _gen && room == null) {
      queue.add(List.of(_items));
      _scheduleSavePlayback();
    }
  }

  /// Replaces [original] with [replacement] in-place inside the active queue
  /// without resetting My Wave (`isWave`, `_more`, `shuffleOn`, pending queue).
  ///
  /// - If [original] is currently active, swaps its audio source in-place and
  ///   preserves playback position (when >= 3s and within [replacement]'s length).
  /// - If [original] is queued/pending elsewhere, swaps it without interrupting
  ///   current playback.
  /// - If [original] is not in the queue, plays [replacement] standalone.
  Future<TrackSourceReplaceResult> replaceTrackInQueue({
    required Track original,
    required Track replacement,
    bool keepPosition = true,
    bool autoPlayIfCurrent = true,
  }) async {
    final origKey = _key(original);
    final replKey = _key(replacement);
    final curIdx = (_currentIdx != null && tracks.isNotEmpty)
        ? _currentIdx!.clamp(0, tracks.length - 1)
        : null;

    if (origKey == replKey) {
      if (curIdx != null && _key(tracks[curIdx]) == origKey) {
        return TrackSourceReplaceResult.replacedCurrent;
      }
      if (tracks.any((t) => _key(t) == origKey) ||
          _pending.any((t) => _key(t) == origKey)) {
        return TrackSourceReplaceResult.replacedQueued;
      }
      await playList([replacement], 0, applySourceOverrides: false);
      return TrackSourceReplaceResult.playedStandalone;
    }

    final matchedIndices = <int>[
      for (var i = 0; i < tracks.length; i++)
        if (_key(tracks[i]) == origKey) i,
    ];
    final pendingReplaced =
        replaceMatchingTracksInList(_pending, original, replacement);
    if (_unshuffledFull != null) {
      replaceMatchingTracksInList(_unshuffledFull!, original, replacement);
    }
    if (_preShuffleUpcoming != null) {
      replaceMatchingTracksInList(_preShuffleUpcoming!, original, replacement);
    }

    if (matchedIndices.isEmpty && pendingReplaced == 0) {
      await playList([replacement], 0, applySourceOverrides: false);
      return TrackSourceReplaceResult.playedStandalone;
    }

    if (loopKey == origKey) {
      loopKey = replKey;
    }

    final isCurrent = curIdx != null && matchedIndices.contains(curIdx);
    if (isCurrent) {
      final wasPlaying = _restoredUnloaded ? false : _ap.playing;
      final prevPos = _currentPosition;
      final replDurMs = (replacement.durationSec * 1000).round();
      final targetPos = (keepPosition && prevPos >= const Duration(seconds: 3))
          ? clampRestoredPosition(prevPos.inMilliseconds, replDurMs)
          : Duration.zero;

      _cancelCrossfade();
      _resetPreparedCrossfade();
      _cancelPrewarm(keepTrack: replacement, notifyProxy: true);
      _suppressCrossfadeForCurrentTrack = false;

      for (final i in matchedIndices) {
        tracks[i] = replacement;
        if (i < _items.length) {
          _items[i] = toItem(replacement);
        }
      }
      _activeIdx = curIdx;
      _activeTrack = replacement;
      _lastIndex = curIdx;
      _lastNonNullIndex = curIdx;
      _lastPosMs = targetPos.inMilliseconds;
      _lastPlayingPosMs = targetPos.inMilliseconds;
      _lastPlayingPosTrackKey = replKey;
      _savedErrorResumePos = Duration.zero;
      _savedErrorResumeTrackKey = null;
      _knownDurMs = replDurMs;
      _counted = null;
      _finalized = false;

      if (_restoredUnloaded) {
        _selectRestoredTrack(curIdx, pos: targetPos);
        queue.add(List.of(_items));
        if (autoPlayIfCurrent) {
          await _materializeRestored(autoPlay: true);
        }
        return TrackSourceReplaceResult.replacedCurrent;
      }

      final gen = ++_gen;
      if (kIsWeb) {
        await Api.instance.ensureStreamTicket();
        if (gen != _gen) return TrackSourceReplaceResult.replacedCurrent;
      }
      queue.add(List.of(_items));
      if (curIdx < _items.length) {
        mediaItem.add(_items[curIdx]);
      }
      if (room != null && replacement.source != 'local') {
        room!.localQueue(tracks, curIdx);
      }
      _logDiag(
        'replace_source idx=$curIdx from=${_safeKeyString(origKey)} to=${_safeKeyString(replKey)} wave=${isWave ? 1 : 0}',
      );
      _markTrackSwitch();
      _cancelPendingErrorRecovery();
      _cancelNetworkRecovery();
      _errorCoordinator.resetForUserAction();
      // Ticket #59: register replacement metadata on local Rust proxy BEFORE
      // loading into `just_audio` so proxy fallback always has exact meta.
      await _registerTracksMeta([replacement]);
      if (gen != _gen) return TrackSourceReplaceResult.replacedCurrent;
      _loadingGen = gen;
      try {
        await _ap.setAudioSources(
          _buildDeckSources(tracks, activeIdx: curIdx),
          initialIndex: curIdx,
          initialPosition: targetPos,
        );
      } catch (e) {
        if (gen != _gen || isBenignPlaybackError(e)) {
          return TrackSourceReplaceResult.replacedCurrent;
        }
        if (_loadingGen == gen) _loadingGen = -1;
        _logDiag('replace_set_sources_err [${_safeKeyString(replKey)}]: $e');
        await _handleSettledPlaybackError(
          deckIdx: _activeDeck,
          errGen: gen,
          errIdx: curIdx,
          errKey: replKey,
          err: e,
          errorIndex: curIdx,
          fromInitialLoad: true,
        );
        return TrackSourceReplaceResult.replacedCurrent;
      } finally {
        if (_loadingGen == gen) _loadingGen = -1;
      }
      if (gen != _gen) return TrackSourceReplaceResult.replacedCurrent;

      unawaited(applyEffectiveEqForTrack(_activeTrack, deckIdx: _activeDeck));
      eqVersion.value++;
      await _applyDeckGain(_activeDeck, _activeTrack, fadeFactor: 1.0);
      unawaited(_ensureLoudnessHint(replacement));
      _prefetchActiveAlbum(_activeTrack);
      unawaited(_syncLoop());
      _emitDeckSnapshot();
      _scheduleSavePlayback();
      if (wasPlaying || autoPlayIfCurrent) {
        await _startDeckPlay(_ap);
      }
      _schedulePrewarm(curIdx);
      _extend(curIdx);
      return TrackSourceReplaceResult.replacedCurrent;
    }

    // Replaced in queue/pending without interrupting the active track.
    _resetPreparedCrossfade();
    for (final i in matchedIndices) {
      tracks[i] = replacement;
      if (i < _items.length) {
        _items[i] = toItem(replacement);
      }
    }
    if (!_restoredUnloaded && matchedIndices.isNotEmpty) {
      for (final i in matchedIndices) {
        if (i >= _apSourceCount) continue;
        try {
          await _ap.insertAudioSource(i + 1, _source(replacement));
          await _ap.removeAudioSourceAt(i);
        } catch (e) {
          _logDiag('replace_queued_err idx=$i: $e');
        }
      }
    }
    queue.add(List.of(_items));
    _scheduleSavePlayback();
    if (!_restoredUnloaded &&
        curIdx != null &&
        matchedIndices.contains(curIdx + 1)) {
      _schedulePrewarm(curIdx);
    }
    return TrackSourceReplaceResult.replacedQueued;
  }

  Future<void> rebuildWaveQueue(Future<List<Track>> Function() fetcher) async {
    if (room != null || !isWave || tracks.isEmpty) return;
    _resetPreparedCrossfade();
    final gen = _gen;
    try {
      final rawFresh = await fetcher();
      if (gen != _gen || room != null || !isWave || rawFresh.isEmpty || tracks.isEmpty) return;
      final fresh = await resolveTracksWithSourceOverrides(rawFresh);
      if (gen != _gen || room != null || !isWave || fresh.isEmpty || tracks.isEmpty) return;
      final safeIdx = (_currentIdx ?? 0).clamp(0, tracks.length - 1);
      final keepEnd = (safeIdx + 1 + _userQueuedCount).clamp(0, tracks.length);
      final keepTracks = tracks.sublist(0, keepEnd);
      final keepKeys = {for (final t in keepTracks) '${t.source}:${t.id}'};
      final nextTracks = fresh.where((t) => keepKeys.add('${t.source}:${t.id}')).toList();
      if (nextTracks.isEmpty) return;
      if (!_restoredUnloaded) {
        final removeEnd = math.min(tracks.length, _apSourceCount);
        for (var idx = removeEnd - 1; idx >= keepEnd; idx--) {
          if (gen != _gen || room != null || !isWave) return;
          _apSourceCount = math.max(0, _apSourceCount - 1);
          try {
            await _ap.removeAudioSourceAt(idx);
          } catch (_) {}
        }
      }
      if (gen != _gen || room != null || !isWave) return;
      final firstChunk = nextTracks.take(_chunk).toList();
      tracks = [...keepTracks, ...firstChunk];
      _pending = nextTracks.skip(_chunk).toList();
      _items = tracks.map(toItem).toList();
      queue.add(List.of(_items));
      if (!_restoredUnloaded && firstChunk.isNotEmpty) {
        unawaited(_registerTracksMeta(firstChunk));
        if (_useAndroidSourceIsolation) {
          await _ensureAndroidDeckLoadedThrough(safeIdx, expectedGen: gen);
        } else {
          _apSourceCount = tracks.length;
          await _ap.addAudioSources(firstChunk.map(_source).toList()).catchError((_) {});
        }
      }
      if (!_restoredUnloaded) _schedulePrewarm(safeIdx);
      _extend(safeIdx);
      _scheduleSavePlayback();
    } catch (_) {}
  }

  @override
  Future<void> stop() async {
    _userWantsPlaying = false;
    _cancelAutoAdvanceWatchdog();
    _cancelNetworkRecovery();
    _cancelCrossfade();
    _resetPreparedCrossfade();
    _cancelFetchMoreRetry();
    _cancelPrewarm(keepTrack: null, notifyProxy: true);
    _cancelPendingErrorRecovery();
    _loadingGen = -1;
    _apSourceCount = 0;
    _lastPlayingPosMs = null;
    _lastPlayingPosTrackKey = null;
    _errorCoordinator.resetForUserAction();
    _prefetchActiveAlbum(null);
    _stallTimer?.cancel();
    _stallTimer = null;
    _cancelStallRecoveryWatchdog(resetAttempts: true);
    _bufferingSince = null;
    _finalizePlay(endedNaturally: false);
    _manualSkip = false;
    _userQueuedCount = 0;
    if (_restoredUnloaded) {
      if (_materializing != null) {
        _gen++;
        _materializing = null;
      }
      _restoredPos = Duration.zero;
      _lastPosMs = 0;
      _posCtrl.add(Duration.zero);
      _playingCtrl.add(false);
      _emitRestoredPlaybackState(processingState: AudioProcessingState.idle);
      await super.stop();
      return;
    }
    await _ap.stop();
    _playingCtrl.add(false);
    _broadcast(_ap.playbackEvent);
    await super.stop();
  }
}
