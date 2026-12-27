// Dedicated, stateless-per-launch Track Radio engine.
//
// Why this exists separately from `smartWave` («Моя волна»):
// - `smartWave` is built around the user's global taste profile, recent listen
//   history, and session lock-in — which caused Track Radio #1's genre to bleed
//   into Track Radio #2 and pulled unrelated library genres into the queue.
// - `TrackRadioSession` is 100% isolated to the chosen seed track and blends:
//   1. YouTube Music's song-level radio graph (`RDAMVM<id>`),
//   2. Deezer's curated related-artist graph (including featured/collab artists
//      on the seed track for Spotify-like genre precision),
//   3. Lesser-known / hidden-gem related artists (stratified by fan count +
//      deeper cuts + 2nd-hop discovery on refills) so listeners regularly
//      discover underground tracks in the exact same genre,
//   4. Live in-session adaptation: fast skips prune that artist for the rest of
//      THIS radio, while likes/completions promote those tracks as priority
//      pivots — with zero bleed into the next radio,
//   5. Anti-drift anchor pivoting, strict variant/remix/noise filtering,
//      canonical deduplication, and artist-spacing diversity.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'audio.dart' show PolyAudioHandler;
import 'client_catalog_utils.dart';
import 'smart_wave.dart' show canonicalWaveSongKey, filterWaveTracks;
import 'src/rust/api/core.dart' show Track, related, searchIn;
import 'src/rust/api/library.dart' show getSetting, setSetting;

/// User-configurable Track Radio preferences (persisted in local engine settings).
///
/// `trackRadioDiscoveryMode`:
/// - `0`: Familiar & popular (~14% hidden gems)
/// - `1`: Balanced (default, ~37% hidden gems)
/// - `2`: Hidden gems / underground (~62% hidden gems, lower fan ceiling)
final ValueNotifier<int> trackRadioDiscoveryMode = ValueNotifier<int>(1);
final ValueNotifier<bool> trackRadioFilterVariants = ValueNotifier<bool>(true);
final ValueNotifier<bool> trackRadioLiveAdapt = ValueNotifier<bool>(true);
final ValueNotifier<bool> trackRadioSeamless = ValueNotifier<bool>(true);

const String _kDiscoveryModeKey = 'track_radio_discovery_v1';
const String _kFilterVariantsKey = 'track_radio_filter_variants_v1';
const String _kLiveAdaptKey = 'track_radio_live_adapt_v1';
const String _kSeamlessKey = 'track_radio_seamless_v1';

Future<void> initTrackRadioSettings() async {
  try {
    Future<String?> safeGet(String key) =>
        getSetting(key: key).catchError((_) => null);
    final vals = await Future.wait<String?>([
      safeGet(_kDiscoveryModeKey),
      safeGet(_kFilterVariantsKey),
      safeGet(_kLiveAdaptKey),
      safeGet(_kSeamlessKey),
    ]);
    final mode = int.tryParse(vals[0] ?? '') ?? 1;
    trackRadioDiscoveryMode.value = mode.clamp(0, 2);
    trackRadioFilterVariants.value = vals[1] != '0';
    trackRadioLiveAdapt.value = vals[2] != '0';
    trackRadioSeamless.value = vals[3] != '0';
  } catch (_) {}
}

Future<void> setTrackRadioDiscoveryMode(int mode) async {
  final clamped = mode.clamp(0, 2);
  trackRadioDiscoveryMode.value = clamped;
  try {
    await setSetting(key: _kDiscoveryModeKey, value: '$clamped');
  } catch (_) {}
}

Future<void> setTrackRadioFilterVariants(bool enabled) async {
  trackRadioFilterVariants.value = enabled;
  try {
    await setSetting(key: _kFilterVariantsKey, value: enabled ? '1' : '0');
  } catch (_) {}
}

Future<void> setTrackRadioLiveAdapt(bool enabled) async {
  trackRadioLiveAdapt.value = enabled;
  try {
    await setSetting(key: _kLiveAdaptKey, value: enabled ? '1' : '0');
  } catch (_) {}
}

Future<void> setTrackRadioSeamless(bool enabled) async {
  trackRadioSeamless.value = enabled;
  try {
    await setSetting(key: _kSeamlessKey, value: enabled ? '1' : '0');
  } catch (_) {}
}

typedef TrackRadioRelatedFn = Future<List<Track>> Function(
  String source,
  String id,
);
typedef TrackRadioSearchFn = Future<List<Track>> Function(
  String query,
  String source,
);
typedef TrackRadioFilterFn = Future<List<Track>> Function(List<Track> tracks);

/// Optional test hooks so unit tests run deterministically without live sockets.
@visibleForTesting
http.Client? debugTrackRadioHttp;

@visibleForTesting
TrackRadioRelatedFn? debugTrackRadioRelated;

@visibleForTesting
TrackRadioSearchFn? debugTrackRadioSearch;

@visibleForTesting
TrackRadioFilterFn? debugTrackRadioFilter;

@visibleForTesting
math.Random? debugTrackRadioRandom;

final http.Client _defaultTrackRadioHttp = http.Client();
http.Client get _radioHttp => debugTrackRadioHttp ?? _defaultTrackRadioHttp;

const Duration _kDeezerTimeout = Duration(milliseconds: 1800);
const Duration _kInitialDeezerBudget = Duration(milliseconds: 2200);
const Duration _kRefillDeezerBudget = Duration(milliseconds: 4000);
const Duration _kTrackResolveTimeout = Duration(milliseconds: 1800);
const Duration _kYtRelatedTimeout = Duration(milliseconds: 3500);
const int _kResolveConcurrency = 4;
const int _kTargetBatchSize = 20;

const Set<String> _kRadioHardNoiseTokens = {
  'karaoke',
  'караоке',
  'cover',
  'кавер',
  '8d',
  'tribute',
  'lullaby',
  'ringtone',
  'mashup',
  'megamix',
  'mixtape',
  'compilation',
  'instrumental',
  'минус',
  'минусовка',
  'bootleg',
  'бутлег',
  'nightcore',
  'daycore',
  'slowed',
  'spedup',
  'speedup',
  'reupload',
  'acapella',
  'chiptune',
  'nonstop',
  'snippet',
  'teaser',
  'trailer',
  'tiktok',
  'unreleased',
  'demo',
  'ost',
  'soundtrack',
};

const List<String> _kRadioNoisePhrases = [
  'dj set',
  'full album',
  '1 hour',
  '10 hours',
  'bass boosted',
  'type beat',
  'sped up',
  'speed up',
  'slowed + reverb',
  'slowed and reverb',
  'live set',
  'boiler room',
  'tiktok version',
  'tiktok edit',
  'club mix',
  'extended mix',
  'radio mix',
  'continuous mix',
  'workout mix',
  'study mix',
  'a cappella',
  'vocal only',
  'drums only',
  'guitar cover',
  'piano cover',
  'piano version',
  'orchestral version',
  'symphonic version',
  '8-bit',
  'lofi version',
  'lo-fi version',
  'phonk remix',
  'на русском',
  'русская версия',
  'перевод',
];

@visibleForTesting
class TrackRadioArtist {
  const TrackRadioArtist({
    required this.id,
    required this.name,
    required this.nbFan,
  });

  final int id;
  final String name;
  final int nbFan;
}

@visibleForTesting
class TrackRadioCatalogItem {
  const TrackRadioCatalogItem({
    required this.title,
    required this.artist,
    this.durationSec,
    this.isDiscovery = false,
  });

  final String title;
  final String artist;
  final double? durationSec;
  final bool isDiscovery;
}

/// Canonical primary-artist key for diversity and spacing rules.
@visibleForTesting
String trackRadioArtistKey(String rawArtist, {String? fallbackTitle}) {
  final cleaned = cleanArtistRaw(rawArtist);
  final entities = splitArtistEntities(cleaned);
  if (entities.isNotEmpty) {
    final k = normName(entities.first);
    if (k.isNotEmpty) return k;
  }
  if (fallbackTitle != null && fallbackTitle.trim().isNotEmpty) {
    final q = analyzeTrackQuery(fallbackTitle, rawArtist);
    if (q.artist.isNotEmpty) {
      final fe = splitArtistEntities(q.artist);
      if (fe.isNotEmpty) {
        final k = normName(fe.first);
        if (k.isNotEmpty) return k;
      }
      final k = normName(q.artist);
      if (k.isNotEmpty) return k;
    }
  }
  return normName(cleaned);
}

