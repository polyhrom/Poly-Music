// The smart «Моя волна»: the account server's taste engine (POST /api/music/wave)
// builds the batch from the user's long-term taste vector and this session's
// feedback; the local "related to your likes" engine (myWave) is kept as a
// fallback for when there's no session or the server can't be reached.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'art.dart' show sanitizeRemoteArtUrl;
import 'history.dart' show waveContext;
import 'main.dart' show audio;
import 'wave_feedback.dart' show WaveFeedback;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart'
    show favorites, followed, getSetting, myWave, notInterested, setSetting, syncExport, toggleFavorite;
import 'sync.dart' show scheduleSync;

class WaveStreakState {
  const WaveStreakState({
    this.streak = 0,
    this.best = 0,
    this.misses = 0,
    this.tier = 0,
    this.tierName = '',
    this.nextAt = 7,
  });

  final int streak;
  final int best;
  final int misses;
  final int tier;
  final String tierName;
  final int? nextAt;
}

class WaveBanEntry {
  const WaveBanEntry({required this.ak, required this.name});
  final String ak;
  final String name;
}

class WaveArtistSuggestion {
  const WaveArtistSuggestion({
    required this.name,
    required this.ak,
    required this.source,
    this.avatar,
    required this.followed,
    required this.reason,
  });

  final String name;
  final String ak;
  final String source;
  final String? avatar;
  final bool followed;
  final String reason;

  WaveArtistSuggestion copyWith({bool? followed, String? reason}) => WaveArtistSuggestion(
        name: name,
        ak: ak,
        source: source,
        avatar: avatar,
        followed: followed ?? this.followed,
        reason: reason ?? this.reason,
      );
}

/// Persistent & live wave controls / telemetry.
final ValueNotifier<int> waveMood = ValueNotifier(0); // 0=Любое, 1=Грустное, 2=Бодрое, 3=Спокойное, 4=Мрачное
final ValueNotifier<int> waveCharacter = ValueNotifier(0); // 0=Все, 1=Любимое, 2=Незнакомое, 3=Популярное
final ValueNotifier<bool> waveDurationFilter = ValueNotifier(true);
final ValueNotifier<bool> waveShowStreak = ValueNotifier(false);

final ValueNotifier<bool> waveWarm = ValueNotifier(false);
final ValueNotifier<int> waveListenedCount = ValueNotifier(0);
final ValueNotifier<bool> waveMoodReady = ValueNotifier(false);
final ValueNotifier<WaveStreakState> waveStreak = ValueNotifier(const WaveStreakState());
final ValueNotifier<List<WaveBanEntry>> waveBans = ValueNotifier(const []);

/// Set after a fresh batch when the server changed the wave's direction;
/// the caller shows the SnackBar once and resets it.
final ValueNotifier<bool> waveDirectionChanged = ValueNotifier(false);

Future<void> initWaveSettings() async {
  try {
    final m = int.tryParse(await getSetting(key: 'wave_mood_v1') ?? '') ?? 0;
    waveMood.value = m.clamp(0, 4);
    final c = int.tryParse(await getSetting(key: 'wave_character_v1') ?? '') ?? 0;
    waveCharacter.value = c.clamp(0, 3);
    waveDurationFilter.value = (await getSetting(key: 'wave_dur_filter_v1')) != '0';
    waveShowStreak.value = (await getSetting(key: 'wave_show_streak_v1')) == '1';
  } catch (_) {}
  if (Api.instance.signedIn) {
    refreshWaveState().catchError((_) {});
  }
}

Future<void> setWaveMood(int v) async {
  final c = v.clamp(0, 4);
  waveMood.value = c;
  try {
    await setSetting(key: 'wave_mood_v1', value: '$c');
  } catch (_) {}
}

Future<void> setWaveCharacter(int v) async {
  final c = v.clamp(0, 3);
  waveCharacter.value = c;
  try {
    await setSetting(key: 'wave_character_v1', value: '$c');
  } catch (_) {}
}

Future<void> setWaveDurationFilter(bool v) async {
  waveDurationFilter.value = v;
  try {
    await setSetting(key: 'wave_dur_filter_v1', value: v ? '1' : '0');
  } catch (_) {}
}

Future<void> setWaveShowStreak(bool v) async {
  waveShowStreak.value = v;
  try {
    await setSetting(key: 'wave_show_streak_v1', value: v ? '1' : '0');
  } catch (_) {}
}

