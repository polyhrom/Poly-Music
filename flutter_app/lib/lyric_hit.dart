// «Похоже, это строчка из…» & unified lyrics lookup:
// - Native sidecar `.lrc` parser (`[mm:ss.xx]`, `[mm:ss:xx]`, `[hh:mm:ss.xx]`, `[mm.ss.xx]`,
//   `[offset:+/-ms]`, `<mm:ss.xx>` karaoke timing, untimed interlude interpolation,
//   and `<= 40ms` `\n` dual-line merging)
// - Variant A Client-First multi-provider waterfall on native devices (`client_lyrics_resolver.dart`:
//   LRCLIB + Musixmatch + YouTube Music MPLY + NetEase + Genius + local Rust FFI) with
//   automatic fallback to `/api/music/lyrics` only when local misses or on Web (`kIsWeb`)
// - Shared LRU cache + in-flight deduplication + `lyricsRevision` + per-track sync offsets
// - Smart `alignLyrics` duration/speed-variant alignment without wiping MV outros
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'lyric_timing.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'client_catalog_utils.dart'
    show CatalogSpeedHint, detectSpeedInText, extractExplicitSpeedMultiplier;
import 'client_lyrics_resolver.dart'
    show
        isClientLyricsPoolWarm,
        peekClientLyricsPoolCount,
        resolveLyricsLocally;
import 'i18n.dart';
import 'tinyasr_lyrics.dart' show requestTinyAsr;
import 'smart_wave.dart' show trackFromServerJson;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart' show LyricLine, SongLyrics, getSetting, lyrics, setSetting;

export 'src/rust/api/library.dart' show LyricLine, SongLyrics;

typedef LrcLine = LyricLine;

/// Extended Dart lyrics payload carrying duration, provider code, and alignment flags
/// while extending [SongLyrics] so existing call sites stay 100% compatible.
class LyricsData extends SongLyrics {
  final double? duration;
  final String? provider;
  final bool speedScaled;
  final bool aligned;

  const LyricsData({
    super.plain = '',
    super.synced = const [],
    super.instrumental = false,
    this.duration,
    this.provider,
    this.speedScaled = false,
    this.aligned = false,
  });

  bool get isEmpty => !instrumental && plain.trim().isEmpty && synced.isEmpty;
  bool get isNotEmpty => !isEmpty;

  LyricsData copyWith({
    String? plain,
    List<LyricLine>? synced,
    bool? instrumental,
    double? duration,
    bool clearDuration = false,
    String? provider,
    bool? speedScaled,
    bool? aligned,
  }) =>
      LyricsData(
        plain: plain ?? this.plain,
        synced: synced ?? this.synced,
        instrumental: instrumental ?? this.instrumental,
        duration: clearDuration ? null : (duration ?? this.duration),
        provider: provider ?? this.provider,
        speedScaled: speedScaled ?? this.speedScaled,
        aligned: aligned ?? this.aligned,
      );

  factory LyricsData.fromSongLyrics(
    SongLyrics s, {
    double? duration,
    String? provider,
    bool speedScaled = false,
    bool aligned = false,
  }) {
    if (s is LyricsData) {
      return s.copyWith(
        synced: mergeNearbyLyricsLines(s.synced),
        duration: duration ?? s.duration,
        provider: provider ?? s.provider,
        speedScaled: speedScaled || s.speedScaled,
        aligned: aligned || s.aligned,
      );
    }
    return LyricsData(
      plain: s.plain,
      synced: mergeNearbyLyricsLines(s.synced),
      instrumental: s.instrumental,
      duration: duration,
      provider: provider,
      speedScaled: speedScaled,
      aligned: aligned,
    );
  }

  factory LyricsData.fromJson(Map<String, dynamic> raw) {
    final syncedRaw = raw['synced'] as List? ?? const [];
    final rawLines = <LyricLine>[
      for (final item in syncedRaw)
        if (item is Map)
          TimedLyricLine.fromJson(item),
    ];
    final mergedSynced = mergeNearbyLyricsLines(rawLines);
    final rawDur = (raw['duration'] as num?)?.toDouble();
    final rawProv = (raw['provider'] as String?)?.trim();
    final rawSrc = (raw['source'] as String?)?.trim();
    final prov = (rawProv != null && rawProv.isNotEmpty && rawProv.toLowerCase() != 'none')
        ? rawProv
        : (rawSrc != null && rawSrc.isNotEmpty && rawSrc.toLowerCase() != 'none' ? rawSrc : null);
    final plainText = (raw['plain'] as String?) ?? '';
    return LyricsData(
      plain: plainText,
      synced: mergedSynced,
      instrumental: raw['instrumental'] == true,
      duration: (rawDur != null && rawDur > 0) ? rawDur : null,
      provider: prov,
      speedScaled: raw['speed_scaled'] == true || raw['speedScaled'] == true,
      aligned: raw['aligned'] == true,
    );
  }

  @override
  int get hashCode => Object.hash(
        plain,
        Object.hashAll(synced),
        instrumental,
        duration,
        provider,
        speedScaled,
        aligned,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LyricsData &&
          plain == other.plain &&
          listEquals(synced, other.synced) &&
          instrumental == other.instrumental &&
          duration == other.duration &&
          provider == other.provider &&
          speedScaled == other.speedScaled &&
          aligned == other.aligned;
}

/// Maps backend provider codes (`lrclib`, `musixmatch`, `ytm`, `netease`, `genius`, `ovh`, `local`)
/// to clean user-facing badge names.
String? formatLyricsProvider(String? rawProvider) {
  final raw = rawProvider?.trim();
  if (raw == null || raw.isEmpty) return null;
  return switch (raw.toLowerCase()) {
    'lrclib' => 'LRCLIB',
    'musixmatch' || 'mxm' => 'Musixmatch',
    'ytm' || 'youtube' || 'youtube music' => 'YouTube Music',
    'netease' || '163' => 'NetEase',
    'genius' => 'Genius',
    'ovh' || 'lyrics.ovh' => 'lyrics.ovh',
    'local' || 'lrc' => tr('Файл .lrc'),
    'none' => null,
    _ => raw,
  };
}

/// Stable track key shared across cache, Cockpit Dock, Lyrics tab, and per-track sync offsets.
String lyricsTrackKey(Track t) {
  if (t.source.isNotEmpty && t.id.isNotEmpty) {
    return '${t.source}:${t.id}';
  }
  return '${t.artist.trim().toLowerCase()}|${t.title.trim().toLowerCase()}|${t.durationSec.round()}';
}

/// Bumped whenever a track's cached lyrics are refreshed/switched or its sync offset changes,
/// keeping `_CockpitPlayerDockState` and `_LyricsState` immediately synchronized.
final ValueNotifier<int> lyricsRevision = ValueNotifier<int>(0);

// ───────────────────────── Per-track sync offset store (`-10.0 .. +10.0s`, step `0.5s`)

const _lyricsOffsetsSettingKey = 'lyrics_offsets_v1';
const _maxStoredOffsets = 400;

final LinkedHashMap<String, double> _lyricsOffsetsMem = LinkedHashMap<String, double>();
bool _lyricsOffsetsLoaded = false;
Future<void>? _lyricsOffsetsLoadFuture;

double _snapOffset(double raw) {
  final clamped = raw.clamp(-10.0, 10.0);
  final snapped = (clamped * 2.0).round() / 2.0;
  return snapped.abs() < 1e-6 ? 0.0 : snapped;
}

Future<void> _ensureLyricsOffsetsLoaded() {
  if (_lyricsOffsetsLoaded) return Future.value();
  return _lyricsOffsetsLoadFuture ??= () async {
    try {
      final raw = await getSetting(key: _lyricsOffsetsSettingKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final e in decoded.entries) {
            final k = '${e.key}';
            final v = (e.value as num?)?.toDouble();
            if (k.isNotEmpty && v != null && !_lyricsOffsetsMem.containsKey(k)) {
              final snapped = _snapOffset(v);
              if (snapped != 0.0) _lyricsOffsetsMem[k] = snapped;
            }
          }
        }
      }
    } catch (_) {
      // Uninitialized RustLib in pure unit tests or corrupt setting: keep in-memory map.
    } finally {
      _lyricsOffsetsLoaded = true;
      _lyricsOffsetsLoadFuture = null;
    }
  }();
}

