// Cross-device sync of listening history, 35-day week log, time-of-day buckets,
// and compact 2026 Year-in-Review stats via the existing server sync key `settings`.
import 'dart:convert';

import 'src/rust/api/core.dart' show Track;
import 'src/rust/api/library.dart' show getSetting, setSetting;

const String listenHistorySettingKey = 'listen_history_v1';
const String listenLogSettingKey = 'listen_log_v1';
const String listenBucketsSettingKey = 'listen_buckets_v1';
const String yearStatsSettingKey = 'year_stats_v1';

const int _maxLogEntries = 1200;
const int _maxHistoryEntries = 300;
const int _maxYearTracks = 60;
const int _maxYearArtists = 40;

String _isoDay(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// Records a counted listen into the compact per-year archive (`year_stats_v1`)
/// so Year in Review accumulates exact top tracks, active days, and months.
Future<void> recordYearListen(Track t, {DateTime? at}) async {
  if (!const {'soundcloud', 'youtube', 'bandcamp', 'spotify'}.contains(t.source)) return;
  final now = at ?? DateTime.now();
  final yKey = '${now.year}';
  final root = await _readJsonMap(yearStatsSettingKey);
  final y = _readYearEntry(root[yKey]);

  final dur = t.durationSec > 0 ? t.durationSec : 180.0;
  y['plays'] = ((y['plays'] as num?)?.toInt() ?? 0) + 1;
  y['sec'] = ((y['sec'] as num?)?.toDouble() ?? 0.0) + dur;

  final days = <String>{
    for (final d in (y['days'] as List? ?? const []))
      if (d is String && d.isNotEmpty) d,
    _isoDay(now),
  }.toList()
    ..sort();
  y['days'] = days;

  final months = Map<String, dynamic>.from(y['months'] as Map? ?? const {});
  final mKey = '${now.month}';
  months[mKey] = ((months[mKey] as num?)?.toInt() ?? 0) + 1;
  y['months'] = months;

  final artist = t.artist.trim();
  if (artist.isNotEmpty) {
    final artists = Map<String, dynamic>.from(y['artists'] as Map? ?? const {});
    artists[artist] = ((artists[artist] as num?)?.toInt() ?? 0) + 1;
    y['artists'] = _trimTopMap(artists, _maxYearArtists);
  }

  final tracks = Map<String, dynamic>.from(y['tracks'] as Map? ?? const {});
  final tk = '${t.source}:${t.id}';
  final prev = tracks[tk] is Map ? Map<String, dynamic>.from(tracks[tk] as Map) : <String, dynamic>{};
  tracks[tk] = {
    's': t.source,
    'i': t.id,
    't': t.title,
    'a': t.artist,
    if (t.artwork != null && t.artwork!.isNotEmpty) 'w': t.artwork,
    'd': dur,
    'n': ((prev['n'] as num?)?.toInt() ?? 0) + 1,
  };
  y['tracks'] = _trimTopTrackMap(tracks, _maxYearTracks);

  root[yKey] = y;
  await setSetting(key: yearStatsSettingKey, value: jsonEncode(root));
}

Future<Map<String, dynamic>> readYearStatsArchive() =>
    _readJsonMap(yearStatsSettingKey);

Future<Map<String, dynamic>> _readJsonMap(String key) async {
  try {
    final raw = await getSetting(key: key);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  } catch (_) {}
  return <String, dynamic>{};
}

Future<List<Map<String, dynamic>>> _readJsonList(String key) async {
  try {
    final raw = await getSetting(key: key);
    if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return [
        for (final item in decoded)
          if (item is Map) Map<String, dynamic>.from(item),
      ];
    }
  } catch (_) {}
  return <Map<String, dynamic>>[];
}

Map<String, dynamic> _readYearEntry(Object? raw) {
  if (raw is Map) return Map<String, dynamic>.from(raw);
  return <String, dynamic>{};
}

Map<String, dynamic> _trimTopMap(Map<String, dynamic> m, int limit) {
  if (m.length <= limit) return m;
  final entries = m.entries.toList()
    ..sort((a, b) => ((b.value as num?)?.toInt() ?? 0).compareTo((a.value as num?)?.toInt() ?? 0));
  return {for (final e in entries.take(limit)) e.key: e.value};
}

Map<String, dynamic> _trimTopTrackMap(Map<String, dynamic> m, int limit) {
  if (m.length <= limit) return m;
  final entries = m.entries.toList()
    ..sort((a, b) {
      final an = (a.value is Map ? ((a.value as Map)['n'] as num?)?.toInt() : 0) ?? 0;
      final bn = (b.value is Map ? ((b.value as Map)['n'] as num?)?.toInt() : 0) ?? 0;
      return bn.compareTo(an);
    });
  return {for (final e in entries.take(limit)) e.key: e.value};
}