void _applyWaveMeta(Map<String, dynamic> r) {
  if (r.containsKey('warm')) waveWarm.value = r['warm'] == true;
  if (r['listened_count'] is num) {
    waveListenedCount.value = (r['listened_count'] as num).toInt();
  }
  if (r.containsKey('mood_ready')) waveMoodReady.value = r['mood_ready'] == true;
  if (r['streak'] is num || r['streak_tier'] is num) {
    final old = waveStreak.value;
    final st = (r['streak'] as num?)?.toInt() ?? old.streak;
    final best = (r['streak_best'] as num?)?.toInt() ?? old.best;
    final misses = (r['streak_misses'] as num?)?.toInt() ?? old.misses;
    final tier = (r['streak_tier'] as num?)?.toInt() ?? old.tier;
    final nextAt = (r['streak_next_at'] as num?)?.toInt();
    waveStreak.value = WaveStreakState(
      streak: st,
      best: best,
      misses: misses,
      tier: tier,
      nextAt: nextAt,
    );
  }
  if (r['bans'] is List) {
    final parsedBans = _parseBans(r['bans'] as List);
    waveBans.value = parsedBans;
    _pruneBannedArtistsFromQueue(parsedBans);
  }
}

void _pruneBannedArtistsFromQueue(List<WaveBanEntry> bans) {
  if (bans.isEmpty) return;
  final norms = <String>{
    for (final b in bans)
      if (_primaryArtistNorm(b.name).isNotEmpty) _primaryArtistNorm(b.name),
  };
  if (norms.isEmpty) return;
  try {
    if (audio.isWave) {
      unawaited(
        audio.removeUpcomingWhere(
          (t) => norms.contains(_primaryArtistNorm(t.artist)),
        ),
      );
    } else {
      audio.removePendingWhere(
        (t) => norms.contains(_primaryArtistNorm(t.artist)),
      );
    }
  } catch (_) {}
}

/// Filters out tracks marked «Не интересно» (`nope`) or by banned artists.
Future<List<Track>> filterWaveTracks(List<Track> tracks) async {
  if (tracks.isEmpty) return tracks;
  final nopeSet = <String>{};
  try {
    for (final line in (await syncExport(key: 'nope')).split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) nopeSet.add(trimmed);
    }
  } catch (_) {}
  final bannedNorms = <String>{
    for (final b in waveBans.value)
      if (_primaryArtistNorm(b.name).isNotEmpty) _primaryArtistNorm(b.name),
  };
  if (nopeSet.isEmpty && bannedNorms.isEmpty) return tracks;
  return [
    for (final t in tracks)
      if (!_isBannedInWave(t, nopeSet, bannedNorms)) t,
  ];
}

/// Applies an incoming WebSocket `wave_state` payload to live wave state notifiers.
void applyRemoteWaveState(Map<String, dynamic> data) => _applyWaveMeta(data);

List<WaveBanEntry> _parseBans(List raw) => [
      for (final item in raw)
        if (item is Map)
          WaveBanEntry(
            ak: item['ak'] as String? ?? '',
            name: item['name'] as String? ?? (item['ak'] as String? ?? ''),
          ),
    ];

int _smartWaveResetEpoch = 0;

Future<void> refreshWaveState() async {
  if (!Api.instance.signedIn) return;
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  try {
    final r = await Api.instance.get('/api/music/wave/state');
    if (Api.instance.sessionGeneration != startGen ||
        _smartWaveResetEpoch != startEpoch) {
      return;
    }
    _applyWaveMeta(r);
  } catch (_) {}
}