/// Extracts distinct primary + featured artist names from [seed] (e.g.
/// `"Daft Punk feat. Julian Casablancas"` or `"Song (feat. Artist B)"`).
@visibleForTesting
List<String> extractSeedArtistNames(Track seed, CleanedTrackQuery seedQ) {
  final out = <String>[];
  final seen = <String>{};

  void addEntities(String raw) {
    for (final e in splitArtistEntities(cleanArtistRaw(raw))) {
      final k = normName(e);
      if (k.isNotEmpty && seen.add(k)) {
        out.add(e);
      }
    }
  }

  if (seedQ.artist.isNotEmpty) addEntities(seedQ.artist);
  if (seed.artist.isNotEmpty) addEntities(seed.artist);

  // Also capture "(feat. X)" / "ft. X" embedded inside the track title.
  final featMatch = RegExp(
    r'(?:feat\.?|ft\.?|featuring)\s+([^\)\]\}\-–—]+)',
    caseSensitive: false,
    unicode: true,
  ).firstMatch(seed.title);
  if (featMatch != null) {
    final featRaw = (featMatch.group(1) ?? '').trim();
    if (featRaw.isNotEmpty) addEntities(featRaw);
  }
  return out;
}

/// Returns true when [cand] is clean, non-remix/non-noise (relative to [seed]),
/// not in [skippedArtists], and within a sensible duration range for Track Radio.
@visibleForTesting
bool isCleanRadioCandidate({
  required Track seed,
  required CleanedTrackQuery seedQ,
  required Track cand,
  Set<String> skippedArtists = const <String>{},
  bool filterVariants = true,
}) {
  if (cand.id.trim().isEmpty ||
      cand.title.trim().isEmpty ||
      cand.artist.trim().isEmpty) {
    return false;
  }
  if (cand.source == seed.source && cand.id == seed.id) return false;

  if (skippedArtists.isNotEmpty) {
    final ak = trackRadioArtistKey(cand.artist, fallbackTitle: cand.title);
    if (ak.isNotEmpty && skippedArtists.contains(ak)) return false;
  }

  // Duration hygiene: skip 30s previews/skits and long DJ mixes unless the seed
  // itself is unusually short or long.
  final seedDur = seed.durationSec;
  final minDur = (seedDur > 0 && seedDur < 75.0)
      ? math.max(30.0, seedDur * 0.5)
      : 50.0;
  final maxDur = seedDur > 600.0 ? seedDur * 1.5 : 600.0;
  if (cand.durationSec > 0 &&
      (cand.durationSec < minDur || cand.durationSec > maxDur)) {
    return false;
  }

  final seedToks = wordTokens('${seed.title} ${seed.artist}').toSet();
  final candTitleToks = wordTokens(cand.title);
  final candArtistToks = wordTokens(cand.artist);

  if (filterVariants) {
    // Speed/pitch edits (slowed/reverb, sped up, nightcore) unless seed has one.
    final candSpeed = detectSpeedInText('${cand.title} ${cand.artist}');
    if (seedQ.speed == CatalogSpeedHint.none &&
        candSpeed != CatalogSpeedHint.none) {
      return false;
    }

    // Structural variants (remix, vip, live, acoustic) unless seed asks for them.
    final candMods = extractStructuralModifiers(cand.title);
    for (final tag in const ['remix', 'vip', 'live', 'acoustic']) {
      if (!seedQ.structural.contains(tag) && candMods.contains(tag)) {
        return false;
      }
    }
    // Also catch "remix" / "rmx" / "flip" in uploader/artist name (common on SoundCloud).
    if (!seedQ.structural.contains('remix') &&
        !seedToks.contains('remix') &&
        !seedToks.contains('rmx') &&
        (candArtistToks.contains('remix') ||
            candArtistToks.contains('rmx') ||
            candTitleToks.contains('flip'))) {
      return false;
    }

    for (final tok in _kRadioHardNoiseTokens) {
      if (!seedToks.contains(tok) &&
          (candTitleToks.contains(tok) || candArtistToks.contains(tok))) {
        return false;
      }
    }

    final seedLow = foldYo('${seed.title} ${seed.artist}').toLowerCase();
    final candLow = foldYo('${cand.title} ${cand.artist}').toLowerCase();
    for (final phrase in _kRadioNoisePhrases) {
      if (!seedLow.contains(phrase) && candLow.contains(phrase)) {
        return false;
      }
    }
  } else {
    // Even when variants/remixes are allowed, still reject obvious non-song junk.
    const alwaysJunk = {
      'karaoke',
      'караоке',
      'ringtone',
      'lullaby',
      '1 hour',
      '10 hours',
      'full album',
    };
    final seedLow = foldYo('${seed.title} ${seed.artist}').toLowerCase();
    final candLow = foldYo('${cand.title} ${cand.artist}').toLowerCase();
    for (final junk in alwaysJunk) {
      if (!seedLow.contains(junk) && candLow.contains(junk)) {
        return false;
      }
    }
  }

  return true;
}

/// Splits related artists into:
/// - `peers`: close-similarity genre peers (Spotify-like anchor)
/// - `gems`: lesser-known / underground artists in the same genre (sorted by
///   lower fan counts, while excluding zero-fan spam profiles).
@visibleForTesting
({List<TrackRadioArtist> peers, List<TrackRadioArtist> gems})
    stratifyRelatedArtists(
  List<TrackRadioArtist> relatedArtists, {
  int? seedFans,
  required String seedArtistName,
  Set<String> excludeArtistKeys = const <String>{},
  Set<int> overlapArtistIds = const <int>{},
  int discoveryMode = 1,
  math.Random? random,
}) {
  final rng = random ?? math.Random();
  final mode = discoveryMode.clamp(0, 2);
  final excluded = <String>{
    ...excludeArtistKeys,
    if (trackRadioArtistKey(seedArtistName).isNotEmpty)
      trackRadioArtistKey(seedArtistName),
  };
  final seenIds = <int>{};
  final cleaned = <TrackRadioArtist>[];
  for (final a in relatedArtists) {
    if (a.id <= 0 || a.name.trim().isEmpty) continue;
    if (!seenIds.add(a.id)) continue;
    final ak = trackRadioArtistKey(a.name);
    if (ak.isNotEmpty && excluded.contains(ak)) continue;
    cleaned.add(a);
  }
  if (cleaned.isEmpty) {
    return (peers: const <TrackRadioArtist>[], gems: const <TrackRadioArtist>[]);
  }

  final fanCounts = [
    for (final a in cleaned)
      if (a.nbFan > 0) a.nbFan,
  ]..sort();

  final medianFan =
      fanCounts.isNotEmpty ? fanCounts[fanCounts.length ~/ 2] : 80000;
  final absCap = switch (mode) {
    0 => 180000,
    2 => 65000,
    _ => 120000,
  };
  final relFactor = switch (mode) {
    0 => 0.45,
    2 => 0.22,
    _ => 0.35,
  };
  final minClamp = mode == 2 ? 2500 : 5000;
  final maxClamp = switch (mode) {
    0 => 200000,
    2 => 80000,
    _ => 140000,
  };
  var gemCeiling = math.min(medianFan, absCap);
  if (seedFans != null && seedFans > 0) {
    final relativeCap = (seedFans * relFactor).round();
    gemCeiling = math.min(gemCeiling, math.max(relativeCap, minClamp));
  }
  gemCeiling = gemCeiling.clamp(minClamp, maxClamp);

  final peers = <TrackRadioArtist>[];
  final gems = <TrackRadioArtist>[];

  for (final a in cleaned) {
    if (a.nbFan >= 50 && a.nbFan <= gemCeiling) {
      gems.add(a);
    } else {
      peers.add(a);
    }
  }

  // If the whole related cohort is huge (e.g. mega pop stars) so very few
  // artists fell under the absolute ceiling, treat the lower-fan ~40% as gems.
  if (gems.length < 3 && cleaned.length >= 6) {
    final byFansAsc = List<TrackRadioArtist>.of(cleaned)
      ..sort((a, b) => a.nbFan.compareTo(b.nbFan));
    final targetGemCount = math.max(3, (cleaned.length * 0.4).round());
    final gemIds = <int>{for (final g in gems) g.id};
    for (final a in byFansAsc) {
      if (gems.length >= targetGemCount) break;
      if (a.nbFan > 0 && gemIds.add(a.id)) {
        gems.add(a);
      }
    }
    peers.removeWhere((p) => gemIds.contains(p.id));
  }

  // Keep gems ordered toward smaller genuine artists, with slight shuffling
  // within nearby tiers so repeated launches feel fresh.
  gems.sort((a, b) {
    final ao = overlapArtistIds.contains(a.id) ? 0 : 1;
    final bo = overlapArtistIds.contains(b.id) ? 0 : 1;
    if (ao != bo) return ao.compareTo(bo);
    return a.nbFan.compareTo(b.nbFan);
  });
  if (gems.length > 3) {
    final half = gems.length ~/ 2;
    final lower = gems.sublist(0, half)..shuffle(rng);
    final upper = gems.sublist(half)..shuffle(rng);
    gems
      ..clear()
      ..addAll(lower)
      ..addAll(upper);
  }

  // Prioritize artists related to BOTH featured seed artists (when applicable),
  // keep top 4 closest peers near the front, and shuffle the tail for variety.
  if (overlapArtistIds.isNotEmpty) {
    peers.sort((a, b) {
      final ao = overlapArtistIds.contains(a.id) ? 0 : 1;
      final bo = overlapArtistIds.contains(b.id) ? 0 : 1;
      return ao.compareTo(bo);
    });
  }
  if (peers.length > 5) {
    final tail = peers.sublist(4)..shuffle(rng);
    peers
      ..removeRange(4, peers.length)
      ..addAll(tail);
  }

  return (peers: peers, gems: gems);
}

