// Poly Music Year in Review 2026 — aggregates ALL stats already collected
// across the app (`stats`, `topArtists`, `favorites`, `playlists`, `followed`,
// `listen_log_v1`, `listen_history_v1`, `listen_buckets_v1`, and `year_stats_v1`)
// and controls the automatic Dec 31 release window.
import 'dart:convert';
import 'dart:math' as math;

import 'api.dart' show Api;
import 'history.dart' show listenHistory;
import 'i18n.dart' show appLang, tr;
import 'listen_buckets.dart' show listenBuckets;
import 'listen_sync.dart' show listenLogSettingKey, readYearStatsArchive;
import 'music_folder.dart' show isPlaceholderArtistName, isPlaceholderOfflineTrack;
import 'src/rust/api/core.dart' show Track, trackFromLink;
import 'src/rust/api/library.dart'
    show
        FollowedArtist,
        PlaylistInfo,
        Stats,
        favorites,
        followed,
        getSetting,
        playlists,
        setSetting,
        stats,
        topArtists;

const int kYearReviewYear = 2026;
const String kYearReviewSeenKey = 'year_review_2026_seen_v1';

/// Returns true during the public Year in Review holiday window:
/// **Dec 31, 2026 00:00 — Jan 15, 2027 23:59** (local time).
bool isYearReviewWindowOpen([DateTime? now]) {
  final t = now ?? DateTime.now();
  final start = DateTime(kYearReviewYear, 12, 31, 0, 0, 0);
  final end = DateTime(kYearReviewYear + 1, 1, 15, 23, 59, 59);
  return !t.isBefore(start) && !t.isAfter(end);
}

/// Public banner visibility (Dec 31 – Jan 15 for all users).
bool shouldShowPublicYearReviewBanner([DateTime? now]) =>
    isYearReviewWindowOpen(now);

/// Preview access in Settings: available to everyone during Dec 31 – Jan 15,
/// and available early to tester accounts so the owner/testers can inspect and
/// polish it ahead of New Year's Eve.
bool canOpenYearReview({DateTime? now, bool? isTesterOverride}) {
  if (isYearReviewWindowOpen(now)) return true;
  final isTester = isTesterOverride ?? (Api.instance.account.value?.tester == true);
  return isTester;
}

Future<bool> hasSeenYearReview2026() async {
  try {
    return (await getSetting(key: kYearReviewSeenKey)) == '1';
  } catch (_) {
    return false;
  }
}

Future<void> markYearReview2026Seen() async {
  try {
    await setSetting(key: kYearReviewSeenKey, value: '1');
  } catch (_) {}
}

class YearReviewArchetype {
  const YearReviewArchetype({
    required this.id,
    required this.titleRu,
    required this.titleEn,
    required this.subtitleRu,
    required this.subtitleEn,
    required this.emoji,
  });

  final String id;
  final String titleRu;
  final String titleEn;
  final String subtitleRu;
  final String subtitleEn;
  final String emoji;

  String get title => appLang.value == 'ru' ? titleRu : titleEn;
  String get subtitle => appLang.value == 'ru' ? subtitleRu : subtitleEn;
}

class YearReviewData {
  const YearReviewData({
    required this.year,
    required this.displayName,
    required this.totalPlays,
    required this.totalHours,
    required this.topArtists,
    required this.topTracks,
    required this.dayParts,
    required this.likesCount,
    required this.playlistsCount,
    required this.followedCount,
    required this.activeDays,
    required this.longestStreakDays,
    required this.peakMonth,
    required this.collageArtworks,
    required this.archetype,
    required this.dominantDayPartIndex,
  });

  final int year;
  final String displayName;
  final int totalPlays;
  final double totalHours;
  final List<(String, int)> topArtists;
  final List<(Track, int)> topTracks;
  /// Shares for [night, morning, day, evening], sum ≈ 1.0, or null if no data.
  final List<double>? dayParts;
  final int likesCount;
  final int playlistsCount;
  final int followedCount;
  final int activeDays;
  final int longestStreakDays;
  /// 1..12, or null if unknown.
  final int? peakMonth;
  final List<String> collageArtworks;
  final YearReviewArchetype archetype;
  /// 0 = night, 1 = morning, 2 = day, 3 = evening, or -1 if unknown.
  final int dominantDayPartIndex;