String _primaryArtistNorm(String artist) {
  var s = artist.trim().toLowerCase().replaceAll('ё', 'е');
  for (final sep in const [',', ';', ' & ', ' feat.', ' feat ', ' ft.', ' ft ', ' featuring ', ' vs.', ' x ', ' × ']) {
    final i = s.indexOf(sep);
    if (i > 0) s = s.substring(0, i);
  }
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

Timer? _waveFeedbackTimer;

/// Optimistically updates the local wave streak badge immediately when a wave track
/// finishes or is skipped, then flushes pending [WaveFeedback] to the server.
void recordWaveOutcome(String outcome, {required bool inWave}) {
  if (inWave) {
    final old = waveStreak.value;
    if (outcome == 'complete') {
      final next = old.streak + 1;
      waveStreak.value = WaveStreakState(
        streak: next,
        best: math.max(old.best, next),
        misses: 0,
        tier: old.tier,
        nextAt: old.nextAt,
      );
    } else if (outcome == 'skip' || outcome == 'dislike' || outcome == 'ban') {
      waveStreak.value = WaveStreakState(
        streak: 0,
        best: old.best,
        misses: 0,
        tier: 0,
        nextAt: 7,
      );
    }
  }
  flushWaveFeedback();
}

void flushWaveFeedback() {
  _waveFeedbackTimer?.cancel();
  _waveFeedbackTimer = Timer(const Duration(milliseconds: 150), () async {
    if (!Api.instance.signedIn) return;
    final startGen = Api.instance.sessionGeneration;
    final startEpoch = _smartWaveResetEpoch;
    final batch = WaveFeedback.claim();
    if (batch.isEmpty) return;
    try {
      final r = await Api.instance.post('/api/music/wave/feedback', {
        'feedback': batch,
      });
      if (Api.instance.sessionGeneration != startGen ||
          _smartWaveResetEpoch != startEpoch) {
        return;
      }
      WaveFeedback.consume(batch);
      _applyWaveMeta(r);
      if (r['direction_changed'] == true) {
        waveDirectionChanged.value = true;
      }
    } catch (_) {
      if (Api.instance.sessionGeneration == startGen &&
          _smartWaveResetEpoch == startEpoch) {
        WaveFeedback.release(batch);
      }
    }
  });
}

/// Toggles favorite state and records corresponding `like`/`unlike` WaveFeedback.
Future<bool> toggleTrackFavoriteWithWave(Track t, {bool? inWave}) async {
  final liked = await toggleFavorite(track: t);
  final iw = inWave ?? audio.isWave;
  WaveFeedback.note(
    t.source,
    t.id,
    t.title,
    t.artist,
    liked ? 'like' : 'unlike',
    inWave: iw,
  );
  flushWaveFeedback();
  return liked;
}

/// Marks a track as «Не интересно» locally & in WaveFeedback.
Future<void> markTrackNotInterested(Track t, {bool? inWave}) async {
  audio.suppressFinalizeFor(t);
  await notInterested(source: t.source, id: t.id);
  scheduleSync();
  final iw = inWave ?? audio.isWave;
  WaveFeedback.note(
    t.source,
    t.id,
    t.title,
    t.artist,
    'dislike',
    inWave: iw,
  );
  recordWaveOutcome('dislike', inWave: iw);
}

/// Permanently hides [artist] from «Моя волна» on the account server.
Future<void> banWaveArtist(String artist, {String? ak}) async {
  if (!Api.instance.signedIn) return;
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  final targetNorm = _primaryArtistNorm(artist);
  if (targetNorm.isEmpty && (ak == null || ak.isEmpty)) return;
  if (targetNorm.isNotEmpty) {
    audio.suppressFinalizeWhere((t) => _primaryArtistNorm(t.artist) == targetNorm);
  }
  WaveFeedback.note('', '', '', artist, 'ban', inWave: audio.isWave);
  recordWaveOutcome('ban', inWave: audio.isWave);
  final r = await Api.instance.post('/api/music/wave/ban', {
    'artist': artist,
    if (ak != null && ak.isNotEmpty) 'ak': ak,
    'unban': false,
  });
  if (Api.instance.sessionGeneration != startGen ||
      _smartWaveResetEpoch != startEpoch) {
    return;
  }
  if (r['bans'] is List) {
    waveBans.value = _parseBans(r['bans'] as List);
  }
  if (targetNorm.isNotEmpty) {
    if (audio.isWave) {
      await audio.removeUpcomingWhere((t) => _primaryArtistNorm(t.artist) == targetNorm);
    } else {
      audio.removePendingWhere((t) => _primaryArtistNorm(t.artist) == targetNorm);
    }
  }
}

/// Removes an artist ban from «Моя волна».
Future<void> unbanWaveArtist(String ak, {String artist = ''}) async {
  if (!Api.instance.signedIn) return;
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  final r = await Api.instance.post('/api/music/wave/ban', {
    'artist': artist,
    'ak': ak,
    'unban': true,
  });
  if (Api.instance.sessionGeneration != startGen ||
      _smartWaveResetEpoch != startEpoch) {
    return;
  }
  if (r['bans'] is List) {
    waveBans.value = _parseBans(r['bans'] as List);
  }
}

/// «Встряхнуть волну»: clears short-term session lock-in on the server,
/// boosts exploration for the next 3 batches, and drops the local candidate pool
/// so the next wave batch rotates cleanly to fresh artists & taste clusters.
Future<bool> shakeSmartWave() async {
  clearLocalWaveCandidatePool();
  if (!Api.instance.signedIn) return true;
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  try {
    final r = await Api.instance.post('/api/music/wave/shake', const {});
    if (Api.instance.sessionGeneration != startGen ||
        _smartWaveResetEpoch != startEpoch) {
      return false;
    }
    _applyWaveMeta(r);
    return r['ok'] == true || r['shaken'] == true;
  } catch (_) {
    return false;
  }
}

/// Fetches interactive «Любимые артисты» suggestions (followed + dynamic similar
/// artists + library artists + curated starter pack, or live search when [query]
/// is non-empty).
Future<({List<WaveArtistSuggestion> artists, int followedCount})> fetchWaveArtistSuggestions({
  String query = '',
  int limit = 28,
}) async {
  if (!Api.instance.signedIn) {
    return (artists: const <WaveArtistSuggestion>[], followedCount: 0);
  }
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  final q = query.trim();
  final uri = Uri(
    path: '/api/music/wave/artists/suggest',
    queryParameters: {
      if (q.isNotEmpty) 'q': q,
      'limit': '$limit',
    },
  );
  final r = await Api.instance.get(uri.toString(), noCache: true);
  if (Api.instance.sessionGeneration != startGen ||
      _smartWaveResetEpoch != startEpoch ||
      !Api.instance.signedIn) {
    return (artists: const <WaveArtistSuggestion>[], followedCount: 0);
  }
  final raw = r['artists'] as List? ?? const [];
  final list = <WaveArtistSuggestion>[
    for (final item in raw)
      if (item is Map && (item['name'] as String? ?? '').trim().isNotEmpty)
        WaveArtistSuggestion(
          name: (item['name'] as String).trim(),
          ak: (item['ak'] as String? ?? '').trim(),
          source: (item['source'] as String? ?? 'soundcloud').trim(),
          avatar: sanitizeRemoteArtUrl(item['avatar'] as String?),
          followed: item['followed'] == true,
          reason: (item['reason'] as String? ?? '').trim(),
        ),
  ];
  final cnt = (r['followed_count'] as num?)?.toInt() ??
      list.where((e) => e.followed).length;
  return (artists: list, followedCount: cnt);
}

bool matchesArtistName(String a, String b) =>
    _primaryArtistNorm(a).isNotEmpty && _primaryArtistNorm(a) == _primaryArtistNorm(b);

Future<List<Track>>? _inFlightDefaultWave;

bool _isBannedInWave(Track t, Set<String> nopeSet, Set<String> bannedNorms) {
  if (nopeSet.contains('${t.source}:${t.id}')) return true;
  if (bannedNorms.isEmpty) return false;
  final norm = _primaryArtistNorm(t.artist);
  return norm.isNotEmpty && bannedNorms.contains(norm);
}

const Duration _localPoolTtl = Duration(minutes: 3);
List<Track>? _localPoolTracks;
int _localPoolAtMs = 0;
Future<List<Track>>? _localPoolInFlight;

void clearLocalWaveCandidatePool() {
  _localPoolTracks = null;
  _localPoolAtMs = 0;
  _localPoolInFlight = null;
}

/// Resets all account-scoped wave memory & persisted caches on sign-out / account switch.
Future<void> resetSmartWaveAccountState() async {
  _smartWaveResetEpoch++;
  _waveFeedbackTimer?.cancel();
  _waveFeedbackTimer = null;
  WaveFeedback.clear();
  clearLocalWaveCandidatePool();
  waveWarm.value = false;
  waveListenedCount.value = 0;
  waveMoodReady.value = false;
  waveStreak.value = const WaveStreakState();
  waveBans.value = const [];
  waveDirectionChanged.value = false;
  try {
    await setSetting(key: 'wave_cache_v1', value: '');
  } catch (_) {}
}

/// Reads the persisted `wave_cache_v1` tracks (last smart wave batch) in parallel
/// without touching the network.
Future<List<Track>> readSavedSmartWaveCache() async {
  if (kIsWeb) return const <Track>[];
  try {
    final raw = await getSetting(key: 'wave_cache_v1');
    if (raw == null || raw.trim().isEmpty) return const <Track>[];
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.isEmpty) return const <Track>[];
    final futures = <Future<Track?>>[];
    for (final item in decoded.take(40)) {
      if (item is List && item.length >= 4) {
        final src = '${item[0]}';
        final id = '${item[1]}';
        if (src.isEmpty || id.isEmpty) continue;
        final title = '${item[2]}';
        final ar = '${item[3]}';
        final art = item.length > 4 && item[4] is String ? item[4] as String : null;
        final dur = item.length > 5 && item[5] is num ? (item[5] as num).toDouble() : 0.0;
        futures.add(
          trackFromServerJson({
            'source': src,
            'id': id,
            'title': title,
            'artist': ar,
            if (art != null && art.isNotEmpty) 'artwork': art,
            'duration_sec': dur,
          }),
        );
      }
    }
    if (futures.isEmpty) return const <Track>[];
    final built = await Future.wait<Track?>(futures);
    final out = <Track>[];
    final seen = <String>{};
    for (final t in built) {
      if (t != null && seen.add('${t.source}:${t.id}')) {
        out.add(t);
      }
    }
    return await filterWaveTracks(out);
  } catch (_) {
    return const <Track>[];
  }
}