/// Synchronous read from the in-memory offset map (`0.0` until loaded or if unset).
double peekLyricsOffset(String trackKey) => _lyricsOffsetsMem[trackKey] ?? 0.0;

/// Loads persisted per-track lyrics sync offset (`-10.0 .. +10.0` seconds, step `0.5s`).
Future<double> getLyricsOffset(String trackKey) async {
  if (trackKey.isEmpty) return 0.0;
  await _ensureLyricsOffsetsLoaded();
  return _lyricsOffsetsMem[trackKey] ?? 0.0;
}

/// Saves per-track lyrics sync offset (clamped `-10.0 .. +10.0`, snapped to `0.5s` step)
/// and notifies [lyricsRevision] immediately.
Future<void> setLyricsOffset(String trackKey, double offsetSec) async {
  if (trackKey.isEmpty) return;
  await _ensureLyricsOffsetsLoaded();
  final next = _snapOffset(offsetSec);
  final prev = _lyricsOffsetsMem[trackKey] ?? 0.0;
  _lyricsOffsetsMem.remove(trackKey);
  if (next != 0.0) {
    if (_lyricsOffsetsMem.length >= _maxStoredOffsets) {
      _lyricsOffsetsMem.remove(_lyricsOffsetsMem.keys.first);
    }
    _lyricsOffsetsMem[trackKey] = next;
  }
  if (prev != next) {
    lyricsRevision.value++;
  }
  try {
    await setSetting(key: _lyricsOffsetsSettingKey, value: jsonEncode(_lyricsOffsetsMem));
  } catch (_) {}
}

// ───────────────────────── Per-track lyrics tempo store (`0.50× .. 1.80×`, step `0.05×`)

const _lyricsTempoSettingKey = 'lyrics_tempo_v1';
const _maxStoredTempos = 400;
const double kMinLyricsTempo = 0.50;
const double kMaxLyricsTempo = 1.80;
const double kLyricsTempoStep = 0.05;

final LinkedHashMap<String, double> _lyricsTempoMem = LinkedHashMap<String, double>();
bool _lyricsTempoLoaded = false;
Future<void>? _lyricsTempoLoadFuture;

double snapLyricsTempo(double raw) {
  final clamped = raw.clamp(kMinLyricsTempo, kMaxLyricsTempo);
  final snapped = (clamped * 20.0).round() / 20.0;
  return (snapped - 1.0).abs() < 1e-6 ? 1.0 : snapped;
}

Future<void> _ensureLyricsTempoLoaded() {
  if (_lyricsTempoLoaded) return Future.value();
  return _lyricsTempoLoadFuture ??= () async {
    try {
      final raw = await getSetting(key: _lyricsTempoSettingKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final e in decoded.entries) {
            final k = '${e.key}';
            final v = (e.value as num?)?.toDouble();
            if (k.isNotEmpty && v != null && !_lyricsTempoMem.containsKey(k)) {
              final snapped = snapLyricsTempo(v);
              if (snapped != 1.0) _lyricsTempoMem[k] = snapped;
            }
          }
        }
      }
    } catch (_) {
      // Uninitialized RustLib in pure unit tests or corrupt setting: keep in-memory map.
    } finally {
      _lyricsTempoLoaded = true;
      _lyricsTempoLoadFuture = null;
    }
  }();
}

/// Synchronous read from the in-memory lyrics tempo map (`1.0` until loaded or if unset).
double peekLyricsTempo(String trackKey) => _lyricsTempoMem[trackKey] ?? 1.0;

/// Loads persisted per-track lyrics tempo (`0.50 .. 1.80`, step `0.05`, default `1.00`).
/// Values `< 1.0` slow down lyric progression (for slowed uploads); values `> 1.0` speed it up.
Future<double> getLyricsTempo(String trackKey) async {
  if (trackKey.isEmpty) return 1.0;
  await _ensureLyricsTempoLoaded();
  return _lyricsTempoMem[trackKey] ?? 1.0;
}

/// Saves per-track lyrics tempo (`0.50 .. 1.80`, step `0.05`) and notifies [lyricsRevision].
Future<void> setLyricsTempo(String trackKey, double tempo) async {
  if (trackKey.isEmpty) return;
  await _ensureLyricsTempoLoaded();
  final next = snapLyricsTempo(tempo);
  final prev = _lyricsTempoMem[trackKey] ?? 1.0;
  _lyricsTempoMem.remove(trackKey);
  if (next != 1.0) {
    if (_lyricsTempoMem.length >= _maxStoredTempos) {
      _lyricsTempoMem.remove(_lyricsTempoMem.keys.first);
    }
    _lyricsTempoMem[trackKey] = next;
  }
  if ((prev - next).abs() > 1e-6) {
    lyricsRevision.value++;
  }
  try {
    await setSetting(key: _lyricsTempoSettingKey, value: jsonEncode(_lyricsTempoMem));
  } catch (_) {}
}

/// Formats a lyrics tempo multiplier for compact UI badges (`1.00×`, `0.85×`, `1.25×`).
String formatLyricsTempo(double tempo) => '${snapLyricsTempo(tempo).toStringAsFixed(2)}×';

