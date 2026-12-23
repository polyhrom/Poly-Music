// Listening history: every counted listen (the same 30 s rule as the stats), newest
// first, at most [_cap]. Stored as JSON in the engine settings; the player URL is
// rebuilt on load because the local proxy's port changes between runs.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import 'confirm_dialog.dart';
import 'i18n.dart';
import 'listen_buckets.dart' show listenBuckets;
import 'listen_sync.dart' show recordYearListen;
import 'main.dart' show audio, TrackGroup, MiniPlayer;
import 'music_folder.dart' show isPlaceholderArtistName, isPlaceholderOfflineTrack;
import 'selection.dart';
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'sync.dart' show scheduleSync;

const _key = 'listen_history_v1';
const _logKey = 'listen_log_v1'; // every listen of the last 35 days, for «Твоя неделя»
const _cap = 300;
final historyVersion = ValueNotifier(0);

Future<List<Map<String, dynamic>>> _raw() async {
  try {
    return (jsonDecode(await getSetting(key: _key) ?? '[]') as List).cast<Map<String, dynamic>>();
  } catch (_) {
    return [];
  }
}

/// A track was really listened to: it moves to the top (one entry per track).
Future<void> recordHistory(Track t) async {
  if (!const {'soundcloud', 'youtube', 'bandcamp', 'spotify'}.contains(t.source)) return;
  if (isPlaceholderOfflineTrack(t.title, t.artist)) return;
  final l = (await _raw())..removeWhere((e) => e['s'] == t.source && e['i'] == t.id);
  l.insert(0, {'s': t.source, 'i': t.id, 't': t.title, 'a': t.artist, 'w': t.artwork, 'd': t.durationSec, 'at': DateTime.now().millisecondsSinceEpoch});
  if (l.length > _cap) l.removeRange(_cap, l.length);
  await setSetting(key: _key, value: jsonEncode(l));
  historyVersion.value++;
  final log = await _rawLog();
  final cut = DateTime.now().subtract(const Duration(days: 35)).millisecondsSinceEpoch;
  log
    ..removeWhere((e) => (e['at'] as int? ?? 0) < cut)
    ..add({'s': t.source, 'i': t.id, 't': t.title, 'a': t.artist, 'w': t.artwork, 'd': t.durationSec, 'at': DateTime.now().millisecondsSinceEpoch});
  await setSetting(key: _logKey, value: jsonEncode(log));
  await recordYearListen(t);
  scheduleSync(const Duration(seconds: 2));
}

Future<List<Map<String, dynamic>>> _rawLog() async {
  try {
    return (jsonDecode(await getSetting(key: _logKey) ?? '[]') as List).cast<Map<String, dynamic>>();
  } catch (_) {
    return [];
  }
}

/// The raw listen log (no network): the smart-wave payload's `recent` (newest
/// first, the last [limit]) and `heard` ("source:id" keys of everything stored).
Future<(List<Map<String, dynamic>> recent, List<String> heard)> waveContext(int limit) async {
  final log = await _rawLog();
  return (
    [
      for (final e in log.reversed.take(limit))
        {
          'source': e['s'] ?? '',
          'id': e['i'] ?? '',
          'title': e['t'] ?? '',
          'artist': e['a'] ?? '',
          'artwork': e['w'],
          'duration_sec': (e['d'] as num?)?.toDouble() ?? 0,
        },
    ],
    [for (final e in log) '${e['s'] ?? ''}:${e['i'] ?? ''}'],
  );
}

/// The last 7 days (today included) against the 7 before.
class WeekData {
  WeekData({
    required this.from,
    required this.to,
    required this.hours,
    required this.prevHours,
    required this.plays,
    required this.days,
    this.dayPlays = const [0, 0, 0, 0, 0, 0, 0],
    this.topArtist,
    required this.topTracks,
    this.isAllTimeFallback = false,
  });
  final DateTime from, to;
  final double hours, prevHours;
  final int plays;
  /// Hours per day, oldest first, today last (7 values).
  final List<double> days;
  /// Plays per day, oldest first, today last (7 values).
  final List<int> dayPlays;
  /// (name, listens this week)
  final (String, int)? topArtist;
  /// Up to 12 (track, listens this week), most played first.
  final List<(Track, int)> topTracks;
  /// True when the local 7-day log was empty (e.g. fresh login on a device)
  /// and we hydrated the summary from the account's synced all-time stats.
  final bool isAllTimeFallback;
}