/// Fast Client-First pool of related tracks gathered locally via Rust `related()`,
/// with early completion as soon as enough tracks arrive (`~350-1100ms` cold,
/// `0ms` when shared RAM pool is warm within 3 minutes).
Future<List<Track>> fastLocalRelatedPool({
  int target = 28,
  Duration maxWait = const Duration(milliseconds: 1100),
  Track? seed,
  List<Map<String, dynamic>>? recentOverride,
  Set<String>? nopeSetOverride,
  Set<String>? bannedNormsOverride,
}) async {
  if (kIsWeb) return const <Track>[];
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  if (seed == null &&
      _localPoolTracks != null &&
      _localPoolTracks!.isNotEmpty &&
      nowMs - _localPoolAtMs < _localPoolTtl.inMilliseconds) {
    return List<Track>.of(_localPoolTracks!);
  }
  if (seed == null && _localPoolInFlight != null) {
    return _localPoolInFlight!;
  }

  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;

  Future<List<Track>> run() async {
    final nopeSet = nopeSetOverride ?? <String>{};
    if (nopeSetOverride == null) {
      try {
        for (final line in (await syncExport(key: 'nope')).split('\n')) {
          final trimmed = line.trim();
          if (trimmed.isNotEmpty) nopeSet.add(trimmed);
        }
      } catch (_) {}
    }
    final bannedNorms = bannedNormsOverride ??
        <String>{
          for (final b in waveBans.value)
            if (_primaryArtistNorm(b.name).isNotEmpty) _primaryArtistNorm(b.name),
        };
    final recent = recentOverride ?? (await waveContext(24)).$1;

    final seeds = <(String, String)>[];
    final seenSeeds = <String>{};
    final seenArtists = <String>{};
    const maxSeeds = 6;

    bool tryAddSeed(String source, String id, String artist) {
      if (seeds.length >= maxSeeds) return false;
      if (source != 'youtube' && source != 'soundcloud') return false;
      if (id.isEmpty) return false;
      final key = '$source:$id';
      if (nopeSet.contains(key)) return false;
      final norm = _primaryArtistNorm(artist);
      if (norm.isNotEmpty && bannedNorms.contains(norm)) return false;
      if (norm.isNotEmpty && !seenArtists.add(norm)) return false;
      if (!seenSeeds.add(key)) return false;
      seeds.add((source, id));
      return true;
    }

    if (seed != null) {
      tryAddSeed(seed.source, seed.id, seed.artist);
    }

    // Load favorites & followed artists so we draw diverse multi-artist & multi-source seeds
    // instead of letting the last 1–2 SoundCloud tracks dominate the entire local pool.
    List<Track> favs = const <Track>[];
    Set<String> followedNorms = const <String>{};
    try {
      favs = List<Track>.of(await favorites());
    } catch (_) {}
    try {
      final flw = await followed();
      followedNorms = {
        for (final f in flw)
          if (_primaryArtistNorm(f.name).isNotEmpty) _primaryArtistNorm(f.name),
      };
    } catch (_) {}

    // At most 1 recent track when library exists (prevents single-artist recent hijacking)
    final recentCap = favs.isEmpty ? 3 : 1;
    var addedRecent = 0;
    for (final r in recent) {
      if (addedRecent >= recentCap || seeds.length >= maxSeeds) break;
      final s = r['source'] as String? ?? '';
      final id = r['id'] as String? ?? '';
      final ar = r['artist'] as String? ?? '';
      if (tryAddSeed(s, id, ar)) addedRecent++;
    }

    // Deduplicate favorites by artist FIRST so an artist with 30 likes never hogs the seed draw,
    // and interleave YouTube & SoundCloud seeds for true source diversity!
    if (seeds.length < maxSeeds && favs.isNotEmpty) {
      final rng = math.Random();
      final byArtist = <String, List<Track>>{};
      for (final f in favs) {
        if (f.source != 'youtube' && f.source != 'soundcloud') continue;
        final norm = _primaryArtistNorm(f.artist);
        if (norm.isEmpty || bannedNorms.contains(norm) || seenArtists.contains(norm)) {
          continue;
        }
        byArtist.putIfAbsent(norm, () => <Track>[]).add(f);
      }
      final flwPicks = <Track>[];
      final ytPicks = <Track>[];
      final scPicks = <Track>[];
      for (final entry in byArtist.entries) {
        final pick = entry.value[rng.nextInt(entry.value.length)];
        if (followedNorms.contains(entry.key)) {
          flwPicks.add(pick);
        } else if (pick.source == 'youtube') {
          ytPicks.add(pick);
        } else {
          scPicks.add(pick);
        }
      }
      flwPicks.shuffle(rng);
      ytPicks.shuffle(rng);
      scPicks.shuffle(rng);

      // Prioritize up to 2 followed-artist seeds first
      for (final t in flwPicks.take(2)) {
        if (seeds.length >= maxSeeds) break;
        tryAddSeed(t.source, t.id, t.artist);
      }
      // Interleave YouTube & SoundCloud favorites so neither source starves the other
      final maxLen = math.max(ytPicks.length, scPicks.length);
      for (var i = 0; i < maxLen && seeds.length < maxSeeds; i++) {
        if (i < ytPicks.length) tryAddSeed(ytPicks[i].source, ytPicks[i].id, ytPicks[i].artist);
        if (seeds.length >= maxSeeds) break;
        if (i < scPicks.length) tryAddSeed(scPicks[i].source, scPicks[i].id, scPicks[i].artist);
      }
      for (final t in flwPicks.skip(2)) {
        if (seeds.length >= maxSeeds) break;
        tryAddSeed(t.source, t.id, t.artist);
      }
    }
    if (seeds.isEmpty) return const <Track>[];

    final perSeedLists = List<List<Track>>.generate(seeds.length, (_) => <Track>[]);
    final completer = Completer<List<Track>>();
    var finished = 0;
    var nonEmptySeeds = 0;
    var totalRaw = 0;
    Timer? graceTimer;

    List<Track> interleaveAndCap() {
      final out = <Track>[];
      final seenOut = <String>{};
      final artistCnt = <String, int>{};
      final longest = perSeedLists.fold<int>(0, (m, l) => math.max(m, l.length));
      for (var i = 0; i < longest && out.length < 120; i++) {
        for (final list in perSeedLists) {
          if (i >= list.length) continue;
          final t = list[i];
          final key = '${t.source}:${t.id}';
          if (!seenOut.add(key)) continue;
          final norm = _primaryArtistNorm(t.artist);
          if (norm.isNotEmpty) {
            final c = artistCnt[norm] ?? 0;
            if (c >= 4) continue; // cap max 4 tracks per artist in local pool
            artistCnt[norm] = c + 1;
          }
          out.add(t);
          if (out.length >= 120) break;
        }
      }
      return out;
    }

    late final Timer hardTimer;
    void finishNow() {
      graceTimer?.cancel();
      hardTimer.cancel();
      if (!completer.isCompleted) completer.complete(interleaveAndCap());
    }

    hardTimer = Timer(maxWait, finishNow);
    final minDiverseSeeds = math.min(3, seeds.length);

    for (var sIdx = 0; sIdx < seeds.length; sIdx++) {
      final (src, id) = seeds[sIdx];
      unawaited(
        related(source: src, id: id)
            .timeout(maxWait)
            .catchError((_) => const <Track>[])
            .then((list) {
          if (completer.isCompleted) return;
          final bucket = perSeedLists[sIdx];
          final localArtistCnt = <String, int>{};
          for (final t in list) {
            if (t.source != 'youtube' && t.source != 'soundcloud') continue;
            if (t.id.isEmpty || t.title.trim().isEmpty || t.artist.trim().isEmpty) continue;
            final key = '${t.source}:${t.id}';
            if (nopeSet.contains(key)) continue;
            final norm = _primaryArtistNorm(t.artist);
            if (norm.isNotEmpty && bannedNorms.contains(norm)) continue;
            if (norm.isNotEmpty) {
              final c = localArtistCnt[norm] ?? 0;
              if (c >= 3) continue; // no single seed can dump 20 tracks of 1 artist
              localArtistCnt[norm] = c + 1;
            }
            bucket.add(t);
            totalRaw++;
            if (bucket.length >= 30) break;
          }
          if (bucket.isNotEmpty) nonEmptySeeds++;
          finished++;
          if (finished >= seeds.length) {
            finishNow();
          } else if (nonEmptySeeds >= minDiverseSeeds && totalRaw >= target) {
            // Give slower peer sources (e.g. YouTube alongside SoundCloud) 320ms to join cleanly.
            graceTimer ??= Timer(const Duration(milliseconds: 320), finishNow);
          }
        }),
      );
    }

    final result = await completer.future;
    graceTimer?.cancel();
    hardTimer.cancel();
    if (seed == null &&
        result.isNotEmpty &&
        Api.instance.sessionGeneration == startGen &&
        _smartWaveResetEpoch == startEpoch) {
      _localPoolTracks = result;
      _localPoolAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    return result;
  }

  if (seed != null) return run();
  late final Future<List<Track>> fut;
  fut = run().whenComplete(() {
    if (identical(_localPoolInFlight, fut)) _localPoolInFlight = null;
  });
  _localPoolInFlight = fut;
  return fut;
}

Future<List<Map<String, dynamic>>> _gatherLocalWaveCandidates({
  required List<Map<String, dynamic>> recent,
  required Set<String> heard,
  required Set<String> nopeSet,
  required Set<String> bannedNorms,
  Track? seed,
}) async {
  if (kIsWeb) return const <Map<String, dynamic>>[];
  final pool = await fastLocalRelatedPool(
    target: 36,
    maxWait: const Duration(milliseconds: 1300),
    seed: seed,
    recentOverride: recent,
    nopeSetOverride: nopeSet,
    bannedNormsOverride: bannedNorms,
  );
  if (pool.isEmpty) return const <Map<String, dynamic>>[];

  final out = <Map<String, dynamic>>[];
  final seenOut = <String>{};
  for (final t in pool) {
    final key = '${t.source}:${t.id}';
    if (nopeSet.contains(key) || heard.contains(key)) continue;
    final norm = _primaryArtistNorm(t.artist);
    if (norm.isNotEmpty && bannedNorms.contains(norm)) continue;
    if (!seenOut.add(key)) continue;
    final art = t.artwork;
    out.add({
      'source': t.source,
      'id': t.id,
      'title': t.title,
      'artist': t.artist,
      if (art != null && art.startsWith('https://')) 'artwork': art,
      'duration_sec': t.durationSec,
    });
    if (out.length >= 120) return out;
  }
  return out;
}

/// One wave batch (or seed radio when [seed] is set): server taste engine first,
/// local engine as the fallback when [seed] is null.
///
/// Optional overrides ([moodOverride], [characterOverride], [genreOverride],
/// [eraOverride], [freshOnly]) and [stateless] allow curated mixes & genre/era
/// stations to query the server taste engine without mutating the live wave
/// session or consuming pending [WaveFeedback].
Future<List<Track>> smartWave({
  Track? seed,
  int? moodOverride,
  int? characterOverride,
  String? genreOverride,
  int? eraOverride,
  bool freshOnly = false,
  bool stateless = false,
}) {
  final hasGenre = genreOverride != null && genreOverride.trim().isNotEmpty;
  final isDefault = seed == null &&
      moodOverride == null &&
      characterOverride == null &&
      !hasGenre &&
      eraOverride == null &&
      !freshOnly &&
      !stateless;
  if (isDefault) {
    final existing = _inFlightDefaultWave;
    if (existing != null) return existing;
    late final Future<List<Track>> fut;
    fut = _runSmartWave().whenComplete(() {
      if (identical(_inFlightDefaultWave, fut)) _inFlightDefaultWave = null;
    });
    _inFlightDefaultWave = fut;
    return fut;
  }
  return _runSmartWave(
    seed: seed,
    moodOverride: moodOverride,
    characterOverride: characterOverride,
    genreOverride: hasGenre ? genreOverride.trim() : null,
    eraOverride: eraOverride,
    freshOnly: freshOnly,
    stateless: stateless,
  );
}

Future<List<Track>> _runSmartWave({
  Track? seed,
  int? moodOverride,
  int? characterOverride,
  String? genreOverride,
  int? eraOverride,
  bool freshOnly = false,
  bool stateless = false,
}) async {
  if (!stateless) {
    waveDirectionChanged.value = false;
  }
  final nopeSet = <String>{};
  try {
    for (final line in (await syncExport(key: 'nope')).split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) nopeSet.add(trimmed);
    }
  } catch (_) {}
  final bannedNorms = <String>{
    for (final b in waveBans.value)
      if (_primaryArtistNorm(b.name).isNotEmpty) _primaryArtistNorm(b.name),
  };

  Future<List<Track>> localFallback() async {
    if (seed != null) return const [];
    final raw = await myWave();
    return [
      for (final t in raw)
        if (!_isBannedInWave(t, nopeSet, bannedNorms)) t,
    ];
  }

  if (!Api.instance.signedIn) return localFallback();

  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  bool stillValid() =>
      Api.instance.sessionGeneration == startGen &&
      _smartWaveResetEpoch == startEpoch;

  // Cancel any pending 150ms feedback flush so we send claimed events once here,
  // except in stateless mode where live session feedback must stay untouched.
  List<Map<String, dynamic>> feedbackBatch = const [];
  if (!stateless) {
    _waveFeedbackTimer?.cancel();
    feedbackBatch = WaveFeedback.claim();
  }
  try {
    final (recent, heardLog) = await waveContext(40);
    if (!stillValid()) return const <Track>[];
    // Prioritize active player queue, disliked tracks, and NEWEST listens first
    // so `.take(400)` never drops currently queued tracks or recent listens.
    final heard = <String>{
      for (final t in audio.tracks.reversed) '${t.source}:${t.id}',
      for (final t in audio.queueFromWindow) '${t.source}:${t.id}',
      ...nopeSet,
      ...heardLog.reversed,
    };
    // Only count explicit dislikes or skips that actually happened inside wave mode
    // so quick previews in Search/Playlists don't trigger wave direction changes.
    final skippedArtists = stateless
        ? const <String>[]
        : <String>[
            for (final e in feedbackBatch)
              if ((e['outcome'] == 'dislike' || (e['outcome'] == 'skip' && e['in_wave'] == true)) &&
                  (e['artist'] as String? ?? '').isNotEmpty)
                e['artist'] as String,
          ];
    final effectiveMood = (moodOverride ?? (stateless ? 0 : waveMood.value)).clamp(0, 4);
    final effectiveChar = (characterOverride ?? (moodOverride != null || stateless ? 0 : waveCharacter.value)).clamp(0, 3);
    final allowLocalCandidates =
        (genreOverride == null || genreOverride.isEmpty) && eraOverride == null && !freshOnly;
    final clientCandidates = allowLocalCandidates
        ? await _gatherLocalWaveCandidates(
            recent: recent,
            heard: heard,
            nopeSet: nopeSet,
            bannedNorms: bannedNorms,
            seed: seed,
          )
        : const <Map<String, dynamic>>[];
    if (!stillValid()) return const <Track>[];
    final r = await Api.instance.post('/api/music/wave', {
      'recent': recent,
      'heard': heard.take(400).toList(),
      'skipped_artists': skippedArtists,
      'feedback': feedbackBatch,
      'character': effectiveChar,
      'mood': effectiveMood,
      'duration_filter': waveDurationFilter.value,
      if (stateless) 'stateless': true,
      if (genreOverride != null && genreOverride.isNotEmpty) 'genre': genreOverride,
      'era': ?eraOverride,
      if (freshOnly) 'fresh_only': true,
      if (clientCandidates.isNotEmpty) 'client_candidates': clientCandidates,
      if (seed != null)
        'seed': {
          'source': seed.source,
          'id': seed.id,
          'title': seed.title,
          'artist': seed.artist,
          'artwork': seed.artwork,
          'duration_sec': seed.durationSec,
        },
    });
    if (!stillValid()) return const <Track>[];
    if (!stateless) {
      WaveFeedback.consume(feedbackBatch);
      _applyWaveMeta(r);
    }
    final refreshedBanned = <String>{
      ...bannedNorms,
      for (final b in waveBans.value)
        if (_primaryArtistNorm(b.name).isNotEmpty) _primaryArtistNorm(b.name),
    };
    final rawList = (r['tracks'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final hydrated = await Future.wait<Track?>([
      for (final raw in rawList) trackFromServerJson(raw),
    ]);
    if (!stillValid()) return const <Track>[];
    final tracks = <Track>[];
    final seenBatch = <String>{};
    for (final t in hydrated) {
      if (t != null &&
          !_isBannedInWave(t, nopeSet, refreshedBanned) &&
          seenBatch.add('${t.source}:${t.id}')) {
        tracks.add(t);
      }
    }
    if (tracks.isEmpty) return await localFallback();
    final isDefault = seed == null &&
        moodOverride == null &&
        characterOverride == null &&
        (genreOverride == null || genreOverride.isEmpty) &&
        eraOverride == null &&
        !freshOnly &&
        !stateless;
    if (!stateless) {
      waveDirectionChanged.value = r['direction_changed'] == true;
    }
    if (isDefault && !kIsWeb && stillValid()) {
      setSetting(
        key: 'wave_cache_v1',
        value: jsonEncode([
          for (final t in tracks.take(40)) [t.source, t.id, t.title, t.artist, t.artwork, t.durationSec],
        ]),
      ).catchError((_) {});
    }
    return tracks;
  } catch (_) {
    if (!stateless && stillValid()) {
      WaveFeedback.release(feedbackBatch);
    }
    return stillValid() ? localFallback() : const <Track>[];
  }
}

/// A server track → a playable one: web plays via the server's stream proxy,
/// mobile via the local core's proxy while preserving server `durationSec`.
Future<Track?> trackFromServerJson(Map<String, dynamic> j) async {
  final source = j['source'] as String? ?? '';
  final id = j['id'] as String? ?? '';
  if (source.isEmpty || id.isEmpty) return null;
  final title = j['title'] as String? ?? '';
  final artist = j['artist'] as String? ?? '';
  final artwork = j['artwork'] as String?;
  final dur = (j['duration_sec'] as num?)?.toDouble() ?? 0.0;
  if (kIsWeb) {
    final ticket = await Api.instance.ensureStreamTicket();
    return Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: dur,
      url: Uri.parse('$apiBase/api/music/stream')
          .replace(queryParameters: {
        'source': source,
        'id': id,
        if (ticket.isNotEmpty) 't': ticket,
        if (title.isNotEmpty) 'title': title,
        if (artist.isNotEmpty) 'artist': artist,
        if (dur > 0) 'dur': dur.toString(),
      })
          .toString(),
    );
  }
  try {
    final res = await trackFromLink(source: source, id: id, title: title, artist: artist, artwork: artwork);
    if (res.durationSec <= 0 && dur > 0) {
      return Track(
        source: res.source,
        id: res.id,
        title: res.title,
        artist: res.artist,
        artwork: res.artwork ?? artwork,
        durationSec: dur,
        url: res.url,
      );
    }
    return res;
  } catch (_) {
    return null;
  }
}