/// Maps a player position [playerPosSec] into the lyric timeline using per-track
/// [offsetSec] and [tempo] (`< 1.0` = lyrics advance slower, `> 1.0` = lyrics advance faster).
double effectiveLyricPositionSec(
  double playerPosSec, {
  double offsetSec = 0.0,
  double tempo = 1.0,
  double leadSec = 0.20,
}) {
  final safeTempo = tempo.clamp(kMinLyricsTempo, kMaxLyricsTempo);
  return (playerPosSec + leadSec - offsetSec) * safeTempo;
}

/// Exact inverse of [effectiveLyricPositionSec] (without lead) for tap-to-seek on a lyric line.
double lyricSeekTargetSec(
  double lineTimeSec, {
  double offsetSec = 0.0,
  double tempo = 1.0,
}) {
  final safeTempo = tempo.clamp(kMinLyricsTempo, kMaxLyricsTempo);
  return math.max(0.0, lineTimeSec / safeTempo + offsetSec);
}

/// Binary-style cue lookup matching all Flutter lyrics surfaces (`-1` before the first line).
int findActiveLyricIndex(
  List<LyricLine> lines,
  double playerPosSec, {
  double offsetSec = 0.0,
  double tempo = 1.0,
  double leadSec = 0.20,
}) {
  if (lines.isEmpty) return -1;
  final effectiveSec = effectiveLyricPositionSec(
    playerPosSec,
    offsetSec: offsetSec,
    tempo: tempo,
    leadSec: leadSec,
  );
  var lo = 0;
  var hi = lines.length - 1;
  var active = -1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    if (lines[mid].timeSec <= effectiveSec) {
      active = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return active;
}

// ───────────────────────── Smart duration & speed alignment

List<LyricLine> _scaleLyricLines(List<LyricLine> lines, double ratio) =>
    lines.map((line) {
      final start = (line.timeSec * ratio * 100).round() / 100;
      return line is TimedLyricLine
          ? line.scaled(ratio, start)
          : LyricLine(timeSec: start, text: line.text);
    }).toList();

/// Aligns or validates [raw] synced cues against [t]'s duration (or live [actualDurationSec])
/// and speed-variant hints:
/// - Never double-scales when `raw.speedScaled || raw.aligned`.
/// - Detects speed variants (`sped up`, `slowed`, `nightcore`, `ускор`, `замедл`, explicit
///   `1.25x`/`0.8x` multipliers) BEFORE the `±8s` studio tolerance so short tracks (`~90-120s`)
///   with a 5-8% speed shift still scale proportionally instead of drifting out of sync.
/// - Scales timestamps proportionally for verified `sped up` (`0.48..0.97`) and
///   `slowed`/`reverb` (`1.03..2.10`) edits, or by `1 / explicitMultiplier` if `raw.duration` is absent.
/// - Keeps `synced` 1:1 within `±8s` studio padding for normal-speed tracks.
/// - Preserves `synced` 1:1 on Music Video / upload outro tails (`td > ld && td - ld <= 40s`).
/// - Downgrades unexplained cut mismatches to unsynced `plain` rather than showing desynced lines.
LyricsData alignLyrics(
  LyricsData raw,
  Track t, {
  double? actualDurationSec,
}) {
  if (raw.synced.isEmpty) return raw;
  if (raw.speedScaled || raw.aligned) return raw;

  final hay = '${t.title} ${t.artist}';
  final speedHint = detectSpeedInText(hay);
  final explicitMult = extractExplicitSpeedMultiplier(hay);

  final td = (actualDurationSec != null && actualDurationSec > 0)
      ? actualDurationSec
      : t.durationSec;
  final hasExplicitRefDur = raw.duration != null && raw.duration! > 0;
  final lastSyncedSec = raw.synced.last.timeSec;
  final ld = hasExplicitRefDur ? raw.duration! : lastSyncedSec;

  // 1. Explicit multiplier fallback when reference duration is missing (e.g. `.lrc` or provider without duration).
  if (!hasExplicitRefDur && explicitMult != null) {
    final ratio = 1.0 / explicitMult;
    if ((speedHint == CatalogSpeedHint.spedUp && ratio >= 0.48 && ratio <= 0.97) ||
        (speedHint == CatalogSpeedHint.slowed && ratio >= 1.03 && ratio <= 2.10)) {
      return raw.copyWith(
        synced: _scaleLyricLines(raw.synced, ratio),
        duration: td > 0 ? td : (ld > 0 ? ld * ratio : null),
        speedScaled: true,
        aligned: true,
      );
    }
  }

  if (td <= 0 || ld <= 0) return raw;

  final ratio = td / ld;
  final isSped = speedHint == CatalogSpeedHint.spedUp && ratio >= 0.48 && ratio <= 0.97;
  final isSlow = speedHint == CatalogSpeedHint.slowed && ratio >= 1.03 && ratio <= 2.10;
  if (isSped || isSlow) {
    // Only scale using `lastSyncedSec` fallback if lyrics genuinely mismatch the track length
    // (avoids over-scaling normal-length tracks with long instrumental outros when `raw.duration == null`).
    final safeWhenNoRefDur = hasExplicitRefDur ||
        (isSped && lastSyncedSec > td * 1.02) ||
        (isSlow && td > lastSyncedSec * 1.12);
    if (safeWhenNoRefDur) {
      return raw.copyWith(
        synced: _scaleLyricLines(raw.synced, ratio),
        duration: td,
        speedScaled: true,
        aligned: true,
      );
    }
  }

  if ((td - ld).abs() <= 8.0) {
    return raw.copyWith(aligned: true);
  }

  if (td > ld && (td - ld) <= 40.0 && speedHint != CatalogSpeedHint.slowed) {
    return raw.copyWith(aligned: true);
  }

  final fallbackPlain = raw.plain.trim().isNotEmpty
      ? raw.plain
      : raw.synced
          .map((l) => l.text.trim())
          .where((s) => s.isNotEmpty)
          .join('\n');
  return raw.copyWith(
    plain: fallbackPlain,
    synced: const [],
    speedScaled: false,
    aligned: false,
  );
}

/// If [t] had missing/stale metadata duration (`t.durationSec <= 0` or differed `> 3s` from
/// the audio player's decoded [actualDurationSec]) and cached lyrics were not yet speed-scaled,
/// re-runs [alignLyrics] with [actualDurationSec] and notifies [lyricsRevision] on change.
bool realignCachedLyricsWithDuration(
  Track t,
  double actualDurationSec, {
  bool notify = true,
}) {
  if (actualDurationSec <= 10.0) return false;
  if (t.durationSec > 0 && (t.durationSec - actualDurationSec).abs() <= 3.0) {
    return false;
  }
  final key = lyricsTrackKey(t);
  final entry = _lyricsMemCache[key];
  final pair = entry?.value;
  if (entry == null || pair == null) return false;
  final cur = pair.$1;
  if (entry.autoTimed || cur.synced.isEmpty || cur.speedScaled) return false;
  final hay = '${t.title} ${t.artist}';
  if (detectSpeedInText(hay) == CatalogSpeedHint.none) return false;

  final next = alignLyrics(
    cur.copyWith(aligned: false),
    t,
    actualDurationSec: actualDurationSec,
  );
  if (next == cur || !next.speedScaled) return false;
  _putLyricsCache(key, (next, pair.$2), entry.alt);
  unawaited(_addAutoTiming(t, _lyricsMemCache[key]!));
  if (notify) {
    lyricsRevision.value++;
  }
  return true;
}

// ───────────────────────── LRC parser & local sidecar `.lrc` reader

final RegExp _inlineWordTagRe = RegExp(r'<\d{1,3}[:.]\d{2}(?:[:.,]\d{1,3})?>');
final RegExp _midLineStampRe = RegExp(r'\[\d{1,3}[:.]\d{2}(?:[:.,]\d{1,3})?\]');
final RegExp _metaHeaderRe = RegExp(
  r'^\[(ar|ti|al|by|re|ve|tool|id|la|au|kana|bg)\s*:.*\]$',
  caseSensitive: false,
);
final RegExp _offsetHeaderRe = RegExp(
  r'^\[offset\s*:\s*([+-]?\d+)\s*\]$',
  caseSensitive: false,
);
final RegExp _lengthHeaderRe = RegExp(
  r'^\[length\s*:\s*(\d{1,3})\s*:\s*(\d{1,2}(?:[.,]\d{1,3})?)\s*\]$',
  caseSensitive: false,
);
final RegExp _cjkCreditRe = RegExp(
  r'^(作词|作詞|作曲|编曲|編曲|制作人|製作人|录音|錄音|混音|母带|和声|吉他|贝斯|鼓)\s*[:：]',
);

double? _parseLrcStamp(String rawStamp, {double? trackDurationSec}) {
  final s = rawStamp.trim().replaceAll(',', '.');
  if (s.isEmpty) return null;

  if (s.contains(':')) {
    final parts = s.split(':');
    if (parts.length == 2) {
      final m = int.tryParse(parts[0].trim());
      final sec = double.tryParse(parts[1].trim());
      if (m == null || sec == null || m < 0 || sec < 0) return null;
      return m * 60.0 + sec;
    }
    if (parts.length == 3) {
      final p0 = int.tryParse(parts[0].trim());
      final p1 = int.tryParse(parts[1].trim());
      final p2Str = parts[2].trim();
      if (p0 == null || p1 == null || p0 < 0 || p1 < 0) return null;
      if (p2Str.contains('.')) {
        // `[hh:mm:ss.xx]`
        final sec = double.tryParse(p2Str);
        if (sec == null || sec < 0) return null;
        return p0 * 3600.0 + p1 * 60.0 + sec;
      }
      final p2 = int.tryParse(p2Str);
      if (p2 == null || p2 < 0) return null;
      // Long tracks (`>= 3600s`) with 2-digit seconds `< 60` use `[hh:mm:ss]`;
      // normal songs use `[mm:ss:xx]` / `[mm:ss:xxx]` centiseconds/milliseconds.
      if (trackDurationSec != null &&
          trackDurationSec >= 3600.0 &&
          p2Str.length <= 2 &&
          p1 < 60 &&
          p2 < 60) {
        return p0 * 3600.0 + p1 * 60.0 + p2.toDouble();
      }
      final frac = p2Str.length == 3
          ? p2 / 1000.0
          : (p2Str.length == 1 ? p2 / 10.0 : p2 / 100.0);
      return p0 * 60.0 + p1 + frac;
    }
    return null;
  }

  // `[mm.ss.xx]` dot-only stamp
  final dotParts = s.split('.');
  if (dotParts.length == 3) {
    final m = int.tryParse(dotParts[0].trim());
    final sec = int.tryParse(dotParts[1].trim());
    final csStr = dotParts[2].trim();
    final cs = int.tryParse(csStr);
    if (m == null || sec == null || cs == null || m < 0 || sec < 0 || cs < 0) {
      return null;
    }
    final frac = csStr.length == 3
        ? cs / 1000.0
        : (csStr.length == 1 ? cs / 10.0 : cs / 100.0);
    return m * 60.0 + sec + frac;
  }
  return null;
}

String _cleanLyricText(String raw) {
  final stripped = raw
      .replaceAll(_inlineWordTagRe, '')
      .replaceAll(_midLineStampRe, '')
      .replaceAll(RegExp(r'\s{2,}'), ' ')
      .trim();
  return stripped;
}

/// Stable-sorts [lines] by `timeSec` and merges consecutive non-empty cues within
/// `<= 40ms` (`0.04s`) using `\n` (deduplicating identical sub-lines) so dual vocals
/// or translations at the same timestamp never skip either line.
List<LyricLine> mergeNearbyLyricsLines(List<LyricLine> lines) {
  if (lines.length <= 1) return lines;
  final indexed = <(int, LyricLine)>[
    for (var i = 0; i < lines.length; i++) (i, lines[i]),
  ];
  indexed.sort((a, b) {
    final cmp = a.$2.timeSec.compareTo(b.$2.timeSec);
    return cmp != 0 ? cmp : a.$1.compareTo(b.$1);
  });

  final merged = <LyricLine>[];
  for (final (_, item) in indexed) {
    final text = item.text.trim();
    if (merged.isNotEmpty &&
        text.isNotEmpty &&
        merged.last.text.trim().isNotEmpty &&
        (item.timeSec - merged.last.timeSec).abs() <= 0.04) {
      final prev = merged.last;
      final existingParts = prev.text.split('\n').map((s) => s.trim()).toList();
      final incomingParts = text.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty);
      final combined = <String>[...existingParts];
      for (final p in incomingParts) {
        if (!combined.any((e) => e.toLowerCase() == p.toLowerCase())) {
          combined.add(p);
        }
      }
      final marks = {
        if (prev is TimedLyricLine) ...prev.marks,
        if (item is TimedLyricLine) ...item.marks,
      };
      final joined = combined.join('\n');
      merged[merged.length - 1] = marks.isEmpty
          ? LyricLine(timeSec: prev.timeSec, text: joined)
          : TimedLyricLine(prev.timeSec, joined, marks);
    } else {
      merged.add(item.text == text ? item : LyricLine(timeSec: item.timeSec, text: text));
    }
  }
  return merged;
}