/// Interleaves YouTube song-radio tracks, Deezer close-genre peers, and Deezer
/// hidden-gem tracks while enforcing strict session deduplication, per-artist
/// caps, skip-artist exclusions, and no consecutive same-artist tracks.
@visibleForTesting
List<Track> assembleRadioBatch({
  required Track seed,
  required List<Track> ytTracks,
  required List<Track> peerTracks,
  required List<Track> gemTracks,
  List<Track> fallbackTracks = const <Track>[],
  required Set<String> emittedIds,
  required Set<String> emittedSongKeys,
  required Map<String, int> artistEmittedTotal,
  Set<String> skippedArtists = const <String>{},
  Set<String> likedArtists = const <String>{},
  int discoveryMode = 1,
  int targetCount = _kTargetBatchSize,
  int maxSeedArtistPerBatch = 1,
  int maxSeedArtistPerSession = 2,
  int maxArtistPerBatch = 2,
  int maxArtistPerSession = 3,
}) {
  final seedArtistKey = trackRadioArtistKey(seed.artist, fallbackTitle: seed.title);
  final batchIds = <String>{};
  final batchSongKeys = <String>{};
  final batchArtistCount = <String, int>{};

  bool canTake(Track t) {
    final idKey = '${t.source}:${t.id}';
    if (emittedIds.contains(idKey) || batchIds.contains(idKey)) return false;
    final songKey = canonicalWaveSongKey(t.artist, t.title);
    if (songKey.isNotEmpty &&
        !songKey.endsWith('|') &&
        (emittedSongKeys.contains(songKey) || batchSongKeys.contains(songKey))) {
      return false;
    }
    final ak = trackRadioArtistKey(t.artist, fallbackTitle: t.title);
    if (ak.isNotEmpty) {
      if (skippedArtists.contains(ak)) return false;
      final isSeedArtist = seedArtistKey.isNotEmpty && ak == seedArtistKey;
      final inBatch = batchArtistCount[ak] ?? 0;
      final inSession = artistEmittedTotal[ak] ?? 0;
      if (isSeedArtist) {
        if (inBatch >= maxSeedArtistPerBatch) return false;
        if (inSession + inBatch >= maxSeedArtistPerSession) return false;
      } else {
        final sessionCap =
            likedArtists.contains(ak) ? maxArtistPerSession + 1 : maxArtistPerSession;
        if (inBatch >= maxArtistPerBatch) return false;
        if (inSession + inBatch >= sessionCap) return false;
      }
    }
    return true;
  }

  void markTaken(Track t) {
    batchIds.add('${t.source}:${t.id}');
    final songKey = canonicalWaveSongKey(t.artist, t.title);
    if (songKey.isNotEmpty && !songKey.endsWith('|')) {
      batchSongKeys.add(songKey);
    }
    final ak = trackRadioArtistKey(t.artist, fallbackTitle: t.title);
    if (ak.isNotEmpty) {
      batchArtistCount[ak] = (batchArtistCount[ak] ?? 0) + 1;
    }
  }

  var ytIdx = 0;
  var peerIdx = 0;
  var gemIdx = 0;
  var fbIdx = 0;

  Track? popFrom(List<Track> list, int Function() getIdx, void Function(int) setIdx) {
    var idx = getIdx();
    while (idx < list.length) {
      final cand = list[idx++];
      if (canTake(cand)) {
        setIdx(idx);
        markTaken(cand);
        return cand;
      }
    }
    setIdx(idx);
    return null;
  }

  // If a song already exists in ytTracks, filter SoundCloud duplicates of it
  // out of peer/gem/fallback buckets so the cleaner YouTube copy always wins.
  final ytSongKeys = <String>{
    for (final t in ytTracks)
      if (t.source == 'youtube') canonicalWaveSongKey(t.artist, t.title),
  }..removeWhere((k) => k.isEmpty || k.endsWith('|'));

  List<Track> dropScShadowed(List<Track> src) => [
        for (final t in src)
          if (t.source == 'youtube' ||
              !ytSongKeys.contains(canonicalWaveSongKey(t.artist, t.title)))
            t,
      ];

  final cleanPeers = dropScShadowed(peerTracks);
  final cleanGems = dropScShadowed(gemTracks);
  final cleanFallback = dropScShadowed(fallbackTracks);

  final picked = <Track>[];
  // 0=yt (exact track vibe), 1=peer (Spotify-like catalog peer), 2=gem (lesser-known discovery)
  final pattern = switch (discoveryMode.clamp(0, 2)) {
    0 => const [0, 1, 0, 1, 0, 2, 0], // Familiar & popular (~14% gems)
    2 => const [2, 0, 2, 2, 1, 0, 2, 2], // Hidden gems / underground (~62% gems)
    _ => const [0, 2, 1, 0, 2, 1, 0, 2], // Balanced (~37.5% gems)
  };
  var step = 0;
  var stalled = 0;

  while (picked.length < targetCount && stalled < pattern.length) {
    final slot = pattern[step % pattern.length];
    step++;
    Track? next;
    if (slot == 0) {
      next = popFrom(ytTracks, () => ytIdx, (v) => ytIdx = v);
    } else if (slot == 1) {
      next = popFrom(cleanPeers, () => peerIdx, (v) => peerIdx = v);
    } else {
      next = popFrom(cleanGems, () => gemIdx, (v) => gemIdx = v);
    }
    if (next != null) {
      picked.add(next);
      stalled = 0;
    } else {
      stalled++;
    }
  }

  // Drain any remaining unused tracks across buckets if we're still short.
  for (final bucket in [
    (ytTracks, () => ytIdx, (int v) => ytIdx = v),
    (cleanGems, () => gemIdx, (int v) => gemIdx = v),
    (cleanPeers, () => peerIdx, (int v) => peerIdx = v),
    (cleanFallback, () => fbIdx, (int v) => fbIdx = v),
  ]) {
    while (picked.length < targetCount) {
      final next = popFrom(bucket.$1, bucket.$2, bucket.$3);
      if (next == null) break;
      picked.add(next);
    }
  }

  // Spread tracks so no two adjacent tracks share the same primary artist, and
  // the very first track after the seed isn't by the seed artist when possible.
  final spaced = _spaceOutArtists(picked, initialPrevArtistKey: seedArtistKey);

  // Commit into session state.
  for (final t in spaced) {
    emittedIds.add('${t.source}:${t.id}');
    final songKey = canonicalWaveSongKey(t.artist, t.title);
    if (songKey.isNotEmpty && !songKey.endsWith('|')) {
      emittedSongKeys.add(songKey);
    }
    final ak = trackRadioArtistKey(t.artist, fallbackTitle: t.title);
    if (ak.isNotEmpty) {
      artistEmittedTotal[ak] = (artistEmittedTotal[ak] ?? 0) + 1;
    }
  }

  return spaced;
}