  bool get hasEnoughData =>
      totalPlays > 0 || totalHours > 0 || topArtists.isNotEmpty || likesCount > 0;

  int get totalMinutes => (totalHours * 60).round();

  double get topArtistSharePct {
    if (topArtists.isEmpty || totalPlays <= 0) return 0;
    return ((topArtists.first.$2 / totalPlays) * 100).clamp(1, 100);
  }
}

/// Computes the longest consecutive-day listening streak from sorted ISO dates (`YYYY-MM-DD`).
int computeLongestStreak(Iterable<String> isoDays) {
  final parsed = <DateTime>[];
  for (final s in isoDays) {
    final parts = s.split('-');
    if (parts.length != 3) continue;
    final y = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    final d = int.tryParse(parts[2]);
    if (y != null && m != null && d != null) {
      parsed.add(DateTime.utc(y, m, d));
    }
  }
  if (parsed.isEmpty) return 0;
  parsed.sort();
  var best = 1;
  var cur = 1;
  for (var i = 1; i < parsed.length; i++) {
    final diff = parsed[i].difference(parsed[i - 1]).inDays;
    if (diff == 0) continue;
    if (diff == 1) {
      cur++;
      if (cur > best) best = cur;
    } else {
      cur = 1;
    }
  }
  return best;
}

/// Picks a personalized musical archetype from the user's real listening stats.
YearReviewArchetype pickYearReviewArchetype({
  required int totalPlays,
  required double totalHours,
  required List<(String, int)> topArtists,
  required List<double>? dayParts,
  required int likesCount,
  required int playlistsCount,
}) {
  final dominant = _dominantPartIndex(dayParts);
  final topShare = (topArtists.isNotEmpty && totalPlays > 0)
      ? topArtists.first.$2 / totalPlays
      : 0.0;

  if (dominant == 0 && (dayParts != null && dayParts[0] >= 0.32)) {
    return const YearReviewArchetype(
      id: 'night_owl',
      titleRu: 'Ночной алхимик',
      titleEn: 'Midnight Alchemist',
      subtitleRu: 'Твои главные треки звучали, когда город уже спал',
      subtitleEn: 'Your favorite tracks came alive after midnight',
      emoji: '🌙',
    );
  }
  if (topShare >= 0.28 && topArtists.isNotEmpty) {
    return const YearReviewArchetype(
      id: 'loyalist',
      titleRu: 'Хранитель репита',
      titleEn: 'Repeat Loyalist',
      subtitleRu: 'Если трек зацепил — ты выжимаешь из него каждую эмоцию',
      subtitleEn: 'When a sound hits right, you play it on endless repeat',
      emoji: '🔁',
    );
  }
  if (playlistsCount >= 5 || likesCount >= 80) {
    return const YearReviewArchetype(
      id: 'curator',
      titleRu: 'Архитектор плейлистов',
      titleEn: 'Playlist Architect',
      subtitleRu: 'У тебя собрана коллекция на любое настроение и сезон',
      subtitleEn: 'You built a curated soundtrack for every mood and season',
      emoji: '🎛️',
    );
  }
  if (totalHours >= 40 || totalPlays >= 600) {
    return const YearReviewArchetype(
      id: 'audiophile',
      titleRu: 'Сердце ритма',
      titleEn: 'Pulse of Rhythm',
      subtitleRu: 'Музыка была рядом почти каждый день этого года',
      subtitleEn: 'Music stayed by your side almost every single day this year',
      emoji: '⚡',
    );
  }
  if (dominant == 1) {
    return const YearReviewArchetype(
      id: 'sunrise',
      titleRu: 'Утренний драйв',
      titleEn: 'Morning Spark',
      subtitleRu: 'Твой день начинается с правильного бита и свежего звука',
      subtitleEn: 'You start your mornings with fresh beats and energy',
      emoji: '☀️',
    );
  }
  return const YearReviewArchetype(
    id: 'explorer',
    titleRu: 'Музыкальный странник',
    titleEn: 'Sound Explorer',
    subtitleRu: 'Ты свободно смешиваешь жанры, артистов и неожиданные находки',
    subtitleEn: 'You roam freely across genres, artists, and hidden gems',
    emoji: '✨',
  );
}