Future<WeekData> weekSummary() async {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final from = DateTime(today.year, today.month, today.day - 6);
  final prevFrom = DateTime(from.year, from.month, from.day - 7);
  final fromUtc = DateTime.utc(from.year, from.month, from.day);
  final days = List<double>.filled(7, 0);
  final dayPlays = List<int>.filled(7, 0);
  double prev = 0;
  int plays = 0;
  final artists = <String, int>{};
  final tracks = <String, (Map<String, dynamic>, int)>{};
  final rawLog = await _rawLog();
  final cleanLog = <Map<String, dynamic>>[];
  var hadJunk = false;
  for (final e in rawLog) {
    final tTitle = (e['t'] as String? ?? '');
    final tArtist = (e['a'] as String? ?? '');
    if (isPlaceholderOfflineTrack(tTitle, tArtist)) {
      hadJunk = true;
      continue;
    }
    cleanLog.add(e);
    final at = DateTime.fromMillisecondsSinceEpoch(e['at'] as int? ?? 0);
    final h = ((e['d'] as num?)?.toDouble() ?? 0) / 3600;
    if (at.isBefore(prevFrom)) continue;
    if (at.isBefore(from)) {
      prev += h;
      continue;
    }
    final k = DateTime.utc(at.year, at.month, at.day)
        .difference(fromUtc)
        .inDays
        .clamp(0, 6);
    days[k] += h;
    dayPlays[k]++;
    plays++;
    final a = tArtist.trim();
    if (!isPlaceholderArtistName(a)) artists[a] = (artists[a] ?? 0) + 1;
    final id = '${e['s']}:${e['i']}';
    tracks[id] = (e, (tracks[id]?.$2 ?? 0) + 1);
  }
  if (hadJunk) {
    await setSetting(key: _logKey, value: jsonEncode(cleanLog));
  }
  final top = tracks.values.toList()..sort((a, b) => b.$2.compareTo(a.$2));
  final out = <(Track, int)>[];
  for (final (e, n) in top.take(12)) {
    try {
      out.add((await trackFromLink(source: e['s'] as String, id: e['i'] as String, title: e['t'] as String? ?? '', artist: e['a'] as String? ?? '', artwork: e['w'] as String?), n));
    } catch (_) {}
  }
  final ta = artists.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  if (plays > 0) {
    return WeekData(
      from: from,
      to: today,
      hours: days.fold(0.0, (a, b) => a + b),
      prevHours: prev,
      plays: plays,
      days: days,
      dayPlays: dayPlays,
      topArtist: ta.isEmpty ? null : (ta.first.key, ta.first.value),
      topTracks: out,
    );
  }

  // Fresh sign-in / new device fallback: if the 7-day local log is empty but
  // synced account stats already have listens, surface real account stats
  // instead of misleadingly saying "too few listens".
  try {
    final st = await stats();
    if (st.plays > 0 || st.hours > 0) {
      final topA = [
        for (final a in await topArtists(limit: 8))
          if (!isPlaceholderArtistName(a.$1)) a,
      ];
      final (bucketWeek, _) = await listenBuckets();
      final hist = await listenHistory();
      final favs = hist.isEmpty ? await favorites() : const <Track>[];
      final fallbackTracks = <(Track, int)>[];
      if (hist.isNotEmpty) {
        for (final (tr_, _) in hist.take(6)) {
          fallbackTracks.add((tr_, 1));
        }
      } else if (favs.isNotEmpty) {
        final topLower = {for (final a in topA.take(3)) a.$1.trim().toLowerCase()};
        final prioritized = [
          ...favs.where((t) => topLower.contains(t.artist.trim().toLowerCase())),
          ...favs.where((t) => !topLower.contains(t.artist.trim().toLowerCase())),
        ];
        for (final tr_ in prioritized.take(6)) {
          fallbackTracks.add((tr_, 1));
        }
      }
      final daysList = (bucketWeek != null && bucketWeek.length == 7)
          ? bucketWeek
          : List<double>.filled(7, 0);
      return WeekData(
        from: from,
        to: today,
        hours: st.hours,
        prevHours: 0,
        plays: st.plays,
        days: daysList,
        dayPlays: dayPlays,
        topArtist: topA.isEmpty ? null : topA.first,
        topTracks: fallbackTracks,
        isAllTimeFallback: true,
      );
    }
  } catch (_) {}

  return WeekData(
    from: from,
    to: today,
    hours: 0,
    prevHours: prev,
    plays: 0,
    days: days,
    dayPlays: dayPlays,
    topArtist: null,
    topTracks: const [],
  );
}

Future<void> clearHistory() async {
  await setSetting(key: _key, value: '[]');
  historyVersion.value++;
}