List<Track> _spaceOutArtists(
  List<Track> input, {
  required String initialPrevArtistKey,
}) {
  if (input.length <= 1) return input;
  final remaining = List<Track>.of(input);
  final out = <Track>[];
  var prevArtist = initialPrevArtistKey;

  while (remaining.isNotEmpty) {
    var pickIdx = -1;
    for (var i = 0; i < remaining.length; i++) {
      final ak = trackRadioArtistKey(
        remaining[i].artist,
        fallbackTitle: remaining[i].title,
      );
      if (ak.isEmpty || ak != prevArtist) {
        pickIdx = i;
        break;
      }
    }
    if (pickIdx < 0) pickIdx = 0;
    final chosen = remaining.removeAt(pickIdx);
    out.add(chosen);
    prevArtist = trackRadioArtistKey(
      chosen.artist,
      fallbackTitle: chosen.title,
    );
  }
  return out;
}

/// Isolated, self-contained Track Radio session anchored exclusively on [seed].
///
/// Create a fresh session per Track Radio click so previous genres/sessions
/// can never bleed into a new radio.
class TrackRadioSession {
  TrackRadioSession(
    this.seed, {
    math.Random? random,
    int? discoveryMode,
    bool? filterVariants,
    bool? liveAdapt,
  })  : _rng = random ?? debugTrackRadioRandom ?? math.Random(),
        _seedQ = analyzeTrackQuery(seed.title, seed.artist),
        _discoveryModeOverride = discoveryMode,
        _filterVariantsOverride = filterVariants,
        _liveAdaptOverride = liveAdapt {
    _seedArtistKey = trackRadioArtistKey(seed.artist, fallbackTitle: seed.title);
    _emittedIds.add('${seed.source}:${seed.id}');
    final sk = canonicalWaveSongKey(seed.artist, seed.title);
    if (sk.isNotEmpty && !sk.endsWith('|')) {
      _emittedSongKeys.add(sk);
    }
  }

  final Track seed;
  final math.Random _rng;
  final CleanedTrackQuery _seedQ;
  final int? _discoveryModeOverride;
  final bool? _filterVariantsOverride;
  final bool? _liveAdaptOverride;
  late final String _seedArtistKey;

  int get _effectiveDiscoveryMode =>
      (_discoveryModeOverride ?? trackRadioDiscoveryMode.value).clamp(0, 2);
  bool get _effectiveFilterVariants =>
      _filterVariantsOverride ?? trackRadioFilterVariants.value;
  bool get _effectiveLiveAdapt =>
      _liveAdaptOverride ?? trackRadioLiveAdapt.value;

  final Set<String> _emittedIds = <String>{};
  final Set<String> _emittedSongKeys = <String>{};
  final Map<String, int> _artistEmittedTotal = <String, int>{};

  // Live in-session feedback (isolated strictly to this TrackRadioSession)
  final Set<String> _skippedArtists = <String>{};
  final Set<String> _likedArtists = <String>{};
  final List<String> _boostedArtistNames = <String>[];
  final Set<String> _expandedBoostedArtistKeys = <String>{};

  // YouTube anchor, priority (liked/completed), 1st-hop anchor, & deeper pivots
  String? _ytAnchorId;
  final List<String> _priorityYtPivots = <String>[];
  final List<String> _anchorHopYtPivots = <String>[];
  final List<String> _deeperYtPivots = <String>[];
  final Map<String, String> _ytPivotArtistKey = <String, String>{};
  final Set<String> _usedYtPivots = <String>{};
  int _refillCount = 0;

  // SoundCloud fallback pivots (only used for SoundCloud-only underground tracks)
  final List<String> _scPivotQueue = <String>[];
  final Map<String, String> _scPivotArtistKey = <String, String>{};
  final Set<String> _usedScPivots = <String>{};

  // Deezer related-artist & hidden-gem discovery state
  bool _deezerInitAttempted = false;
  int? _deezerSeedFans;
  final List<TrackRadioArtist> _peerArtists = <TrackRadioArtist>[];
  final List<TrackRadioArtist> _gemArtists = <TrackRadioArtist>[];
  final List<TrackRadioCatalogItem> _deezerRadioQueue =
      <TrackRadioCatalogItem>[];
  final Set<int> _knownDeezerArtistIds = <int>{};
  final Set<int> _consumedDeezerArtistIds = <int>{};
  final Set<int> _expandedHop2ArtistIds = <int>{};
  int _deezerRadioCursor = 0;

  // Instant-start prefetch coordination
  Future<List<Track>>? _initialFuture;
  bool _initialDelivered = false;

  @visibleForTesting
  Set<String> get debugSkippedArtists => Set.unmodifiable(_skippedArtists);

  @visibleForTesting
  List<String> get debugPriorityYtPivots => List.unmodifiable(_priorityYtPivots);

  /// Records live listening feedback inside THIS Track Radio session only.
  ///
  /// - `'skip'` (< 18s, non-seed artist): avoids this artist for the rest of
  ///   the session and drops them from future pivots/Deezer pools.
  /// - `'complete'` / `'like'`: promotes the track to a priority pivot and
  ///   queues its artist for related-artist expansion on refill.
  void recordOutcome(Track track, String outcome, [double playedSec = 0]) {
    if (!_effectiveLiveAdapt) return;
    final ak = trackRadioArtistKey(track.artist, fallbackTitle: track.title);
    final isSeedTrack = track.source == seed.source && track.id == seed.id;
    final isSeedArtist =
        ak.isNotEmpty && _seedArtistKey.isNotEmpty && ak == _seedArtistKey;

    if (outcome == 'skip' && playedSec < 18.0 && !isSeedTrack && !isSeedArtist) {
      if (ak.isNotEmpty) {
        _skippedArtists.add(ak);
        _likedArtists.remove(ak);
        _priorityYtPivots.removeWhere((id) => _ytPivotArtistKey[id] == ak);
        _anchorHopYtPivots.removeWhere((id) => _ytPivotArtistKey[id] == ak);
        _deeperYtPivots.removeWhere((id) => _ytPivotArtistKey[id] == ak);
        _scPivotQueue.removeWhere((id) => _scPivotArtistKey[id] == ak);
        _peerArtists.removeWhere((a) => trackRadioArtistKey(a.name) == ak);
        _gemArtists.removeWhere((a) => trackRadioArtistKey(a.name) == ak);
      }
      if (track.id.isNotEmpty) {
        _priorityYtPivots.remove(track.id);
        _anchorHopYtPivots.remove(track.id);
        _deeperYtPivots.remove(track.id);
        _scPivotQueue.remove(track.id);
      }
      return;
    }

    if (outcome == 'like' || outcome == 'complete') {
      if (ak.isNotEmpty && !_skippedArtists.contains(ak)) {
        _likedArtists.add(ak);
        if (!isSeedArtist && _expandedBoostedArtistKeys.add(ak)) {
          final cleanName = cleanArtistRaw(track.artist);
          if (cleanName.isNotEmpty) {
            _boostedArtistNames.add(cleanName);
          }
        }
      }
      if (track.source == 'youtube' &&
          track.id.isNotEmpty &&
          !_usedYtPivots.contains(track.id)) {
        _anchorHopYtPivots.remove(track.id);
        _deeperYtPivots.remove(track.id);
        _priorityYtPivots.remove(track.id);
        if (ak.isNotEmpty) _ytPivotArtistKey[track.id] = ak;
        // Liked tracks go to the very front; completed tracks right behind them.
        if (outcome == 'like') {
          _priorityYtPivots.insert(0, track.id);
        } else {
          _priorityYtPivots.add(track.id);
        }
      }
    }
  }