bool _isEmptyBuckets(Map<String, dynamic> b) {
  final days = b['days'];
  final parts = b['parts'];
  final hasDays = days is Map && days.isNotEmpty;
  final hasParts = parts is List && parts.any((v) => v is num && v > 0);
  return !hasDays && !hasParts;
}

/// Exports local listening history, 35-day week log, time-of-day buckets, and
/// year archive as one canonical JSON string for sync key `settings`.
/// Returns empty string `''` when all listening stores are empty.
Future<String> exportListeningBundle() async {
  final log = await _readJsonList(listenLogSettingKey);
  final hist = await _readJsonList(listenHistorySettingKey);
  final buckets = await _readJsonMap(listenBucketsSettingKey);
  final year = await _readJsonMap(yearStatsSettingKey);
  if (log.isEmpty && hist.isEmpty && _isEmptyBuckets(buckets) && year.isEmpty) {
    return '';
  }
  final payload = <String, dynamic>{
    'v': 1,
    if (log.isNotEmpty) 'log': log.length > _maxLogEntries ? log.sublist(log.length - _maxLogEntries) : log,
    if (hist.isNotEmpty) 'hist': hist.length > _maxHistoryEntries ? hist.sublist(0, _maxHistoryEntries) : hist,
    if (!_isEmptyBuckets(buckets)) 'buckets': buckets,
    if (year.isNotEmpty) 'year': year,
  };
  return jsonEncode(payload);
}

/// Applies a synced listening bundle into local SQLite settings.
Future<void> importListeningBundle(String raw) async {
  if (raw.trim().isEmpty) return;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    final map = Map<String, dynamic>.from(decoded);
    if (map['log'] is List) {
      await setSetting(key: listenLogSettingKey, value: jsonEncode(map['log']));
    }
    if (map['hist'] is List) {
      await setSetting(key: listenHistorySettingKey, value: jsonEncode(map['hist']));
    }
    if (map['buckets'] is Map) {
      await setSetting(key: listenBucketsSettingKey, value: jsonEncode(map['buckets']));
    }
    if (map['year'] is Map) {
      await setSetting(key: yearStatsSettingKey, value: jsonEncode(map['year']));
    }
  } catch (_) {}
}