class _ParsedRawRow {
  final List<double>? stamps;
  final String text;
  final List<LyricMark> marks;
  _ParsedRawRow(this.stamps, this.text, [this.marks = const []]);
}

/// Parses an `.lrc` document (supporting `[mm:ss.xx]`, `[mm:ss:xx]`, `[hh:mm:ss.xx]`,
/// `[mm.ss.xx]`, `[offset:+/-ms]`, `<mm:ss.xx>` karaoke timing, untimed interlude
/// interpolation, and `<= 40ms` `\n` dual-line merging).
LyricsData? parseLrcContent(String src, {double? trackDurationSec}) {
  final normalized = src.replaceAll('\uFEFF', '').replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (normalized.trim().isEmpty) return null;

  var offsetMs = 0;
  double? headerDuration;
  final rows = <_ParsedRawRow>[];
  var timedCount = 0;
  var nonEmptyLineIdx = 0;

  for (final rawLine in normalized.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;

    final offMatch = _offsetHeaderRe.firstMatch(line);
    if (offMatch != null) {
      final parsedOff = int.tryParse(offMatch.group(1) ?? '');
      if (parsedOff != null) {
        offsetMs = parsedOff.clamp(-15000, 15000);
      }
      continue;
    }

    final lenMatch = _lengthHeaderRe.firstMatch(line);
    if (lenMatch != null) {
      final m = int.tryParse(lenMatch.group(1) ?? '');
      final sec = double.tryParse((lenMatch.group(2) ?? '').replaceAll(',', '.'));
      if (m != null && sec != null) {
        headerDuration = m * 60.0 + sec;
      }
      continue;
    }

    if (_metaHeaderRe.hasMatch(line)) continue;

    var rest = line;
    final stamps = <double>[];
    while (rest.startsWith('[')) {
      final end = rest.indexOf(']');
      if (end <= 0) break;
      final inner = rest.substring(1, end);
      final ts = _parseLrcStamp(inner, trackDurationSec: trackDurationSec);
      if (ts == null) break;
      stamps.add(ts);
      rest = rest.substring(end + 1).trimLeft();
    }

    // Drop any remaining metadata-only bracket line like `[foo:bar]`.
    if (stamps.isEmpty && rest.startsWith('[') && rest.endsWith(']') && rest.contains(':')) {
      continue;
    }

    final cleaned = _cleanLyricText(rest);
    if (nonEmptyLineIdx < 8 && _cjkCreditRe.hasMatch(cleaned)) {
      nonEmptyLineIdx++;
      continue;
    }
    if (cleaned.isNotEmpty) nonEmptyLineIdx++;

    if (stamps.isNotEmpty) {
      timedCount += stamps.length;
      final marks = <LyricMark>[];
      for (final tag in _inlineWordTagRe.allMatches(rest)) {
        final seconds = _parseLrcStamp(rest.substring(tag.start + 1, tag.end - 1));
        if (seconds == null) continue;
        final prefix = _cleanLyricText(rest.substring(0, tag.start));
        var offset = prefix.characters.length;
        if (cleaned.startsWith(' ', prefix.length)) offset++;
        marks.add((offset: offset, seconds: seconds));
      }
      rows.add(_ParsedRawRow(stamps, cleaned, marks));
    } else if (cleaned.isNotEmpty) {
      rows.add(_ParsedRawRow(null, cleaned));
    }
  }

  if (rows.isEmpty) return null;

  // Unsynced plain text inside a `.lrc` file without timestamps.
  if (timedCount == 0) {
    final plain = rows.map((r) => r.text).where((s) => s.isNotEmpty).join('\n');
    if (plain.isEmpty) return null;
    return LyricsData(plain: plain, duration: headerDuration, provider: 'local');
  }

  final offsetSec = offsetMs / 1000.0;
  double adjustTs(double rawSec) {
    // Standard LRC `[offset:+500]` shifts lyrics 500ms earlier (`ts - offset`).
    final shifted = math.max(0.0, rawSec - offsetSec);
    return (shifted * 1000.0).round() / 1000.0;
  }

  final rawCues = <LyricLine>[];
  var i = 0;
  while (i < rows.length) {
    final r = rows[i];
    if (r.stamps != null) {
      for (final st in r.stamps!) {
        final start = adjustTs(st);
        if (r.marks.isEmpty) {
          rawCues.add(LyricLine(timeSec: start, text: r.text));
        } else {
          final shift = st - r.stamps!.first;
          rawCues.add(TimedLyricLine(start, r.text, {
            r.text: [
              for (final m in r.marks)
                (offset: m.offset, seconds: adjustTs(m.seconds + shift)),
            ],
          }));
        }
      }
      i++;
      continue;
    }

    // Untimed interlude/chorus lines inside a timed LRC (`>= 4` timed cues): interpolate.
    if (timedCount >= 4) {
      var j = i;
      while (j < rows.length && rows[j].stamps == null) {
        j++;
      }
      final untimedCount = j - i;
      final prevTs = rawCues.isNotEmpty ? rawCues.last.timeSec : 0.0;
      final nextRawStamps = j < rows.length ? rows[j].stamps : null;
      final nextTs = (nextRawStamps != null && nextRawStamps.isNotEmpty)
          ? adjustTs(nextRawStamps.first)
          : prevTs + untimedCount * 2.0;
      final span = math.max(0.2, nextTs - prevTs);
      for (var k = 0; k < untimedCount; k++) {
        final interp = prevTs + span * ((k + 1) / (untimedCount + 1));
        rawCues.add(
          LyricLine(
            timeSec: (interp * 100.0).round() / 100.0,
            text: rows[i + k].text,
          ),
        );
      }
      i = j;
    } else {
      i++;
    }
  }

  final merged = mergeNearbyLyricsLines(rawCues);
  // Drop trailing/isolated blank markers if actual text exists, or keep non-empty plain.
  final nonEmptyText = merged.map((l) => l.text.trim()).where((s) => s.isNotEmpty).toList();
  if (nonEmptyText.isEmpty) return null;

  return LyricsData(
    plain: nonEmptyText.join('\n'),
    synced: merged,
    instrumental: false,
    duration: headerDuration,
    provider: 'local',
  );
}