  /// Predicate passed to `audio.startRadioQueue` to immediately prune any
  /// already-queued upcoming tracks by a quickly skipped artist.
  bool shouldPruneUpcomingOnSkip(Track candidate, Track skipped) {
    if (!_effectiveLiveAdapt) return false;
    if (skipped.source == seed.source && skipped.id == seed.id) return false;
    final skipAk =
        trackRadioArtistKey(skipped.artist, fallbackTitle: skipped.title);
    if (skipAk.isEmpty || skipAk == _seedArtistKey) return false;
    final candAk =
        trackRadioArtistKey(candidate.artist, fallbackTitle: candidate.title);
    return candAk.isNotEmpty && candAk == skipAk;
  }

  /// Kicks off initial radio generation in the background so playback of [seed]
  /// can start immediately without blocking the UI.
  void prefetchInitial() {
    _initialFuture ??= initialBatch().catchError((_) => const <Track>[]);
  }

  /// Callback suitable for `audio.startRadioQueue(seed, more: session.nextOrInitialBatch)`:
  /// returns the prefetched initial batch on the first call, then graph-walk
  /// refills on every subsequent call.
  Future<List<Track>> nextOrInitialBatch() {
    if (!_initialDelivered) {
      _initialDelivered = true;
      final f = _initialFuture ?? initialBatch();
      _initialFuture = null;
      return f;
    }
    return nextBatch();
  }

  Future<List<Track>> _callRelated(String source, String id) {
    final fn = debugTrackRadioRelated;
    if (fn != null) return fn(source, id);
    return related(source: source, id: id);
  }

  Future<List<Track>> _callSearch(String query, String source) {
    final fn = debugTrackRadioSearch;
    if (fn != null) return fn(query, source);
    return searchIn(query: query, source: source);
  }

  Future<List<Track>> _callFilter(List<Track> tracks) {
    final fn = debugTrackRadioFilter;
    if (fn != null) return fn(tracks);
    return filterWaveTracks(tracks);
  }

  /// Generates the initial radio batch for [seed].
  Future<List<Track>> initialBatch() async {
    final mode = _effectiveDiscoveryMode;
    final (initPeers, initGems, resPeers, resGems) = switch (mode) {
      0 => (3, 1, 3, 1),
      2 => (1, 4, 1, 4),
      _ => (2, 3, 2, 3),
    };
    final ytFuture = _fetchInitialYouTubeAnchorRadio();
    final deezerFuture = kIsWeb
        ? Future.value((peers: const <Track>[], gems: const <Track>[]))
        : _fetchDeezerSlice(
            peerArtistsCount: initPeers,
            gemArtistsCount: initGems,
            radioTracksCount: mode == 2 ? 1 : 2,
            maxResolvePeers: resPeers,
            maxResolveGems: resGems,
            budget: _kInitialDeezerBudget,
            allowHop2: false,
          );

    final ytRaw = await ytFuture;
    final dz = await deezerFuture;

    final ytClean = await _sanitize(ytRaw);
    final peerClean = await _sanitize(dz.peers);
    final gemClean = await _sanitize(dz.gems);

    var fallbackClean = const <Track>[];
    final combinedCount = ytClean.length + peerClean.length + gemClean.length;
    if (combinedCount < 6 && seed.source != 'youtube' && seed.id.isNotEmpty) {
      // Underground SoundCloud/Bandcamp track not found on YouTube/Deezer:
      // fall back to native provider related tracks, still strictly cleaned.
      try {
        final rawFb = await _callRelated(seed.source, seed.id)
            .timeout(_kYtRelatedTimeout);
        fallbackClean = await _sanitize(rawFb);
      } catch (_) {}
    }

    final batch = assembleRadioBatch(
      seed: seed,
      ytTracks: ytClean,
      peerTracks: peerClean,
      gemTracks: gemClean,
      fallbackTracks: fallbackClean,
      emittedIds: _emittedIds,
      emittedSongKeys: _emittedSongKeys,
      artistEmittedTotal: _artistEmittedTotal,
      skippedArtists: _skippedArtists,
      likedArtists: _likedArtists,
      discoveryMode: mode,
      targetCount: _kTargetBatchSize,
      maxSeedArtistPerBatch: 1,
      maxSeedArtistPerSession: 2,
      maxArtistPerBatch: 1,
      maxArtistPerSession: 3,
    );

    _recordPivots(batch, isAnchorHop: true);
    return batch;
  }

  /// Generates the next refill batch using live-feedback priority pivots,
  /// anti-drift anchor alternation, and unexplored Deezer peers/hidden gems
  /// (including 2nd-hop underground artists).
  Future<List<Track>> nextBatch() async {
    _refillCount++;
    final mode = _effectiveDiscoveryMode;
    final (refPeers, refGems, resPeers, resGems) = switch (mode) {
      0 => (4, 2, 4, 2),
      2 => (1, 5, 1, 7),
      _ => (2, 4, 3, 5),
    };
    final ytFuture = _fetchNextYouTubePivotRadio();
    final deezerFuture = kIsWeb
        ? Future.value((peers: const <Track>[], gems: const <Track>[]))
        : _fetchDeezerSlice(
            peerArtistsCount: refPeers,
            gemArtistsCount: refGems,
            radioTracksCount: mode == 2 ? 1 : 2,
            maxResolvePeers: resPeers,
            maxResolveGems: resGems,
            budget: _kRefillDeezerBudget,
            allowHop2: true,
          );

    final ytRaw = await ytFuture;
    final dz = await deezerFuture;

    final ytClean = await _sanitize(ytRaw);
    final peerClean = await _sanitize(dz.peers);
    final gemClean = await _sanitize(dz.gems);

    var fallbackClean = const <Track>[];
    if (ytClean.length + peerClean.length + gemClean.length < 5) {
      final scPivot = _popNextScPivot();
      if (scPivot != null) {
        try {
          final rawFb = await _callRelated('soundcloud', scPivot)
              .timeout(_kYtRelatedTimeout);
          fallbackClean = await _sanitize(rawFb);
        } catch (_) {}
      }
    }

    final batch = assembleRadioBatch(
      seed: seed,
      ytTracks: ytClean,
      peerTracks: peerClean,
      gemTracks: gemClean,
      fallbackTracks: fallbackClean,
      emittedIds: _emittedIds,
      emittedSongKeys: _emittedSongKeys,
      artistEmittedTotal: _artistEmittedTotal,
      skippedArtists: _skippedArtists,
      likedArtists: _likedArtists,
      discoveryMode: mode,
      targetCount: _kTargetBatchSize,
      maxSeedArtistPerBatch: 1,
      maxSeedArtistPerSession: 2,
      maxArtistPerBatch: 2,
      maxArtistPerSession: 3,
    );

    _recordPivots(batch, isAnchorHop: false);
    return batch;
  }

  Future<List<Track>> _sanitize(List<Track> raw) async {
    if (raw.isEmpty) return const <Track>[];
    final filterVar = _effectiveFilterVariants;
    final cleaned = <Track>[
      for (final t in raw)
        if (isCleanRadioCandidate(
          seed: seed,
          seedQ: _seedQ,
          cand: t,
          skippedArtists: _skippedArtists,
          filterVariants: filterVar,
        ))
          t,
    ];
    if (cleaned.isEmpty) return const <Track>[];
    try {
      return await _callFilter(cleaned);
    } catch (_) {
      return cleaned;
    }
  }

  void _recordPivots(List<Track> emitted, {required bool isAnchorHop}) {
    final nonSeedYt = <String>[];
    final sameSeedYt = <String>[];
    final targetYtQueue = isAnchorHop ? _anchorHopYtPivots : _deeperYtPivots;

    for (final t in emitted) {
      final ak = trackRadioArtistKey(t.artist, fallbackTitle: t.title);
      if (ak.isNotEmpty && _skippedArtists.contains(ak)) continue;

      if (t.source == 'youtube' && t.id.isNotEmpty) {
        if (!_usedYtPivots.contains(t.id) &&
            !_priorityYtPivots.contains(t.id) &&
            !_anchorHopYtPivots.contains(t.id) &&
            !_deeperYtPivots.contains(t.id)) {
          if (ak.isNotEmpty) _ytPivotArtistKey[t.id] = ak;
          if (ak.isNotEmpty && ak == _seedArtistKey) {
            sameSeedYt.add(t.id);
          } else {
            nonSeedYt.add(t.id);
          }
        }
      } else if (t.source == 'soundcloud' && t.id.isNotEmpty) {
        if (!_usedScPivots.contains(t.id) && !_scPivotQueue.contains(t.id)) {
          if (ak.isNotEmpty) _scPivotArtistKey[t.id] = ak;
          _scPivotQueue.add(t.id);
        }
      }
    }
    targetYtQueue
      ..addAll(nonSeedYt)
      ..addAll(sameSeedYt);
  }

