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
    show
        favorites,
        followed,
        getSetting,
        myWave,
        notInterested,
        setSetting,
        syncExport,
        syncImport,
        toggleFavorite;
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

class WaveTrackBanEntry {
  const WaveTrackBanEntry({
    required this.tk,
    required this.source,
    required this.id,
    required this.title,
    required this.artist,
  });

  final String tk;
  final String source;
  final String id;
  final String title;
  final String artist;

  Map<String, dynamic> toJson() => {
        'tk': tk,
        'source': source,
        'id': id,
        'title': title,
        'artist': artist,
      };

  factory WaveTrackBanEntry.fromJson(Map<dynamic, dynamic> j) =>
      WaveTrackBanEntry(
        tk: (j['tk'] as String? ?? '').trim(),
        source: (j['source'] as String? ?? '').trim(),
        id: (j['id'] as String? ?? '').trim(),
        title: (j['title'] as String? ?? '').trim(),
        artist: (j['artist'] as String? ?? '').trim(),
      );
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
final ValueNotifier<int> waveCharacter = ValueNotifier(0); // 0=Все, 1=Любимое, 2=Незнакомое, 3=Популярное, 4=Знакомое
final ValueNotifier<bool> waveDurationFilter = ValueNotifier(true);
final ValueNotifier<bool> waveShowStreak = ValueNotifier(false);

final ValueNotifier<bool> waveWarm = ValueNotifier(false);
final ValueNotifier<int> waveListenedCount = ValueNotifier(0);
final ValueNotifier<bool> waveMoodReady = ValueNotifier(false);
final ValueNotifier<WaveStreakState> waveStreak = ValueNotifier(const WaveStreakState());
final ValueNotifier<List<WaveBanEntry>> waveBans = ValueNotifier(const []);
final ValueNotifier<List<WaveTrackBanEntry>> waveTrackBans = ValueNotifier(const []);

const String _waveTrackBansSettingKey = 'wave_track_bans_v1';

/// Optional test hook overriding `POST /api/music/wave/ban-track`.
@visibleForTesting
Future<Map<String, dynamic>> Function(Map<String, dynamic> body)?
    debugWaveBanTrackOverride;

/// Optional test hook overriding `POST /api/music/wave/ban`.
@visibleForTesting
Future<Map<String, dynamic>> Function(Map<String, dynamic> body)?
    debugWaveBanArtistOverride;

/// True when artist wave bans are available (signed-in session or test override).
bool get canBanWaveArtist =>
    Api.instance.signedIn || debugWaveBanArtistOverride != null;

/// Optional test hook overriding `GET /api/music/wave/artists/suggest`.
@visibleForTesting
Future<({List<WaveArtistSuggestion> artists, int followedCount})> Function({
  String query,
  int limit,
})? debugFetchWaveArtistSuggestionsOverride;

/// True when «Любимые артисты» suggestions can be loaded (signed-in or test override).
bool get canFetchWaveArtistSuggestions =>
    Api.instance.signedIn || debugFetchWaveArtistSuggestionsOverride != null;

/// Set after a fresh batch when the server changed the wave's direction;
/// the caller shows the SnackBar once and resets it.
final ValueNotifier<bool> waveDirectionChanged = ValueNotifier(false);

Future<void> initWaveSettings() async {
  try {
    Future<String?> safeGet(String key) =>
        getSetting(key: key).catchError((_) => null);
    final vals = await Future.wait<String?>([
      safeGet('wave_mood_v1'),
      safeGet('wave_character_v1'),
      safeGet('wave_dur_filter_v1'),
      safeGet('wave_show_streak_v1'),
      safeGet(_waveTrackBansSettingKey),
    ]);
    final m = int.tryParse(vals[0] ?? '') ?? 0;
    waveMood.value = m.clamp(0, 4);
    final c = int.tryParse(vals[1] ?? '') ?? 0;
    waveCharacter.value = c.clamp(0, 4);
    waveDurationFilter.value = vals[2] != '0';
    waveShowStreak.value = vals[3] == '1';
    final rawTrackBans = vals[4];
    if (rawTrackBans != null && rawTrackBans.trim().isNotEmpty) {
      final decoded = jsonDecode(rawTrackBans);
      if (decoded is List) {
        waveTrackBans.value = _parseTrackBans(decoded);
      }
    }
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
  final c = v.clamp(0, 4);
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
  if (r['track_bans'] is List) {
    final parsedTrackBans = _parseTrackBans(r['track_bans'] as List);
    waveTrackBans.value = parsedTrackBans;
    unawaited(_persistWaveTrackBans(parsedTrackBans));
    _pruneBannedTracksFromQueue(parsedTrackBans);
  }
}

Future<void> _persistWaveTrackBans(List<WaveTrackBanEntry> list) async {
  try {
    await setSetting(
      key: _waveTrackBansSettingKey,
      value: list.isEmpty ? '' : jsonEncode([for (final e in list) e.toJson()]),
    );
  } catch (_) {}
}

void _pruneBannedTracksFromQueue(List<WaveTrackBanEntry> bans) {
  if (bans.isEmpty) return;
  final ids = <String>{};
  final tks = <String>{};
  for (final b in bans) {
    if (b.source.isNotEmpty && b.id.isNotEmpty) {
      ids.add('${b.source}:${b.id}');
    }
    if (b.tk.isNotEmpty) tks.add(b.tk);
    if (b.title.trim().isNotEmpty) {
      final ck = canonicalWaveSongKey(b.artist, b.title);
      if (ck.isNotEmpty && !ck.endsWith('|')) tks.add(ck);
    }
  }
  if (ids.isEmpty && tks.isEmpty) return;
  bool matches(Track t) {
    if (ids.contains('${t.source}:${t.id}')) return true;
    if (tks.contains('id:${t.source}:${t.id}')) return true;
    final ck = canonicalWaveSongKey(t.artist, t.title);
    return ck.isNotEmpty && tks.contains(ck);
  }
  if (_localPoolTracks != null && _localPoolTracks!.isNotEmpty) {
    _localPoolTracks = [
      for (final t in _localPoolTracks!)
        if (!matches(t)) t,
    ];
  }
  try {
    if (audio.isWave) {
      unawaited(audio.removeUpcomingWhere(matches));
    } else {
      audio.removePendingWhere(matches);
    }
  } catch (_) {}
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

/// Filters out tracks marked «Не интересно» (`nope`), permanently banned tracks
/// (`waveTrackBans` by exact `source:id` or canonical `artist|title`), or banned artists.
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
  final (bannedTrackIds, bannedTrackKeys) = _collectBannedTrackSets(waveTrackBans.value);
  if (nopeSet.isEmpty &&
      bannedNorms.isEmpty &&
      bannedTrackIds.isEmpty &&
      bannedTrackKeys.isEmpty) {
    return tracks;
  }
  return [
    for (final t in tracks)
      if (!_isBannedInWave(
        t,
        nopeSet,
        bannedNorms,
        bannedTrackIds: bannedTrackIds,
        bannedTrackKeys: bannedTrackKeys,
      ))
        t,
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

List<WaveTrackBanEntry> _parseTrackBans(List raw) {
  final out = <WaveTrackBanEntry>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item is! Map) continue;
    final entry = WaveTrackBanEntry.fromJson(item);
    final dedupKey = entry.tk.isNotEmpty
        ? entry.tk
        : (entry.source.isNotEmpty && entry.id.isNotEmpty
            ? 'id:${entry.source}:${entry.id}'
            : '');
    if (dedupKey.isEmpty || !seen.add(dedupKey)) continue;
    out.add(entry);
  }
  return out;
}

(Set<String>, Set<String>) _collectBannedTrackSets(List<WaveTrackBanEntry> list) {
  final ids = <String>{};
  final keys = <String>{};
  for (final b in list) {
    if (b.source.isNotEmpty && b.id.isNotEmpty) {
      ids.add('${b.source}:${b.id}');
    }
    if (b.tk.isNotEmpty) {
      keys.add(b.tk);
    }
    if (b.title.trim().isNotEmpty) {
      final ck = canonicalWaveSongKey(b.artist, b.title);
      if (ck.isNotEmpty && !ck.endsWith('|')) {
        keys.add(ck);
      }
    }
  }
  return (ids, keys);
}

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

final RegExp _waveNonAlnumRe = RegExp(r'[^\p{L}\p{N}]+', unicode: true);
final RegExp _waveDigitsDotRe = RegExp(r'^[0-9.]+$');

const Map<String, String> _cyrToLat = <String, String>{
  'а': 'a', 'б': 'b', 'в': 'v', 'г': 'g', 'д': 'd', 'е': 'e',
  'ж': 'zh', 'з': 'z', 'и': 'i', 'й': 'y', 'к': 'k', 'л': 'l',
  'м': 'm', 'н': 'n', 'о': 'o', 'п': 'p', 'р': 'r', 'с': 's',
  'т': 't', 'у': 'u', 'ф': 'f', 'х': 'kh', 'ц': 'ts', 'ч': 'ch',
  'ш': 'sh', 'щ': 'shch', 'ъ': '', 'ь': '', 'ы': 'y', 'э': 'e',
  'ю': 'yu', 'я': 'ya',
};

const Set<String> _artistJunkTokens = <String>{
  'official', 'audio', 'video', 'music', 'remix', 'live', 'prod',
  'slowed', 'reverb', 'sped up', 'speed up', 'nightcore', 'topic',
  'vevo', 'various artists', 'unknown', 'original', 'explicit',
  'clean', 'full', 'hd', 'hq', 'mp3',
};

String _normWaveText(String s) {
  final low = s.toLowerCase().replaceAll('ё', 'е');
  return low.replaceAll(_waveNonAlnumRe, ' ').trim();
}

String _translitWave(String s) {
  final sb = StringBuffer();
  for (final rune in s.runes) {
    final ch = String.fromCharCode(rune);
    sb.write(_cyrToLat[ch] ?? ch);
  }
  return sb.toString();
}

String _stripArtistNoise(String norm) {
  final s = norm.trim();
  if (s.startsWith('the ') && s.length > 4) {
    return s.substring(4);
  }
  return s;
}

String _primaryArtistRaw(String artist) {
  var s = artist.trim();
  for (final sep in const [
    ',', ';', ' & ', ' feat.', ' feat ', ' ft.', ' ft ', ' featuring ', ' vs.', ' x ', ' × ',
  ]) {
    final i = s.toLowerCase().indexOf(sep);
    if (i > 0) {
      final head = s.substring(0, i).trim();
      if (head.isNotEmpty) s = head;
    }
  }
  return s;
}

String _waveArtistKey(String artist) => _normWaveText(_primaryArtistRaw(artist));

String _waveTitleKey(String title) {
  final sb = StringBuffer();
  var depth = 0;
  for (final rune in title.runes) {
    final ch = String.fromCharCode(rune);
    if (ch == '(' || ch == '[' || ch == '{') {
      depth++;
    } else if (ch == ')' || ch == ']' || ch == '}') {
      if (depth > 0) depth--;
    } else if (depth == 0) {
      sb.write(ch);
    }
  }
  var s = sb.toString();
  for (final sep in const [' feat.', ' feat ', ' ft.', ' ft ', ' featuring ', ' prod.']) {
    final i = s.toLowerCase().indexOf(sep);
    if (i >= 0) s = s.substring(0, i);
  }
  return _normWaveText(s);
}

(String, String)? _extractTitleArtistPrefix(String title) {
  for (final sep in const [' — ', ' – ', ' - ']) {
    final idx = title.indexOf(sep);
    if (idx >= 0) {
      final l = title.substring(0, idx).trim();
      final r = title.substring(idx + sep.length).trim();
      final lChars = l.runes.length;
      if (lChars >= 2 &&
          lChars <= 80 &&
          r.runes.length >= 2 &&
          !_waveDigitsDotRe.hasMatch(l)) {
        return (l, r);
      }
    }
  }
  return null;
}

bool _isArtistJunkToken(String ak) =>
    ak.runes.length < 2 || _artistJunkTokens.contains(ak);

List<String> _splitArtistTokens(String raw) {
  final capped = raw.length > 256 ? raw.substring(0, 256) : raw;
  if (capped.trim().isEmpty) return const [];
  var parts = <String>[capped.toLowerCase()];
  for (final sep in const [
    ',', ';', ' & ', ' feat. ', ' feat ', ' ft. ', ' ft ', ' featuring ',
    ' при уч. ', ' при уч ', ' vs. ', ' vs ', ' x ', ' × ', ' + ', ' / ', ' and ', ' и ',
  ]) {
    final next = <String>[];
    outer:
    for (final p in parts) {
      for (final piece in p.split(sep)) {
        final t = piece.trim();
        if (t.isNotEmpty) {
          next.add(t);
          if (next.length >= 8) break outer;
        }
      }
    }
    parts = next;
    if (parts.isEmpty) break;
  }
  return parts.length > 8 ? parts.sublist(0, 8) : parts;
}

/// Cross-script canonical song key matching Rust `wave_engine::canonical_song_key`
/// (`translit(primary_artist)|translit(clean_title)`) so Cyrillic/Latin and
/// cross-source re-uploads collapse to one stable identity.
String canonicalWaveSongKey(String artist, String title) {
  String ak = '';
  final primary = _waveArtistKey(artist);
  if (primary.isNotEmpty && !_isArtistJunkToken(primary)) {
    final t = _translitWave(primary);
    if (t.isNotEmpty) ak = t;
  }
  if (ak.isEmpty) {
    for (final tok in _splitArtistTokens(artist)) {
      final cleaned = _normWaveText(_stripArtistNoise(_normWaveText(tok)));
      if (cleaned.isEmpty || _isArtistJunkToken(cleaned)) continue;
      final t = _translitWave(cleaned);
      if (t.isNotEmpty) {
        ak = t;
        break;
      }
    }
  }
  if (ak.isEmpty) {
    final prefix = _extractTitleArtistPrefix(title);
    if (prefix != null) {
      for (final tok in _splitArtistTokens(prefix.$1)) {
        final cleaned = _normWaveText(_stripArtistNoise(_normWaveText(tok)));
        if (cleaned.isEmpty || _isArtistJunkToken(cleaned)) continue;
        final t = _translitWave(cleaned);
        if (t.isNotEmpty) {
          ak = t;
          break;
        }
      }
    }
  }
  if (ak.isEmpty) {
    ak = _translitWave(primary);
  }
  final prefix = _extractTitleArtistPrefix(title);
  final stripped = prefix != null ? prefix.$2 : title;
  var tk = _translitWave(_waveTitleKey(stripped));
  if (tk.isEmpty) {
    tk = _translitWave(_waveTitleKey(title));
  }
  return '$ak|$tk';
}

/// Computes the server-compatible track-ban key (`canonicalWaveSongKey` when
/// title is non-empty, or `id:<source>:<id>` otherwise).
String waveTrackBanKeyFor(String source, String id, String artist, String title) {
  final ck = canonicalWaveSongKey(artist, title);
  final sep = ck.indexOf('|');
  final hasTitle = sep >= 0 && sep + 1 < ck.length;
  if (hasTitle) return ck;
  return 'id:$source:$id';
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
  if (liked) {
    audio.notifyRadioTrackLiked(t);
  }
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

/// Permanently hides a single track [t] from «Моя волна» without penalizing
/// its artist (`skipped_artists` / artist taste score stays untouched).
Future<void> banWaveTrack(Track t) async {
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  try {
    audio.suppressFinalizeFor(t);
  } catch (_) {}
  try {
    await notInterested(source: t.source, id: t.id);
  } catch (_) {}
  scheduleSync();

  final tk = waveTrackBanKeyFor(t.source, t.id, t.artist, t.title);
  final optimistic = WaveTrackBanEntry(
    tk: tk,
    source: t.source,
    id: t.id,
    title: t.title,
    artist: t.artist,
  );
  final nextLocal = <WaveTrackBanEntry>[
    optimistic,
    for (final existing in waveTrackBans.value)
      if (existing.tk != tk &&
          !(existing.source == t.source && existing.id == t.id))
        existing,
  ];
  waveTrackBans.value = nextLocal;
  unawaited(_persistWaveTrackBans(nextLocal));
  _pruneBannedTracksFromQueue([optimistic]);

  if (!Api.instance.signedIn && debugWaveBanTrackOverride == null) return;
  final payload = <String, dynamic>{
    'source': t.source,
    'id': t.id,
    'title': t.title,
    'artist': t.artist,
    'tk': tk,
    'unban': false,
  };
  try {
    final r = debugWaveBanTrackOverride != null
        ? await debugWaveBanTrackOverride!(payload)
        : await Api.instance.post('/api/music/wave/ban-track', payload);
    if (Api.instance.sessionGeneration != startGen ||
        _smartWaveResetEpoch != startEpoch) {
      return;
    }
    if (r['track_bans'] is List) {
      final parsed = _parseTrackBans(r['track_bans'] as List);
      waveTrackBans.value = parsed;
      unawaited(_persistWaveTrackBans(parsed));
      _pruneBannedTracksFromQueue(parsed);
    }
  } catch (_) {}
}

/// Restores a previously hidden track [b] back into «Моя волна», removing it
/// from both server `wave_track_bans` and local `nope` sync doc.
Future<void> unbanWaveTrack(WaveTrackBanEntry b) async {
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  final nextLocal = <WaveTrackBanEntry>[
    for (final existing in waveTrackBans.value)
      if (!((b.tk.isNotEmpty && existing.tk == b.tk) ||
          (b.source.isNotEmpty &&
              b.id.isNotEmpty &&
              existing.source == b.source &&
              existing.id == b.id)))
        existing,
  ];
  waveTrackBans.value = nextLocal;
  unawaited(_persistWaveTrackBans(nextLocal));

  if (b.source.isNotEmpty && b.id.isNotEmpty) {
    final targetKey = '${b.source}:${b.id}';
    try {
      final raw = await syncExport(key: 'nope');
      final lines = raw
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty && l != targetKey)
          .toList();
      await syncImport(key: 'nope', value: lines.join('\n'));
      scheduleSync();
    } catch (_) {}
  }

  if (!Api.instance.signedIn && debugWaveBanTrackOverride == null) return;
  final payload = <String, dynamic>{
    if (b.tk.isNotEmpty) 'tk': b.tk,
    if (b.source.isNotEmpty) 'source': b.source,
    if (b.id.isNotEmpty) 'id': b.id,
    'title': b.title,
    'artist': b.artist,
    'unban': true,
  };
  final r = debugWaveBanTrackOverride != null
      ? await debugWaveBanTrackOverride!(payload)
      : await Api.instance.post('/api/music/wave/ban-track', payload);
  if (Api.instance.sessionGeneration != startGen ||
      _smartWaveResetEpoch != startEpoch) {
    return;
  }
  if (r['track_bans'] is List) {
    final parsed = _parseTrackBans(r['track_bans'] as List);
    waveTrackBans.value = parsed;
    unawaited(_persistWaveTrackBans(parsed));
  }
}

/// Permanently hides [artist] from «Моя волна» on the account server.
Future<void> banWaveArtist(String artist, {String? ak}) async {
  if (!Api.instance.signedIn && debugWaveBanArtistOverride == null) return;
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  final targetNorm = _primaryArtistNorm(artist);
  if (targetNorm.isEmpty && (ak == null || ak.isEmpty)) return;
  if (targetNorm.isNotEmpty) {
    try {
      audio.suppressFinalizeWhere((t) => _primaryArtistNorm(t.artist) == targetNorm);
    } catch (_) {}
  }
  bool inWave = false;
  try {
    inWave = audio.isWave;
  } catch (_) {}
  WaveFeedback.note('', '', '', artist, 'ban', inWave: inWave);
  recordWaveOutcome('ban', inWave: inWave);
  final payload = <String, dynamic>{
    'artist': artist,
    if (ak != null && ak.isNotEmpty) 'ak': ak,
    'unban': false,
  };
  final r = debugWaveBanArtistOverride != null
      ? await debugWaveBanArtistOverride!(payload)
      : await Api.instance.post('/api/music/wave/ban', payload);
  if (Api.instance.sessionGeneration != startGen ||
      _smartWaveResetEpoch != startEpoch) {
    return;
  }
  if (r['bans'] is List) {
    waveBans.value = _parseBans(r['bans'] as List);
  }
  if (targetNorm.isNotEmpty) {
    try {
      if (audio.isWave) {
        await audio.removeUpcomingWhere((t) => _primaryArtistNorm(t.artist) == targetNorm);
      } else {
        audio.removePendingWhere((t) => _primaryArtistNorm(t.artist) == targetNorm);
      }
    } catch (_) {}
  }
}

/// Removes an artist ban from «Моя волна».
Future<void> unbanWaveArtist(String ak, {String artist = ''}) async {
  if (!Api.instance.signedIn && debugWaveBanArtistOverride == null) return;
  final startGen = Api.instance.sessionGeneration;
  final startEpoch = _smartWaveResetEpoch;
  final payload = <String, dynamic>{
    'artist': artist,
    'ak': ak,
    'unban': true,
  };
  final r = debugWaveBanArtistOverride != null
      ? await debugWaveBanArtistOverride!(payload)
      : await Api.instance.post('/api/music/wave/ban', payload);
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
  if (debugFetchWaveArtistSuggestionsOverride != null) {
    return debugFetchWaveArtistSuggestionsOverride!(query: query, limit: limit);
  }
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

bool _isBannedInWave(
  Track t,
  Set<String> nopeSet,
  Set<String> bannedNorms, {
  Set<String>? bannedTrackIds,
  Set<String>? bannedTrackKeys,
}) {
  final exactId = '${t.source}:${t.id}';
  if (nopeSet.contains(exactId)) return true;
  final ids = bannedTrackIds ?? _collectBannedTrackSets(waveTrackBans.value).$1;
  final keys = bannedTrackKeys ?? _collectBannedTrackSets(waveTrackBans.value).$2;
  if (ids.contains(exactId) || keys.contains('id:$exactId')) return true;
  if (keys.isNotEmpty) {
    final ck = canonicalWaveSongKey(t.artist, t.title);
    if (ck.isNotEmpty && keys.contains(ck)) return true;
  }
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
  waveTrackBans.value = const [];
  waveDirectionChanged.value = false;
  try {
    await setSetting(key: 'wave_cache_v1', value: '');
  } catch (_) {}
  try {
    await setSetting(key: _waveTrackBansSettingKey, value: '');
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
    final (bannedTrackIds, bannedTrackKeys) = _collectBannedTrackSets(waveTrackBans.value);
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
      // Seeded radio must stay strictly anchored to the requested seed — never
      // mix recent listens, favorites, or followed artists from other genres.
      if (seed.id.isNotEmpty) {
        seeds.add((seed.source, seed.id));
      }
    } else {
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
            if (_isBannedInWave(
              t,
              nopeSet,
              bannedNorms,
              bannedTrackIds: bannedTrackIds,
              bannedTrackKeys: bannedTrackKeys,
            )) {
              continue;
            }
            final norm = _primaryArtistNorm(t.artist);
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

  final (bannedTrackIds, bannedTrackKeys) = _collectBannedTrackSets(waveTrackBans.value);
  final out = <Map<String, dynamic>>[];
  final seenOut = <String>{};
  for (final t in pool) {
    final key = '${t.source}:${t.id}';
    if (heard.contains(key) ||
        _isBannedInWave(
          t,
          nopeSet,
          bannedNorms,
          bannedTrackIds: bannedTrackIds,
          bannedTrackKeys: bannedTrackKeys,
        )) {
      continue;
    }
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
  // Seeded requests must stay stateless so previous radio/wave styles never bleed in.
  final effectiveStateless = stateless || seed != null;
  if (!effectiveStateless) {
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
  // except in stateless/seeded mode where live session feedback must stay untouched.
  List<Map<String, dynamic>> feedbackBatch = const [];
  if (!effectiveStateless) {
    _waveFeedbackTimer?.cancel();
    feedbackBatch = WaveFeedback.claim();
  }
  try {
    final (recent, heardLog) = await waveContext(40);
    if (!stillValid()) return const <Track>[];
    final effectiveRecent = seed != null ? const <Map<String, dynamic>>[] : recent;
    // Prioritize active player queue, disliked tracks, and NEWEST listens first
    // so `.take(400)` never drops currently queued tracks or recent listens.
    final (initialBannedIds, _) = _collectBannedTrackSets(waveTrackBans.value);
    final heard = <String>{
      for (final t in audio.tracks.reversed) '${t.source}:${t.id}',
      for (final t in audio.queueFromWindow) '${t.source}:${t.id}',
      ...nopeSet,
      ...initialBannedIds,
      ...heardLog.reversed,
    };
    // Only count explicit dislikes or skips that actually happened inside wave mode
    // so quick previews in Search/Playlists don't trigger wave direction changes.
    final skippedArtists = effectiveStateless
        ? const <String>[]
        : <String>[
            for (final e in feedbackBatch)
              if ((e['outcome'] == 'dislike' || (e['outcome'] == 'skip' && e['in_wave'] == true)) &&
                  (e['artist'] as String? ?? '').isNotEmpty)
                e['artist'] as String,
          ];
    final effectiveMood = (moodOverride ?? (effectiveStateless ? 0 : waveMood.value)).clamp(0, 4);
    final effectiveChar = (characterOverride ?? (moodOverride != null || effectiveStateless ? 0 : waveCharacter.value)).clamp(0, 4);
    final allowLocalCandidates =
        (genreOverride == null || genreOverride.isEmpty) && eraOverride == null && !freshOnly;
    final clientCandidates = allowLocalCandidates
        ? await _gatherLocalWaveCandidates(
            recent: effectiveRecent,
            heard: heard,
            nopeSet: nopeSet,
            bannedNorms: bannedNorms,
            seed: seed,
          )
        : const <Map<String, dynamic>>[];
    if (!stillValid()) return const <Track>[];
    final r = await Api.instance.post('/api/music/wave', {
      'recent': effectiveRecent,
      'heard': heard.take(400).toList(),
      'skipped_artists': skippedArtists,
      'feedback': feedbackBatch,
      'character': effectiveChar,
      'mood': effectiveMood,
      'duration_filter': waveDurationFilter.value,
      if (effectiveStateless) 'stateless': true,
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
    if (!effectiveStateless) {
      WaveFeedback.consume(feedbackBatch);
      _applyWaveMeta(r);
    }
    final refreshedBanned = <String>{
      ...bannedNorms,
      for (final b in waveBans.value)
        if (_primaryArtistNorm(b.name).isNotEmpty) _primaryArtistNorm(b.name),
    };
    final (refreshedTrackIds, refreshedTrackKeys) =
        _collectBannedTrackSets(waveTrackBans.value);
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
          !_isBannedInWave(
            t,
            nopeSet,
            refreshedBanned,
            bannedTrackIds: refreshedTrackIds,
            bannedTrackKeys: refreshedTrackKeys,
          ) &&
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
    if (!effectiveStateless) {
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
    if (!effectiveStateless && stillValid()) {
      WaveFeedback.release(feedbackBatch);
    }
    return stillValid() ? localFallback() : const <Track>[];
  }
}

final RegExp _kCatalogTrackIdRe = RegExp(r'^[a-z]{2}:[A-Za-z0-9_:-]{1,96}$');

/// Validates deterministic `source == 'catalog'` track IDs (`dz:<id>`, `it:<id>`,
/// `ym:<id>`, `sp:<id>`, `cu:<aid>:<idx>`, `yt:<bid>:<idx>`).
bool isValidCatalogTrackId(String id) => _kCatalogTrackIdRe.hasMatch(id.trim());

/// A server track → a playable one: web plays via the server's stream proxy,
/// mobile via the local core's proxy while preserving server `durationSec`.
Future<Track?> trackFromServerJson(Map<String, dynamic> j) async {
  final source = (j['source'] as String? ?? '').trim();
  final id = (j['id'] as String? ?? '').trim();
  if (source.isEmpty || id.isEmpty) return null;
  if (source == 'catalog' && !isValidCatalogTrackId(id)) return null;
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
    final res = await trackFromLink(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
    );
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
    if (source == 'catalog' && isValidCatalogTrackId(id)) {
      final ticket = Api.instance.streamTicket ?? '';
      return Track(
        source: 'catalog',
        id: id,
        title: title,
        artist: artist,
        artwork: sanitizeRemoteArtUrl(artwork),
        durationSec: dur > 0 ? dur : 0.0,
        url: Uri.parse('$apiBase/api/music/stream')
            .replace(queryParameters: {
          'source': 'catalog',
          'id': id,
          if (ticket.isNotEmpty) 't': ticket,
          if (title.isNotEmpty) 'title': title,
          if (artist.isNotEmpty) 'artist': artist,
          if (dur > 0) 'dur': dur.toString(),
        })
            .toString(),
      );
    }
    return null;
  }
}