List<String> _candidateLocalAudioPaths(Track t) {
  final out = <String>[];
  void addCandidate(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return;
    if (s.startsWith('http://') || s.startsWith('https://')) return;
    if (s.startsWith('file://')) {
      try {
        final fp = Uri.parse(s).toFilePath();
        if (fp.isNotEmpty && !out.contains(fp)) out.add(fp);
      } catch (_) {}
      return;
    }
    if (t.source == 'local' || s.contains('/') || s.contains('\\')) {
      if (!out.contains(s)) out.add(s);
    }
  }

  if (t.source == 'local') addCandidate(t.id);
  addCandidate(t.url);
  addCandidate(t.id);
  return out;
}

List<String> _sidecarLrcPathsFor(String audioPath) {
  if (audioPath.toLowerCase().endsWith('.lrc')) return <String>[audioPath];
  final lastSep = math.max(audioPath.lastIndexOf('/'), audioPath.lastIndexOf('\\'));
  final lastDot = audioPath.lastIndexOf('.');
  final stem = (lastDot > lastSep + 1) ? audioPath.substring(0, lastDot) : audioPath;
  return <String>['$stem.lrc', '$stem.LRC'];
}

/// Checks for a sibling `<stem>.lrc` sidecar file next to a local audio file on native platforms.
Future<LyricsData?> tryLoadLocalSidecarLrc(Track t) async {
  if (kIsWeb) return null;
  for (final audioPath in _candidateLocalAudioPaths(t)) {
    for (final lrcPath in _sidecarLrcPathsFor(audioPath)) {
      try {
        final file = File(lrcPath);
        if (!await file.exists()) continue;
        final bytes = await file.readAsBytes();
        final text = utf8.decode(bytes, allowMalformed: true);
        final parsed = parseLrcContent(
          text,
          trackDurationSec: t.durationSec > 0 ? t.durationSec : null,
        );
        if (parsed != null && parsed.isNotEmpty) {
          // A sidecar `.lrc` placed right next to the user's audio file belongs to that file.
          return parsed.copyWith(provider: 'local', aligned: true);
        }
      } catch (_) {}
    }
  }
  return null;
}