  String? _popFromQueue(List<String> q) {
    while (q.isNotEmpty) {
      final id = q.removeAt(0);
      final ak = _ytPivotArtistKey[id];
      if (ak != null && _skippedArtists.contains(ak)) continue;
      if (_usedYtPivots.add(id)) return id;
    }
    return null;
  }

  String? _popNextYtPivot() {
    // 1. Always honor liked / fully-listened tracks from this session first!
    final prio = _popFromQueue(_priorityYtPivots);
    if (prio != null) return prio;

    // 2. Anti-drift anchor alternation: on even refills (or whenever deeper
    //    pivots aren't ready), pivot from a 1st-hop anchor track close to the
    //    original seed so late batches never drift out of genre.
    if (_refillCount.isOdd || _deeperYtPivots.isEmpty) {
      return _popFromQueue(_anchorHopYtPivots) ?? _popFromQueue(_deeperYtPivots);
    }
    return _popFromQueue(_deeperYtPivots) ?? _popFromQueue(_anchorHopYtPivots);
  }

  String? _popNextScPivot() {
    while (_scPivotQueue.isNotEmpty) {
      final id = _scPivotQueue.removeAt(0);
      final ak = _scPivotArtistKey[id];
      if (ak != null && _skippedArtists.contains(ak)) continue;
      if (_usedScPivots.add(id)) return id;
    }
    if (seed.source == 'soundcloud' &&
        seed.id.isNotEmpty &&
        _usedScPivots.add(seed.id)) {
      return seed.id;
    }
    return null;
  }

  // ───────────────────────── YouTube Music Radio

  Future<List<Track>> _fetchInitialYouTubeAnchorRadio() async {
    String? ytId;
    if (seed.source == 'youtube' && seed.id.isNotEmpty) {
      ytId = seed.id;
    } else {
      final matched = await _resolveCatalogItemToPlayable(
        TrackRadioCatalogItem(
          title: _seedQ.track.isNotEmpty ? _seedQ.track : seed.title,
          artist: _seedQ.artist.isNotEmpty ? _seedQ.artist : seed.artist,
          durationSec: seed.durationSec > 0 ? seed.durationSec : null,
        ),
        allowSeedVariants: true,
      );
      if (matched != null && matched.source == 'youtube') {
        ytId = matched.id;
        _emittedIds.add('${matched.source}:${matched.id}');
      }
    }
    if (ytId == null || ytId.isEmpty) return const <Track>[];
    _ytAnchorId = ytId;
    _usedYtPivots.add(ytId);
    try {
      return await _callRelated('youtube', ytId).timeout(_kYtRelatedTimeout);
    } catch (_) {
      return const <Track>[];
    }
  }

  Future<List<Track>> _fetchNextYouTubePivotRadio() async {
    final pivot = _popNextYtPivot() ?? _ytAnchorId;
    if (pivot == null || pivot.isEmpty) return const <Track>[];
    try {
      return await _callRelated('youtube', pivot).timeout(_kYtRelatedTimeout);
    } catch (_) {
      return const <Track>[];
    }
  }

  // ───────────────────────── Deezer Related-Artist & Hidden-Gem Discovery