/// (track, when it was played), newest first.
Future<List<(Track, DateTime)>> listenHistory() async {
  final out = <(Track, DateTime)>[];
  final raw = await _raw();
  final clean = <Map<String, dynamic>>[];
  var hadJunk = false;
  for (final e in raw) {
    final tTitle = (e['t'] as String? ?? '');
    final tArtist = (e['a'] as String? ?? '');
    if (isPlaceholderOfflineTrack(tTitle, tArtist)) {
      hadJunk = true;
      continue;
    }
    clean.add(e);
    try {
      final t = await trackFromLink(source: e['s'] as String, id: e['i'] as String, title: tTitle, artist: tArtist, artwork: e['w'] as String?);
      final d = (e['d'] as num?)?.toDouble() ?? 0;
      out.add((d > 0 && t.durationSec == 0 ? Track(source: t.source, id: t.id, title: t.title, artist: t.artist, artwork: t.artwork, durationSec: d, url: t.url) : t, DateTime.fromMillisecondsSinceEpoch(e['at'] as int? ?? 0)));
    } catch (_) {}
  }
  if (hadJunk) {
    await setSetting(key: _key, value: jsonEncode(clean));
  }
  return out;
}

String _day(DateTime d) {
  final now = DateTime.now();
  final diff = DateTime.utc(now.year, now.month, now.day)
      .difference(DateTime.utc(d.year, d.month, d.day))
      .inDays;
  if (diff == 0) return tr('Сегодня');
  if (diff == 1) return tr('Вчера');
  const ru = ['января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря'];
  const en = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
  final m = appLang.value == 'ru' ? '${d.day} ${ru[d.month - 1]}' : '${en[d.month - 1]} ${d.day}';
  return d.year == now.year ? m : '$m ${d.year}';
}

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key});

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  late Future<List<(Track, DateTime)>> _future;

  @override
  void initState() {
    super.initState();
    _future = listenHistory();
    historyVersion.addListener(_reload);
  }

  @override
  void dispose() {
    historyVersion.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _future = listenHistory();
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    var visibleTracks = const <Track>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('История')),
        actions: [
          IconButton(
            tooltip: tr('Очистить'),
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () async {
              if (!await showPolyConfirmDialog(
                context,
                title: tr('Очистить историю?'),
                message: tr('История прослушиваний на этом устройстве будет удалена.'),
              )) {
                return;
              }
              await clearHistory();
            },
          ),
        ],
      ),
      bottomNavigationBar: const SafeArea(top: false, child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()])),
      body: WithSelection(
        allTracks: () => visibleTracks,
        builder: (context, sel) => FutureBuilder<List<(Track, DateTime)>>(
          future: _future,
          builder: (context, snap) {
            if (snap.hasError) {
              visibleTracks = const <Track>[];
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.error_outline_rounded, size: 44, color: t.colorScheme.onSurfaceVariant),
                    const SizedBox(height: 12),
                    Text(tr('Не удалось загрузить историю'), textAlign: TextAlign.center, style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
                    const SizedBox(height: 12),
                    FilledButton.tonal(onPressed: _reload, child: Text(tr('Повторить'))),
                  ]),
                ),
              );
            }
            final l = snap.data;
            if (l == null) {
              visibleTracks = const <Track>[];
              return const Center(child: PolyLiquidLoader());
            }
            if (l.isEmpty) {
              visibleTracks = const <Track>[];
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.history_rounded, size: 48, color: t.colorScheme.onSurfaceVariant),
                    const SizedBox(height: 12),
                    Text(tr('Здесь появятся треки, которые ты слушал'), textAlign: TextAlign.center, style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
                  ]),
                ),
              );
            }
            final tracks = [for (final (tr_, _) in l) tr_];
            visibleTracks = tracks;
            // Group by day; each day is a virtualized sliver TrackGroup playing through the whole history.
            final groups = <(String, int, int)>[]; // (title, from, to)
            for (var i = 0; i < l.length; i++) {
              final d = _day(l[i].$2);
              if (groups.isEmpty || groups.last.$1 != d) {
                groups.add((d, i, i + 1));
              } else {
                groups[groups.length - 1] = (d, groups.last.$2, i + 1);
              }
            }
            return CustomScrollView(
              scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
              slivers: [
                const SliverToBoxAdapter(child: SizedBox(height: 4)),
                for (final (title, from, to) in groups) ...[
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
                    sliver: SliverToBoxAdapter(
                      child: Text(title, style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
                    ),
                  ),
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: TrackGroup(
                      sliver: true,
                      tracks: tracks.sublist(from, to),
                      selection: sel,
                      onPlay: (k) => audio.playList(tracks, from + k),
                    ),
                  ),
                ],
                SliverToBoxAdapter(child: SizedBox(height: sel.active ? 96 : 24)),
              ],
            );
          },
        ),
      ),
    );
  }
}
