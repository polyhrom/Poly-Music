// Listening time by day (last 14 days kept) and by part of day, for the profile charts.
// Stored next to the Rust stats as one JSON setting; recorded on the same real listens.
import 'dart:convert';

import 'src/rust/api/library.dart';

const _key = 'listen_buckets_v1';

String _day(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

Future<Map<String, dynamic>> _load() async {
  try {
    return jsonDecode(await getSetting(key: _key) ?? '') as Map<String, dynamic>;
  } catch (_) {
    return {};
  }
}

/// A real listen of [seconds] just ended.
Future<void> recordListenTime(double seconds) async {
  final now = DateTime.now();
  final j = await _load();
  final days = Map<String, dynamic>.from(j['days'] as Map? ?? {});
  final k = _day(now);
  days[k] = ((days[k] as num?) ?? 0) + seconds;
  final oldest = _day(now.subtract(const Duration(days: 14)));
  days.removeWhere((d, _) => d.compareTo(oldest) < 0);
  final parts = [for (final v in (j['parts'] as List? ?? const [0, 0, 0, 0])) (v as num).toDouble()];
  while (parts.length < 4) {
    parts.add(0);
  }
  parts[now.hour ~/ 6] += seconds;
  await setSetting(key: _key, value: jsonEncode({'days': days, 'parts': parts}));
}

/// Hours on each of the last 7 days (oldest first, today last) and the share of
/// listening per part of day (night, morning, day, evening); nulls before any data.
Future<(List<double>?, List<double>?)> listenBuckets() async {
  final j = await _load();
  final days = j['days'] as Map? ?? {};
  if (days.isEmpty) return (null, null);
  final now = DateTime.now();
  final week = [
    for (var i = 6; i >= 0; i--) (((days[_day(now.subtract(Duration(days: i)))] as num?) ?? 0) / 3600).toDouble()
  ];
  final parts = [for (final v in (j['parts'] as List? ?? const [])) (v as num).toDouble()];
  final total = parts.fold<double>(0, (a, b) => a + b);
  return (week, parts.length == 4 && total > 0 ? [for (final p in parts) p / total] : null);
}