// ───────────────────────── Shared LRU cache + in-flight deduplication + waterfall

enum LyricTimingStatus { idle, waiting, recognizing, noMatch, unavailable, done }

class _LyricsCacheItem {
  final status = ValueNotifier(LyricTimingStatus.idle);
  final (LyricsData, String?)? value;
  final int storedAtMs;
  final int alt;
  bool timingStarted = false;
  bool autoTimed = false;
  _LyricsCacheItem(this.value, this.storedAtMs, this.alt);
}

const _maxLyricsMemCache = 128;
const _hitTtlMs = 30 * 60 * 1000;
const _missTtlMs = 20 * 1000;

final LinkedHashMap<String, _LyricsCacheItem> _lyricsMemCache =
    LinkedHashMap<String, _LyricsCacheItem>();
final Map<String, Future<(LyricsData, String?)?>> _lyricsInFlight =
    <String, Future<(LyricsData, String?)?>>{};

void _putLyricsCache(String key, (LyricsData, String?)? value, int alt) {
  _lyricsMemCache.remove(key);
  if (_lyricsMemCache.length >= _maxLyricsMemCache) {
    _lyricsMemCache.remove(_lyricsMemCache.keys.first);
  }
  _lyricsMemCache[key] = _LyricsCacheItem(
    value,
    DateTime.now().millisecondsSinceEpoch,
    alt,
  );
}

ValueListenable<LyricTimingStatus>? timingStatusFor(Track track) =>
    _lyricsMemCache[lyricsTrackKey(track)]?.status;

void ensureLyricTiming(Track track, {LyricsData? fallback, bool retry = false}) {
  final key = lyricsTrackKey(track);
  if (_lyricsMemCache[key]?.value == null && fallback != null) {
    _putLyricsCache(key, (fallback, 'LRCLIB'), 0);
  }
  final entry = _lyricsMemCache[key];
  if (entry == null) return;
  if (retry && entry.status.value == LyricTimingStatus.noMatch) {
    entry.timingStarted = false;
  }
  unawaited(_addAutoTiming(track, entry));
}

// Keep the plain result visible while the local recognizer runs. A refresh,
// provider change or eviction invalidates the job, even for the same track.
Future<void> _addAutoTiming(Track t, _LyricsCacheItem entry) async {
  final pair = entry.value;
  if (kIsWeb || entry.timingStarted || pair == null) return;
  final data = pair.$1;
  if (data.instrumental || data.isEmpty || entry.autoTimed) return;
  if (data.synced.isNotEmpty && data.synced.every((line) =>
      line.text.split('\n').every((part) => part.trim().isEmpty ||
          (line is TimedLyricLine && (line.marks[part]?.isNotEmpty ?? false))))) {
    return;
  }
  final key = lyricsTrackKey(t);
  bool current() => identical(_lyricsMemCache[key], entry);
  entry.timingStarted = true;
  try {
    entry.status.value = LyricTimingStatus.recognizing;
    final lines = await requestTinyAsr(t.url, data.plain, data.synced, current,
      onWaiting: (waiting) {
        if (current()) {
          entry.status.value = waiting ? LyricTimingStatus.waiting : LyricTimingStatus.recognizing;
        }
      },
    );
    if (!current()) return;
    if (lines == null) {
      entry.timingStarted = false;
      entry.status.value = LyricTimingStatus.unavailable;
      return;
    }
    if (lines.isEmpty) {
      entry.status.value = LyricTimingStatus.noMatch;
      return;
    }
    entry.status.value = LyricTimingStatus.done;
    final timed = data.copyWith(synced: lines, aligned: true);
    _putLyricsCache(key, (timed, pair.$2), entry.alt);
    _lyricsMemCache[key]!
      ..autoTimed = true
      ..status.value = LyricTimingStatus.done;
    lyricsRevision.value++;
  } catch (_) {
    entry.timingStarted = false;
    if (current()) entry.status.value = LyricTimingStatus.unavailable;
  }
}

/// Synchronous cache read for [t] so `_CockpitPlayerDockState` and `_LyricsState`
/// render immediately on frame 0 without duplicate network calls.
(LyricsData, String?)? peekCachedLyrics(Track t) {
  final key = lyricsTrackKey(t);
  final entry = _lyricsMemCache[key];
  if (entry == null) return null;
  final age = DateTime.now().millisecondsSinceEpoch - entry.storedAtMs;
  final ttl = entry.value == null ? _missTtlMs : _hitTtlMs;
  if (age > ttl) {
    _lyricsMemCache.remove(key);
    return null;
  }
  return entry.value;
}

/// Current active alternate candidate index (`0`, `1`, `2`) for [t].
int peekLyricsAlt(Track t) => _lyricsMemCache[lyricsTrackKey(t)]?.alt ?? 0;

/// Cached human-readable lyrics provider label (e.g. `'LRCLIB'`), if available.
String? peekCachedLyricsProvider(Track t) {
  final raw = peekCachedLyrics(t)?.$2?.trim();
  return (raw == null || raw.isEmpty) ? null : raw;
}