/// Lossless union/max merge of two listening bundles (`local` + `remote`).
String mergeListeningBundles(String localRaw, String remoteRaw, {DateTime? now}) {
  final a = _parseBundle(localRaw);
  final b = _parseBundle(remoteRaw);
  if (a.isEmpty && b.isEmpty) return '';

  final refNow = now ?? DateTime.now();
  final logCut = refNow.subtract(const Duration(days: 35)).millisecondsSinceEpoch;
  final bucketCut = _isoDay(refNow.subtract(const Duration(days: 14)));

  // 1. Merge 35-day log by (source, id, timestamp)
  final logByKey = <String, Map<String, dynamic>>{};
  for (final src in [a['log'], b['log']]) {
    if (src is! List) continue;
    for (final item in src) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final at = (m['at'] as num?)?.toInt() ?? 0;
      if (at < logCut) continue;
      final k = '${m['s'] ?? ''}:${m['i'] ?? ''}:$at';
      logByKey[k] = m;
    }
  }
  final mergedLog = logByKey.values.toList()
    ..sort((x, y) => ((x['at'] as num?)?.toInt() ?? 0).compareTo((y['at'] as num?)?.toInt() ?? 0));
  final trimmedLog = mergedLog.length > _maxLogEntries
      ? mergedLog.sublist(mergedLog.length - _maxLogEntries)
      : mergedLog;

  // 2. Merge listening history by (source, id), keeping newest timestamp
  final histByKey = <String, Map<String, dynamic>>{};
  for (final src in [a['hist'], b['hist']]) {
    if (src is! List) continue;
    for (final item in src) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final k = '${m['s'] ?? ''}:${m['i'] ?? ''}';
      final at = (m['at'] as num?)?.toInt() ?? 0;
      final prevAt = (histByKey[k]?['at'] as num?)?.toInt() ?? -1;
      if (at >= prevAt) histByKey[k] = m;
    }
  }
  final mergedHist = histByKey.values.toList()
    ..sort((x, y) => ((y['at'] as num?)?.toInt() ?? 0).compareTo((x['at'] as num?)?.toInt() ?? 0));
  final trimmedHist = mergedHist.length > _maxHistoryEntries
      ? mergedHist.sublist(0, _maxHistoryEntries)
      : mergedHist;

  // 3. Merge time buckets (days: max per date; parts: max per 6h quadrant)
  final mergedDays = <String, double>{};
  final mergedParts = <double>[0, 0, 0, 0];
  for (final src in [a['buckets'], b['buckets']]) {
    if (src is! Map) continue;
    final days = src['days'];
    if (days is Map) {
      days.forEach((k, v) {
        if (k is String && k.compareTo(bucketCut) >= 0 && v is num) {
          final prev = mergedDays[k] ?? 0.0;
          if (v.toDouble() > prev) mergedDays[k] = v.toDouble();
        }
      });
    }
    final parts = src['parts'];
    if (parts is List) {
      for (var i = 0; i < 4 && i < parts.length; i++) {
        final v = parts[i];
        if (v is num && v.toDouble() > mergedParts[i]) {
          mergedParts[i] = v.toDouble();
        }
      }
    }
  }
  final mergedBuckets = <String, dynamic>{
    if (mergedDays.isNotEmpty) 'days': mergedDays,
    if (mergedParts.any((v) => v > 0)) 'parts': mergedParts,
  };

  // 4. Merge per-year archives
  final mergedYear = <String, dynamic>{};
  final yearKeys = <String>{
    if (a['year'] is Map) ...(a['year'] as Map).keys.whereType<String>(),
    if (b['year'] is Map) ...(b['year'] as Map).keys.whereType<String>(),
  };
  for (final yk in yearKeys) {
    final ya = a['year'] is Map && (a['year'] as Map)[yk] is Map
        ? Map<String, dynamic>.from((a['year'] as Map)[yk] as Map)
        : <String, dynamic>{};
    final yb = b['year'] is Map && (b['year'] as Map)[yk] is Map
        ? Map<String, dynamic>.from((b['year'] as Map)[yk] as Map)
        : <String, dynamic>{};

    final plays = _maxInt((ya['plays'] as num?)?.toInt() ?? 0, (yb['plays'] as num?)?.toInt() ?? 0);
    final sec = _maxDouble((ya['sec'] as num?)?.toDouble() ?? 0.0, (yb['sec'] as num?)?.toDouble() ?? 0.0);
    final days = <String>{
      for (final d in (ya['days'] as List? ?? const [])) if (d is String) d,
      for (final d in (yb['days'] as List? ?? const [])) if (d is String) d,
    }.toList()
      ..sort();

    final months = <String, int>{};
    for (final src in [ya['months'], yb['months']]) {
      if (src is! Map) continue;
      src.forEach((k, v) {
        if (k is String && v is num) {
          final prev = months[k] ?? 0;
          if (v.toInt() > prev) months[k] = v.toInt();
        }
      });
    }

    final artists = <String, dynamic>{};
    for (final src in [ya['artists'], yb['artists']]) {
      if (src is! Map) continue;
      src.forEach((k, v) {
        if (k is String && v is num) {
          final prev = (artists[k] as num?)?.toInt() ?? 0;
          if (v.toInt() > prev) artists[k] = v.toInt();
        }
      });
    }

    final tracks = <String, dynamic>{};
    for (final src in [ya['tracks'], yb['tracks']]) {
      if (src is! Map) continue;
      src.forEach((k, v) {
        if (k is String && v is Map) {
          final vm = Map<String, dynamic>.from(v);
          final n = (vm['n'] as num?)?.toInt() ?? 0;
          final prevN = (tracks[k] is Map ? ((tracks[k] as Map)['n'] as num?)?.toInt() : -1) ?? -1;
          if (n >= prevN) tracks[k] = vm;
        }
      });
    }

    mergedYear[yk] = {
      'plays': plays,
      'sec': sec,
      if (days.isNotEmpty) 'days': days,
      if (months.isNotEmpty) 'months': months,
      if (artists.isNotEmpty) 'artists': _trimTopMap(artists, _maxYearArtists),
      if (tracks.isNotEmpty) 'tracks': _trimTopTrackMap(tracks, _maxYearTracks),
    };
  }

  if (trimmedLog.isEmpty &&
      trimmedHist.isEmpty &&
      mergedBuckets.isEmpty &&
      mergedYear.isEmpty) {
    return '';
  }

  return jsonEncode({
    'v': 1,
    if (trimmedLog.isNotEmpty) 'log': trimmedLog,
    if (trimmedHist.isNotEmpty) 'hist': trimmedHist,
    if (mergedBuckets.isNotEmpty) 'buckets': mergedBuckets,
    if (mergedYear.isNotEmpty) 'year': mergedYear,
  });
}

Map<String, dynamic> _parseBundle(String raw) {
  if (raw.trim().isEmpty) return const {};
  try {
    final d = jsonDecode(raw);
    if (d is Map) return Map<String, dynamic>.from(d);
  } catch (_) {}
  return const {};
}

int _maxInt(int a, int b) => a >= b ? a : b;
double _maxDouble(double a, double b) => a >= b ? a : b;