int _dominantPartIndex(List<double>? parts) {
  if (parts == null || parts.length != 4) return -1;
  var best = -1;
  var bestVal = 0.0;
  for (var i = 0; i < 4; i++) {
    if (parts[i] > bestVal) {
      bestVal = parts[i];
      best = i;
    }
  }
  return bestVal > 0 ? best : -1;
}

String yearReviewMonthName(int month) {
  const ru = [
    'Январь', 'Февраль', 'Март', 'Апрель', 'Май', 'Июнь',
    'Июль', 'Август', 'Сентябрь', 'Октябрь', 'Ноябрь', 'Декабрь',
  ];
  const en = [
    'January', 'February', 'March', 'April', 'May', 'June',
    'July', 'August', 'September', 'October', 'November', 'December',
  ];
  final idx = (month - 1).clamp(0, 11);
  return appLang.value == 'ru' ? ru[idx] : en[idx];
}

String yearReviewDayPartLabel(int idx) => switch (idx) {
      0 => tr('Ночь'),
      1 => tr('Утро'),
      2 => tr('День'),
      3 => tr('Вечер'),
      _ => tr('Весь день'),
    };

/// Loads and aggregates all available 2026 statistics for the signed-in user.
Future<YearReviewData> loadYearReviewData({int year = kYearReviewYear}) async {
  final acc = Api.instance.account.value;
  final displayName = acc?.title ?? 'Poly Music';

  Stats? st;
  try {
    st = await stats();
  } catch (_) {}
  var coreTopArtists = <(String, int)>[];
  try {
    coreTopArtists = await topArtists(limit: 12);
  } catch (_) {}
  var favs = <Track>[];
  try {
    favs = await favorites();
  } catch (_) {}
  var pls = <PlaylistInfo>[];
  try {
    pls = await playlists();
  } catch (_) {}
  var flw = <FollowedArtist>[];
  try {
    flw = await followed();
  } catch (_) {}
  List<double>? bucketParts;
  try {
    final (_, parts) = await listenBuckets();
    bucketParts = parts;
  } catch (_) {}
  final archiveRoot = await readYearStatsArchive();
  final yEntry = archiveRoot['$year'] is Map
      ? Map<String, dynamic>.from(archiveRoot['$year'] as Map)
      : <String, dynamic>{};

  // Merge artists: Rust synced stats + 2026 archive (never include provider stubs)
  final artistCounts = <String, int>{};
  for (final (name, count) in coreTopArtists) {
    final clean = name.trim();
    if (isPlaceholderArtistName(clean) || count <= 0) continue;
    artistCounts[clean] = math.max(artistCounts[clean] ?? 0, count);
  }
  if (yEntry['artists'] is Map) {
    (yEntry['artists'] as Map).forEach((k, v) {
      if (k is String && !isPlaceholderArtistName(k) && v is num && v.toInt() > 0) {
        final clean = k.trim();
        artistCounts[clean] = math.max(artistCounts[clean] ?? 0, v.toInt());
      }
    });
  }
  final mergedArtists = artistCounts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final finalArtists = [for (final e in mergedArtists.take(8)) (e.key, e.value)];

  final archivePlays = (yEntry['plays'] as num?)?.toInt() ?? 0;
  final archiveHours = ((yEntry['sec'] as num?)?.toDouble() ?? 0.0) / 3600.0;
  final totalPlays = math.max(st?.plays ?? 0, archivePlays);
  final totalHours = math.max(st?.hours ?? 0.0, archiveHours);

  // Build top tracks from: (1) year_stats_v1, (2) listen_log_v1, (3) listenHistory, (4) favorites
  final trackMap = <String, (Map<String, dynamic>, int)>{};
  if (yEntry['tracks'] is Map) {
    (yEntry['tracks'] as Map).forEach((k, v) {
      if (v is Map) {
        final m = Map<String, dynamic>.from(v);
        if (isPlaceholderOfflineTrack((m['t'] as String?) ?? '', (m['a'] as String?) ?? '')) return;
        final n = (m['n'] as num?)?.toInt() ?? 1;
        trackMap['$k'] = (m, n);
      }
    });
  }
  try {
    final rawLog = await getSetting(key: listenLogSettingKey);
    if (rawLog != null && rawLog.isNotEmpty) {
      final list = jsonDecode(rawLog) as List;
      final logCounts = <String, (Map<String, dynamic>, int)>{};
      for (final item in list) {
        if (item is! Map) continue;
        final m = Map<String, dynamic>.from(item);
        if (isPlaceholderOfflineTrack((m['t'] as String?) ?? '', (m['a'] as String?) ?? '')) continue;
        final key = '${m['s'] ?? ''}:${m['i'] ?? ''}';
        if (key == ':') continue;
        final prev = logCounts[key];
        logCounts[key] = (m, (prev?.$2 ?? 0) + 1);
      }
      logCounts.forEach((k, v) {
        final existing = trackMap[k];
        if (existing == null || v.$2 > existing.$2) {
          trackMap[k] = v;
        }
      });
    }
  } catch (_) {}

  final sortedRawTracks = trackMap.values.toList()
    ..sort((a, b) => b.$2.compareTo(a.$2));
  final topTracks = <(Track, int)>[];
  for (final (m, n) in sortedRawTracks.take(8)) {
    try {
      final t = await trackFromLink(
        source: (m['s'] as String?) ?? 'soundcloud',
        id: (m['i'] as String?) ?? '',
        title: (m['t'] as String?) ?? '',
        artist: (m['a'] as String?) ?? '',
        artwork: m['w'] as String?,
      );
      if (t.title.isNotEmpty) topTracks.add((t, n));
    } catch (_) {}
  }

  // Fallback to listening history or favorite tracks matching top artists if track log is still sparse
  if (topTracks.length < 5) {
    final seen = {for (final (t, _) in topTracks) '${t.source}:${t.id}'};
    final hist = await listenHistory().catchError((_) => <(Track, DateTime)>[]);
    for (final (t, _) in hist) {
      if (topTracks.length >= 6) break;
      final k = '${t.source}:${t.id}';
      if (seen.add(k)) topTracks.add((t, 1));
    }
    if (topTracks.length < 5 && favs.isNotEmpty) {
      final topLower = {for (final a in finalArtists.take(5)) a.$1.toLowerCase()};
      final orderedFavs = [
        ...favs.where((t) => topLower.contains(t.artist.trim().toLowerCase())),
        ...favs.where((t) => !topLower.contains(t.artist.trim().toLowerCase())),
      ];
      for (final t in orderedFavs) {
        if (topTracks.length >= 6) break;
        final k = '${t.source}:${t.id}';
        if (seen.add(k)) topTracks.add((t, 1));
      }
    }
  }

  // Active days, streak, and peak month
  final daySet = <String>{
    for (final d in (yEntry['days'] as List? ?? const []))
      if (d is String && d.isNotEmpty) d,
  };
  final monthCounts = <int, int>{};
  if (yEntry['months'] is Map) {
    (yEntry['months'] as Map).forEach((k, v) {
      final m = int.tryParse('$k');
      if (m != null && m >= 1 && m <= 12 && v is num && v.toInt() > 0) {
        monthCounts[m] = v.toInt();
      }
    });
  }
  int? peakMonth;
  var peakMonthVal = 0;
  monthCounts.forEach((m, c) {
    if (c > peakMonthVal) {
      peakMonthVal = c;
      peakMonth = m;
    }
  });
  final streak = computeLongestStreak(daySet);

  // Collage artworks (up to 4 unique covers)
  final artworks = <String>[];
  void addArt(String? url) {
    if (url == null || url.isEmpty || artworks.length >= 4) return;
    if (!artworks.contains(url)) artworks.add(url);
  }
  for (final (t, _) in topTracks) {
    addArt(t.artwork);
  }
  for (final t in favs) {
    addArt(t.artwork);
  }

  final archetype = pickYearReviewArchetype(
    totalPlays: totalPlays,
    totalHours: totalHours,
    topArtists: finalArtists,
    dayParts: bucketParts,
    likesCount: favs.length,
    playlistsCount: pls.length,
  );

  return YearReviewData(
    year: year,
    displayName: displayName,
    totalPlays: totalPlays,
    totalHours: totalHours,
    topArtists: finalArtists,
    topTracks: topTracks.take(5).toList(),
    dayParts: bucketParts,
    likesCount: favs.length,
    playlistsCount: pls.length,
    followedCount: flw.length,
    activeDays: daySet.length,
    longestStreakDays: streak,
    peakMonth: peakMonth,
    collageArtworks: artworks,
    archetype: archetype,
    dominantDayPartIndex: _dominantPartIndex(bucketParts),
  );
}