/// Cycles deterministically to the next distinct lyrics provider/candidate
/// (`0 -> 1 -> ... -> N-1 -> 0`) using the actual pool size `N` so wrapping back
/// to `0` ALWAYS restores the exact original lyrics cleanly.
///
/// Resets any stale manual offset/tempo from the previous provider when a
/// different lyrics variant is selected, and re-applies live duration alignment
/// when [actualDurationSec] is known.
Future<(LyricsData, String?)?> cycleTrackLyricsProvider(
  Track t, {
  double? actualDurationSec,
}) async {
  final trackKey = lyricsTrackKey(t);
  final prevEntry = _lyricsMemCache[trackKey];
  final prevPair = prevEntry?.value;
  final curAlt = prevEntry?.alt ?? 0;
  final warmCount = peekClientLyricsPoolCount(t);

  // Pool is already warm and has only 1 distinct provider: keep it intact.
  if (warmCount != null && warmCount <= 1 && prevPair != null) {
    return prevPair;
  }

  final nextAlt = (warmCount != null && warmCount > 1)
      ? (curAlt + 1) % warmCount
      : (curAlt + 1) % 3;

  final res = await fetchLyricsWithFallback(
    t,
    refresh: true,
    alt: nextAlt,
  );

  // Normalize stored alt to the actual discovered pool size so subsequent
  // switches wrap cleanly without dead slots.
  final postCount = peekClientLyricsPoolCount(t);
  final effectiveAlt = (postCount != null && postCount > 0)
      ? nextAlt % postCount
      : nextAlt;
  if (res != null && _lyricsMemCache[trackKey]?.alt != effectiveAlt) {
    _putLyricsCache(trackKey, res, effectiveAlt);
    unawaited(_addAutoTiming(t, _lyricsMemCache[trackKey]!));
  }

  final switchedContent = res != null &&
      (prevPair == null ||
          res.$1 != prevPair.$1 ||
          res.$2 != prevPair.$2);
  if (switchedContent) {
    // Clear manual offset/tempo tuned for the previous provider so the newly
    // selected provider starts cleanly at its native timestamps.
    if (peekLyricsOffset(trackKey).abs() > 1e-6) {
      await setLyricsOffset(trackKey, 0.0);
    }
    if ((peekLyricsTempo(trackKey) - 1.0).abs() > 1e-6) {
      await setLyricsTempo(trackKey, 1.0);
    }
    if (actualDurationSec != null && actualDurationSec > 10.0) {
      realignCachedLyricsWithDuration(t, actualDurationSec);
    }
  }

  return peekCachedLyrics(t) ?? res ?? prevPair;
}

@visibleForTesting
void clearLyricsMemoryCache() {
  _lyricsMemCache.clear();
  _lyricsInFlight.clear();
  _lyricsOffsetsMem.clear();
  _lyricsTempoMem.clear();
  _lyricHitCache.clear();
  _lyricHitInFlight.clear();
}

@visibleForTesting
void seedLyricsMemoryCache(
  Track t,
  (LyricsData, String?)? value, {
  int alt = 0,
}) {
  _putLyricsCache(lyricsTrackKey(t), value, alt);
  lyricsRevision.value++;
}

Future<(LyricsData, String?)?> _fetchServerLyrics(
  Track t, {
  required bool refresh,
  required int alt,
}) async {
  final path = Uri(
    path: '/api/music/lyrics',
    queryParameters: {
      'title': t.title,
      'artist': t.artist,
      'source': t.source,
      'id': t.id,
      if (t.durationSec > 0) 'duration': '${t.durationSec.round()}',
      if (t.durationSec > 0) 'dur': '${t.durationSec.round()}',
      if (refresh) 'refresh': '1',
      if (alt > 0) 'alt': '$alt',
    },
  ).toString();

  final r = await Api.instance.get(
    path,
    noCache: refresh,
    timeout: const Duration(seconds: 6),
  );
  final raw = r['lyrics'];
  if (raw is! Map<String, dynamic>) return null;
  final parsed = LyricsData.fromJson(raw);
  if (parsed.isEmpty) return null;
  final aligned = alignLyrics(parsed, t);
  if (aligned.isEmpty) return null;
  final label = formatLyricsProvider(aligned.provider) ?? 'LRCLIB';
  return (aligned, label);
}

Future<(LyricsData, String?)?> _fetchLocalFfiLyrics(Track t) async {
  if (kIsWeb) return null;
  try {
    final local = await lyrics(
      title: t.title,
      artist: t.artist,
      durationSec: t.durationSec,
    );
    if (local == null) return null;
    // Local Rust FFI (`crates/lyrics` v2) already verifies/aligns duration internally.
    final data = LyricsData.fromSongLyrics(
      local,
      provider: 'lrclib',
      aligned: true,
    );
    if (data.isEmpty) return null;
    return (data, 'LRCLIB');
  } catch (_) {
    return null;
  }
}

Future<(LyricsData, String?)?> _resolveLyricsWaterfall(
  Track t, {
  required bool refresh,
  required int alt,
}) async {
  (LyricsData, String?)? plainFallback;

  // 1. Native local sidecar `<stem>.lrc` (highest priority for local audio files when synced).
  if (!kIsWeb && (!refresh || alt == 0)) {
    final sidecar = await tryLoadLocalSidecarLrc(t);
    if (sidecar != null && sidecar.isNotEmpty) {
      final label = formatLyricsProvider('local') ?? 'LRC';
      if (sidecar.synced.isNotEmpty || sidecar.instrumental) {
        return (sidecar, label);
      }
      plainFallback = (sidecar, label);
    }
  }

  // Web cannot call upstream lyrics hosts directly because of browser CORS: keep server-first.
  if (kIsWeb) {
    try {
      final serverHit = await _fetchServerLyrics(t, refresh: refresh, alt: alt);
      if (serverHit != null) return serverHit;
    } catch (_) {}
    return plainFallback;
  }

  // 2. Native Variant A (Client-First): direct multi-provider lookup on-device
  //    (LRCLIB + Musixmatch + YouTube Music MPLY + NetEase + Genius + 7-day disk cache).
  final anchorInitial = (alt > 0 && peekLyricsAlt(t) == 0)
      ? peekCachedLyrics(t)
      : null;
  final forceNetReload = refresh && alt == 0 && !isClientLyricsPoolWarm(t);
  (LyricsData, String?)? clientHit;
  try {
    clientHit = await resolveLyricsLocally(
      t,
      refresh: refresh,
      alt: alt,
      anchorInitial: anchorInitial,
      forceNetworkReload: forceNetReload,
    );
    if (clientHit != null) {
      final data = clientHit.$1;
      if (alt > 0 || isClientLyricsPoolWarm(t) || data.instrumental || data.synced.isNotEmpty) {
        return clientHit;
      }
      plainFallback ??= clientHit;
    }
  } catch (_) {}

  // 3. Local Rust FFI LRCLIB fallback (only on `alt == 0` — Rust FFI has no `alt`
  //    concept and must never overwrite an alternate provider slot).
  if (alt == 0 && (clientHit == null || !refresh)) {
    final ffiHit = await _fetchLocalFfiLyrics(t);
    if (ffiHit != null) {
      if (ffiHit.$1.synced.isNotEmpty ||
          ffiHit.$1.instrumental ||
          plainFallback == null) {
        return ffiHit;
      }
    }
  }

  // 4. Server fallback (`/api/music/lyrics`) ONLY when local missed or only found plain text
  //    AND the user has an active server session (skipped when a warm local pool already served `alt`).
  if (Api.instance.signedIn && !(alt > 0 && isClientLyricsPoolWarm(t))) {
    try {
      final serverHit = await _fetchServerLyrics(t, refresh: refresh, alt: alt);
      if (serverHit != null) {
        final data = serverHit.$1;
        if (alt > 0 ||
            data.instrumental ||
            data.synced.isNotEmpty ||
            plainFallback == null) {
          return serverHit;
        }
      }
    } catch (_) {}
  }

  return plainFallback;
}