  Future<Map<String, dynamic>?> _deezerGetJson(Uri uri) async {
    try {
      final resp = await _radioHttp
          .get(uri, headers: const {'User-Agent': kCatalogDesktopUa})
          .timeout(_kDeezerTimeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _ensureDeezerDiscovery() async {
    if (_deezerInitAttempted) return;
    _deezerInitAttempted = true;

    final seedArtists = extractSeedArtistNames(seed, _seedQ);
    final primaryIdFuture = _resolveDeezerSeedArtistId();
    // When the seed is a collaboration/featuring, also resolve the 2nd artist
    // in parallel so both artists shape the radio's genre & hidden gems.
    final secondaryIdFuture = seedArtists.length >= 2
        ? _resolveDeezerArtistByName(seedArtists[1])
        : Future<int?>.value(null);

    final primaryId = await primaryIdFuture;
    final secondaryId = await secondaryIdFuture;

    final seedArtistIds = <int>[
      ?primaryId,
      if (secondaryId != null && secondaryId != primaryId) secondaryId,
    ];
    if (seedArtistIds.isEmpty) return;
    _knownDeezerArtistIds.addAll(seedArtistIds);

    final primaryTarget = seedArtistIds.first;
    final secondaryTarget = seedArtistIds.length >= 2 ? seedArtistIds[1] : null;

    final results = await Future.wait<dynamic>([
      _fetchDeezerArtistFans(primaryTarget),
      _fetchDeezerRelatedArtists(primaryTarget, limit: 30),
      _fetchDeezerArtistRadio(primaryTarget, limit: 25),
      if (secondaryTarget != null)
        _fetchDeezerRelatedArtists(secondaryTarget, limit: 20)
      else
        Future<List<TrackRadioArtist>>.value(const <TrackRadioArtist>[]),
    ]);

    _deezerSeedFans = results[0] as int?;
    final primaryRel = results[1] as List<TrackRadioArtist>;
    final radioItems = results[2] as List<TrackRadioCatalogItem>;
    final secondaryRel = results[3] as List<TrackRadioArtist>;

    // Artists related to BOTH primary and featured artists get top priority!
    final primaryRelIds = <int>{for (final a in primaryRel) a.id};
    final overlapIds = <int>{
      for (final a in secondaryRel)
        if (primaryRelIds.contains(a.id)) a.id,
    };

    final mergedRel = <TrackRadioArtist>[];
    final seenRel = <int>{...seedArtistIds};
    for (final a in [...primaryRel, ...secondaryRel]) {
      if (seenRel.add(a.id)) {
        mergedRel.add(a);
        _knownDeezerArtistIds.add(a.id);
      }
    }

    final excludedKeys = <String>{
      ..._skippedArtists,
      for (final name in seedArtists)
        if (trackRadioArtistKey(name).isNotEmpty) trackRadioArtistKey(name),
    };

    final split = stratifyRelatedArtists(
      mergedRel,
      seedFans: _deezerSeedFans,
      seedArtistName: _seedQ.artist.isNotEmpty ? _seedQ.artist : seed.artist,
      excludeArtistKeys: excludedKeys,
      overlapArtistIds: overlapIds,
      discoveryMode: _effectiveDiscoveryMode,
      random: _rng,
    );
    _peerArtists.addAll(split.peers);
    _gemArtists.addAll(split.gems);

    // Shuffle Deezer artist-radio picks (excluding tracks by the seed artist so
    // it brings external artists right away).
    final externalRadio = <TrackRadioCatalogItem>[];
    final sameArtistRadio = <TrackRadioCatalogItem>[];
    for (final item in radioItems) {
      final ak = trackRadioArtistKey(item.artist, fallbackTitle: item.title);
      if (_seedArtistKey.isNotEmpty && ak == _seedArtistKey) {
        sameArtistRadio.add(item);
      } else {
        externalRadio.add(item);
      }
    }
    externalRadio.shuffle(_rng);
    _deezerRadioQueue
      ..addAll(externalRadio)
      ..addAll(sameArtistRadio);
  }

  Future<int?> _resolveDeezerArtistByName(String artistName) async {
    final clean = artistName.trim();
    if (clean.isEmpty) return null;
    final j = await _deezerGetJson(
      Uri.https('api.deezer.com', '/search/artist', {'q': clean, 'limit': '5'}),
    );
    final data = j?['data'];
    if (data is! List) return null;
    for (final raw in data) {
      if (raw is! Map) continue;
      final arId = (raw['id'] as num?)?.toInt();
      final arName = (raw['name'] as String? ?? '').trim();
      if (arId == null || arId <= 0 || arName.isEmpty) continue;
      if (scoreSingleAgainstEntities(clean, arName) >= 0.80) {
        return arId;
      }
    }
    return null;
  }

  Future<int?> _resolveDeezerSeedArtistId() async {
    final artist = _seedQ.artist.trim();
    final track = cleanCoreTitle(_seedQ.track).trim();
    if (artist.isEmpty && track.isEmpty) return null;

    final queries = <String>[
      if (artist.isNotEmpty && track.isNotEmpty) 'artist:"$artist" track:"$track"',
      '$artist $track'.trim(),
    ];

    for (final q in queries) {
      if (q.isEmpty) continue;
      final j = await _deezerGetJson(
        Uri.https('api.deezer.com', '/search', {'q': q, 'limit': '8'}),
      );
      final data = j?['data'];
      if (data is! List || data.isEmpty) continue;

      int? bestId;
      var bestScore = 0.0;
      for (final raw in data) {
        if (raw is! Map) continue;
        final arMap = raw['artist'];
        if (arMap is! Map) continue;
        final arId = (arMap['id'] as num?)?.toInt();
        final arName = (arMap['name'] as String? ?? '').trim();
        final trTitle = (raw['title'] as String? ?? '').trim();
        if (arId == null || arId <= 0 || arName.isEmpty) continue;

        final aScore = scoreArtistMatch(_seedQ, arName);
        if (artist.isNotEmpty && aScore < 0.72) continue;
        final tScore = track.isNotEmpty
            ? crossScriptSim(cleanCoreTitle(trTitle), track)
            : 0.5;
        final total = aScore * 1.4 + tScore;
        if (total > bestScore) {
          bestScore = total;
          bestId = arId;
        }
      }
      if (bestId != null) return bestId;
    }

    if (artist.isNotEmpty) {
      return _resolveDeezerArtistByName(artist);
    }
    return null;
  }

  Future<int?> _fetchDeezerArtistFans(int artistId) async {
    final j = await _deezerGetJson(
      Uri.https('api.deezer.com', '/artist/$artistId'),
    );
    return (j?['nb_fan'] as num?)?.toInt();
  }

  Future<List<TrackRadioArtist>> _fetchDeezerRelatedArtists(
    int artistId, {
    int limit = 30,
  }) async {
    final j = await _deezerGetJson(
      Uri.https(
        'api.deezer.com',
        '/artist/$artistId/related',
        {'limit': '$limit'},
      ),
    );
    final data = j?['data'];
    if (data is! List) return const <TrackRadioArtist>[];
    final out = <TrackRadioArtist>[];
    for (final raw in data) {
      if (raw is! Map) continue;
      final id = (raw['id'] as num?)?.toInt();
      final name = (raw['name'] as String? ?? '').trim();
      final fans = (raw['nb_fan'] as num?)?.toInt() ?? 0;
      if (id == null || id <= 0 || name.isEmpty) continue;
      out.add(TrackRadioArtist(id: id, name: name, nbFan: fans));
    }
    return out;
  }

  Future<List<TrackRadioCatalogItem>> _fetchDeezerArtistTop(
    int artistId, {
    required bool isDiscovery,
    int limit = 10,
  }) async {
    final j = await _deezerGetJson(
      Uri.https(
        'api.deezer.com',
        '/artist/$artistId/top',
        {'limit': '$limit'},
      ),
    );
    final data = j?['data'];
    if (data is! List) return const <TrackRadioCatalogItem>[];
    final out = <TrackRadioCatalogItem>[];
    for (final raw in data) {
      if (raw is! Map) continue;
      final title = (raw['title'] as String? ?? '').trim();
      final arName = ((raw['artist'] as Map?)?['name'] as String? ?? '').trim();
      final dur = (raw['duration'] as num?)?.toDouble();
      if (title.isEmpty || arName.isEmpty) continue;
      out.add(
        TrackRadioCatalogItem(
          title: title,
          artist: arName,
          durationSec: dur,
          isDiscovery: isDiscovery,
        ),
      );
    }
    return out;
  }

  Future<List<TrackRadioCatalogItem>> _fetchDeezerArtistRadio(
    int artistId, {
    int limit = 25,
  }) async {
    final j = await _deezerGetJson(
      Uri.https(
        'api.deezer.com',
        '/artist/$artistId/radio',
        {'limit': '$limit'},
      ),
    );
    final data = j?['data'];
    if (data is! List) return const <TrackRadioCatalogItem>[];
    final out = <TrackRadioCatalogItem>[];
    for (final raw in data) {
      if (raw is! Map) continue;
      final title = (raw['title'] as String? ?? '').trim();
      final arName = ((raw['artist'] as Map?)?['name'] as String? ?? '').trim();
      final dur = (raw['duration'] as num?)?.toDouble();
      if (title.isEmpty || arName.isEmpty) continue;
      out.add(
        TrackRadioCatalogItem(
          title: title,
          artist: arName,
          durationSec: dur,
          isDiscovery: false,
        ),
      );
    }
    return out;
  }

  /// Expands related artists from a track the user liked/completed in THIS
  /// session so refills steer directly toward what they enjoyed.
  Future<void> _expandBoostedArtistIfAny() async {
    while (_boostedArtistNames.isNotEmpty) {
      final name = _boostedArtistNames.removeAt(0);
      final ak = trackRadioArtistKey(name);
      if (ak.isNotEmpty && _skippedArtists.contains(ak)) continue;
      final id = await _resolveDeezerArtistByName(name);
      if (id == null || !_expandedHop2ArtistIds.add(id)) continue;
      final rel = await _fetchDeezerRelatedArtists(id, limit: 18);
      if (rel.isEmpty) return;
      final fresh = <TrackRadioArtist>[
        for (final a in rel)
          if (_knownDeezerArtistIds.add(a.id)) a,
      ];
      if (fresh.isEmpty) return;
      final split = stratifyRelatedArtists(
        fresh,
        seedFans: _deezerSeedFans,
        seedArtistName: _seedQ.artist.isNotEmpty ? _seedQ.artist : seed.artist,
        excludeArtistKeys: _skippedArtists,
        discoveryMode: _effectiveDiscoveryMode,
        random: _rng,
      );
      // Prepend boosted discoveries so they show up immediately in the next refill.
      _gemArtists.insertAll(0, split.gems);
      _peerArtists.insertAll(0, split.peers);
      return;
    }
  }

  Future<void> _expandHop2HiddenGems() async {
    // Pick one previously seen hidden-gem (or peer) artist and expand its own
    // related artists to surface deeper micro-genre gems on refills.
    TrackRadioArtist? pivot;
    for (final a in _gemArtists) {
      final ak = trackRadioArtistKey(a.name);
      if (ak.isNotEmpty && _skippedArtists.contains(ak)) continue;
      if (!_expandedHop2ArtistIds.contains(a.id)) {
        pivot = a;
        break;
      }
    }
    if (pivot == null) {
      for (final a in _peerArtists) {
        final ak = trackRadioArtistKey(a.name);
        if (ak.isNotEmpty && _skippedArtists.contains(ak)) continue;
        if (!_expandedHop2ArtistIds.contains(a.id)) {
          pivot = a;
          break;
        }
      }
    }
    if (pivot == null) return;
    _expandedHop2ArtistIds.add(pivot.id);

    final hop2 = await _fetchDeezerRelatedArtists(pivot.id, limit: 18);
    if (hop2.isEmpty) return;

    final fresh = <TrackRadioArtist>[
      for (final a in hop2)
        if (_knownDeezerArtistIds.add(a.id)) a,
    ];
    if (fresh.isEmpty) return;

    final split = stratifyRelatedArtists(
      fresh,
      seedFans: _deezerSeedFans,
      seedArtistName: _seedQ.artist.isNotEmpty ? _seedQ.artist : seed.artist,
      excludeArtistKeys: _skippedArtists,
      discoveryMode: _effectiveDiscoveryMode,
      random: _rng,
    );
    _gemArtists.addAll(split.gems);
    _peerArtists.addAll(split.peers);
  }

  List<TrackRadioArtist> _takeUnusedArtists(
    List<TrackRadioArtist> pool,
    int count,
  ) {
    final picked = <TrackRadioArtist>[];
    for (final a in pool) {
      if (picked.length >= count) break;
      final ak = trackRadioArtistKey(a.name);
      if (ak.isNotEmpty && _skippedArtists.contains(ak)) continue;
      if (_consumedDeezerArtistIds.add(a.id)) {
        picked.add(a);
      }
    }
    return picked;
  }

  Future<({List<Track> peers, List<Track> gems})> _fetchDeezerSlice({
    required int peerArtistsCount,
    required int gemArtistsCount,
    required int radioTracksCount,
    required int maxResolvePeers,
    required int maxResolveGems,
    required Duration budget,
    required bool allowHop2,
  }) async {
    final resolvedPeers = <Track>[];
    final resolvedGems = <Track>[];

    Future<void> run() async {
      final deadline = DateTime.now().add(budget);
      await _ensureDeezerDiscovery();
      if (DateTime.now().isAfter(deadline)) return;

      if (allowHop2) {
        if (_boostedArtistNames.isNotEmpty && DateTime.now().isBefore(deadline)) {
          await _expandBoostedArtistIfAny();
        }
        final remainingGems = _gemArtists
            .where((a) =>
                !_consumedDeezerArtistIds.contains(a.id) &&
                !_skippedArtists.contains(trackRadioArtistKey(a.name)))
            .length;
        if (remainingGems < gemArtistsCount && DateTime.now().isBefore(deadline)) {
          await _expandHop2HiddenGems();
        }
      }
      if (DateTime.now().isAfter(deadline)) return;

      final chosenPeers = _takeUnusedArtists(_peerArtists, peerArtistsCount);
      final chosenGems = _takeUnusedArtists(_gemArtists, gemArtistsCount);

      final peerItems = <TrackRadioCatalogItem>[];
      final gemItems = <TrackRadioCatalogItem>[];

      // Pull a few tracks from Deezer's curated artist radio queue.
      var pulledRadio = 0;
      while (_deezerRadioCursor < _deezerRadioQueue.length &&
          pulledRadio < radioTracksCount) {
        final item = _deezerRadioQueue[_deezerRadioCursor++];
        final ak = trackRadioArtistKey(item.artist, fallbackTitle: item.title);
        if (ak.isNotEmpty && _skippedArtists.contains(ak)) continue;
        final sk = canonicalWaveSongKey(item.artist, item.title);
        if (sk.isNotEmpty && _emittedSongKeys.contains(sk)) continue;
        peerItems.add(item);
        pulledRadio++;
      }

      // Fetch top tracks for the chosen peer & hidden-gem artists in parallel.
      final artistJobs = <(TrackRadioArtist, bool)>[
        for (final g in chosenGems) (g, true),
        for (final p in chosenPeers) (p, false),
      ];
      if (artistJobs.isNotEmpty && DateTime.now().isBefore(deadline)) {
        final topLists = await Future.wait<List<TrackRadioCatalogItem>>([
          for (final (ar, isGem) in artistJobs)
            _fetchDeezerArtistTop(ar.id, isDiscovery: isGem, limit: 10),
        ]);
        for (var i = 0; i < artistJobs.length; i++) {
          final isGem = artistJobs[i].$2;
          final tracks = topLists[i];
          if (tracks.isEmpty) continue;
          // For hidden gems, prefer deeper cuts (ranks 2..8) when available so
          // listeners discover tracks beyond the single most streamed hit.
          final picked = _pickArtistCuts(tracks, isDiscovery: isGem, maxPicks: 2);
          if (isGem) {
            gemItems.addAll(picked);
          } else {
            peerItems.addAll(picked);
          }
        }
      }

      final toResolve = <TrackRadioCatalogItem>[
        ...gemItems.take(maxResolveGems),
        ...peerItems.take(maxResolvePeers),
      ];
      if (toResolve.isEmpty || DateTime.now().isAfter(deadline)) return;

      var cursor = 0;

      Future<void> worker() async {
        while (true) {
          if (DateTime.now().isAfter(deadline)) return;
          final idx = cursor++;
          if (idx >= toResolve.length) return;
          final item = toResolve[idx];
          final ak = trackRadioArtistKey(item.artist, fallbackTitle: item.title);
          if (ak.isNotEmpty && _skippedArtists.contains(ak)) continue;
          final sk = canonicalWaveSongKey(item.artist, item.title);
          if (sk.isNotEmpty && _emittedSongKeys.contains(sk)) continue;

          final matched = await _resolveCatalogItemToPlayable(item);
          if (matched == null) continue;
          if (item.isDiscovery) {
            resolvedGems.add(matched);
          } else {
            resolvedPeers.add(matched);
          }
        }
      }

      await Future.wait([
        for (var w = 0; w < math.min(_kResolveConcurrency, toResolve.length); w++)
          worker(),
      ]);
    }

    // Hard deadline so slow network requests never stall radio startup while
    // keeping every track already resolved before the deadline.
    await Future.any<void>([
      run().catchError((_) {}),
      Future<void>.delayed(budget),
    ]);

    return (
      peers: List<Track>.of(resolvedPeers),
      gems: List<Track>.of(resolvedGems),
    );
  }

  List<TrackRadioCatalogItem> _pickArtistCuts(
    List<TrackRadioCatalogItem> top, {
    required bool isDiscovery,
    int maxPicks = 2,
  }) {
    final fresh = <TrackRadioCatalogItem>[
      for (final item in top)
        if (!_emittedSongKeys.contains(canonicalWaveSongKey(item.artist, item.title)))
          item,
    ];
    if (fresh.isEmpty) return const <TrackRadioCatalogItem>[];
    if (fresh.length == 1) return [fresh.first];

    final out = <TrackRadioCatalogItem>[];
    if (isDiscovery && fresh.length >= 4) {
      // Mix deeper cuts (ranks 2..7) with top tracks for authentic discovery.
      final deeper = fresh.sublist(1, math.min(fresh.length, 8))..shuffle(_rng);
      out.add(deeper.first);
      if (maxPicks > 1 && deeper.length > 1) {
        out.add(deeper[1]);
      }
    } else {
      final pool = fresh.sublist(0, math.min(fresh.length, 6))..shuffle(_rng);
      out.addAll(pool.take(maxPicks));
    }
    return out;
  }

  Future<Track?> _resolveCatalogItemToPlayable(
    TrackRadioCatalogItem item, {
    bool allowSeedVariants = false,
  }) async {
    final q = analyzeTrackQuery(item.title, item.artist);
    final query = '${q.artist} ${cleanCoreTitle(q.track)}'.trim();
    if (query.isEmpty) return null;

    List<Track> cands;
    try {
      cands = await _callSearch(query, 'youtube').timeout(_kTrackResolveTimeout);
    } catch (_) {
      cands = const <Track>[];
    }
    if (cands.isEmpty) return null;

    Track? best;
    var bestScore = 0.0;
    for (final c in cands) {
      if (c.source != 'youtube' || c.id.isEmpty) continue;
      if (!allowSeedVariants &&
          !isCleanRadioCandidate(
            seed: seed,
            seedQ: _seedQ,
            cand: c,
            skippedArtists: _skippedArtists,
            filterVariants: _effectiveFilterVariants,
          )) {
        continue;
      }
      final sc = scoreAlbumSongCandidate(
        q,
        item.title,
        item.durationSec,
        c.title,
        c.artist,
        c.durationSec > 0 ? c.durationSec : null,
      );
      if (sc == null) continue;
      final noisePen = albumNoisePenalty(item.title, c.title, c.artist);
      final adjusted = sc - noisePen;
      if (adjusted >= 1.15 && adjusted > bestScore) {
        bestScore = adjusted;
        best = c;
      }
    }
    return best;
  }
}

/// Convenience factory to start a clean, isolated Track Radio session.
TrackRadioSession createTrackRadioSession(Track seed) => TrackRadioSession(seed);

/// Starts an isolated Track Radio session on [handler] with instant playback,
/// seamless continuation when [seed] is already playing, and live in-session
/// skip/complete/like adaptation.
Future<TrackRadioSession> startTrackRadio(
  PolyAudioHandler handler,
  Track seed,
) async {
  final session = createTrackRadioSession(seed)..prefetchInitial();
  await handler.startRadioQueue(
    seed,
    more: session.nextOrInitialBatch,
    onOutcome: session.recordOutcome,
    shouldPruneOnSkip: session.shouldPruneUpcomingOnSkip,
    seamless: trackRadioSeamless.value,
  );
  return session;
}