/// Fetches lyrics for [t] with shared LRU caching, in-flight Future deduplication,
/// local `.lrc` sidecar support, Variant A Client-First multi-provider lookup on
/// native platforms, and automatic `/api/music/lyrics` server fallback.
Future<(LyricsData, String?)?> fetchLyricsWithFallback(
  Track t, {
  bool refresh = false,
  int alt = 0,
}) {
  final trackKey = lyricsTrackKey(t);
  final normalizedAlt = alt < 0 ? 0 : alt;

  if (!refresh && normalizedAlt == 0) {
    final cached = _lyricsMemCache[trackKey];
    if (cached != null) {
      final age = DateTime.now().millisecondsSinceEpoch - cached.storedAtMs;
      final ttl = cached.value == null ? _missTtlMs : _hitTtlMs;
      if (age <= ttl) {
        // Promote to MRU end.
        _lyricsMemCache.remove(trackKey);
        _lyricsMemCache[trackKey] = cached;
        unawaited(_addAutoTiming(t, cached));
        return Future.value(cached.value);
      }
      _lyricsMemCache.remove(trackKey);
    }
  }

  final flightKey = '$trackKey|r=${refresh ? 1 : 0}|alt=$normalizedAlt';
  final existing = _lyricsInFlight[flightKey];
  if (existing != null) return existing;

  late final Future<(LyricsData, String?)?> fut;
  fut = () async {
    try {
      final res = await _resolveLyricsWaterfall(
        t,
        refresh: refresh,
        alt: normalizedAlt,
      );
      final prev = _lyricsMemCache[trackKey]?.value;
      // On manual refresh/alt switch, keep existing good lyrics in cache if the alternate slot was empty.
      if (res != null || prev == null) {
        _putLyricsCache(trackKey, res, normalizedAlt);
        unawaited(_addAutoTiming(t, _lyricsMemCache[trackKey]!));
        if (res != prev) {
          lyricsRevision.value++;
        }
      }
      return res;
    } finally {
      if (identical(_lyricsInFlight[flightKey], fut)) {
        _lyricsInFlight.remove(flightKey);
      }
    }
  }();

  _lyricsInFlight[flightKey] = fut;
  return fut;
}

// ───────────────────────── Lyric-line search («Похоже, это строчка из…»)

List<String> _words(String s) => s
    .toLowerCase()
    .replaceAll('ё', 'е')
    .replaceAll(RegExp(r"[^\p{L}\p{N}' ]+", unicode: true), ' ')
    .split(RegExp(r'\s+'))
    .where((w) => w.isNotEmpty)
    .toList();

/// The lyric line (or two adjacent lines) holding most of [query]'s words, if it holds
/// at least three quarters of them.
String? matchLine(String lyricsText, String query) {
  final want = _words(query);
  if (want.length < 4) return null;
  final lines = lyricsText.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
  String? best;
  var bestScore = 0.0;
  for (var i = 0; i < lines.length; i++) {
    for (final cand in [lines[i], if (i + 1 < lines.length) '${lines[i]} ${lines[i + 1]}']) {
      final have = _words(cand).toSet();
      final score = want.where(have.contains).length / want.length;
      if (score > bestScore + 1e-9 || (score == bestScore && best != null && cand.length < best.length)) {
        bestScore = score;
        best = cand;
      }
    }
  }
  return bestScore >= .75 ? best : null;
}

class _LyricHitCacheItem {
  const _LyricHitCacheItem(this.value, this.storedAtMs);
  final (Track, String)? value;
  final int storedAtMs;
}

const _maxLyricHitCache = 64;
const _lyricHitTtlMs = 30 * 60 * 1000;
const _lyricHitMissTtlMs = 30 * 1000;

final LinkedHashMap<String, _LyricHitCacheItem> _lyricHitCache =
    LinkedHashMap<String, _LyricHitCacheItem>();
final Map<String, Future<(Track, String)?>> _lyricHitInFlight =
    <String, Future<(Track, String)?>>{};

void _putLyricHitCache(String key, (Track, String)? value) {
  _lyricHitCache.remove(key);
  while (_lyricHitCache.length >= _maxLyricHitCache) {
    _lyricHitCache.remove(_lyricHitCache.keys.first);
  }
  _lyricHitCache[key] = _LyricHitCacheItem(
    value,
    DateTime.now().millisecondsSinceEpoch,
  );
}

Future<(Track, String)?> findLyricHit(String query) {
  final q = query.trim();
  if (_words(q).length < 4) return Future.value(null);
  final key = q.toLowerCase();

  final cached = _lyricHitCache[key];
  if (cached != null) {
    final age = DateTime.now().millisecondsSinceEpoch - cached.storedAtMs;
    final ttl = cached.value == null ? _lyricHitMissTtlMs : _lyricHitTtlMs;
    if (age <= ttl) {
      _lyricHitCache.remove(key);
      _lyricHitCache[key] = cached;
      return Future.value(cached.value);
    }
    _lyricHitCache.remove(key);
  }

  final existing = _lyricHitInFlight[key];
  if (existing != null) return existing;

  late final Future<(Track, String)?> fut;
  fut = () async {
    try {
      final res = await _find(q);
      _putLyricHitCache(key, res);
      return res;
    } finally {
      if (identical(_lyricHitInFlight[key], fut)) {
        _lyricHitInFlight.remove(key);
      }
    }
  }();
  _lyricHitInFlight[key] = fut;
  return fut;
}

Future<(Track, String)?> _find(String q) async {
  // Native Variant A (Client-First): search YouTube locally and check lyrics directly on-device.
  if (!kIsWeb) {
    try {
      final found = await searchIn(query: q, source: 'youtube');
      for (final t in found.take(3)) {
        try {
          final res = await fetchLyricsWithFallback(t);
          final l = res?.$1;
          if (l == null) continue;
          final text = l.synced.isNotEmpty
              ? l.synced.map((x) => x.text).join('\n')
              : l.plain;
          final line = matchLine(text, q);
          if (line != null) return (t, line);
        } catch (_) {}
      }
    } catch (_) {}
  }

  // Fallback to server (or primary on Web where direct upstream fetch is blocked by CORS).
  if (kIsWeb || Api.instance.signedIn) {
    try {
      final r = await Api.instance
          .get('/api/music/lyric-hit?q=${Uri.encodeQueryComponent(q)}');
      final hit = r['hit'];
      if (hit is Map<String, dynamic> && hit['track'] is Map<String, dynamic>) {
        final line = (hit['line'] as String? ?? '').trim();
        final t = await trackFromServerJson(hit['track'] as Map<String, dynamic>);
        if (t != null && line.isNotEmpty) return (t, line);
      }
    } catch (_) {}
  }

  return null;
}
