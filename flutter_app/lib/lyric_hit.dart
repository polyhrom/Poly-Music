// «Похоже, это строчка из…» & unified lyrics lookup:
// - Native sidecar `.lrc` parser (`[mm:ss.xx]`, `[mm:ss:xx]`, `[hh:mm:ss.xx]`, `[mm.ss.xx]`,
//   `[offset:+/-ms]`, `<mm:ss.xx>` karaoke tag stripping, untimed interlude interpolation,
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
import 'client_lyrics_resolver.dart' show resolveLyricsLocally;
import 'i18n.dart';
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
          LyricLine(
            timeSec: (item['time_sec'] as num?)?.toDouble() ?? 0.0,
            text: (item['text'] as String?) ?? '',
          ),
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

// ───────────────────────── Smart duration & speed alignment

final RegExp _spedUpRe = RegExp(
  r'(sped\s*up|speed\s*up|nightcore|fast\s*version|ускор)',
  caseSensitive: false,
  unicode: true,
);
final RegExp _slowedRe = RegExp(
  r'(slowed|reverb|daycore|chopped|замедл)',
  caseSensitive: false,
  unicode: true,
);

/// Aligns or validates [raw] synced cues against [t]'s duration and speed-variant hints:
/// - Never double-scales when `raw.speedScaled || raw.aligned`.
/// - Keeps `synced` 1:1 within `±8s` studio padding.
/// - Scales timestamps proportionally for verified `sped up` (`0.62..0.93`) and
///   `slowed`/`reverb` (`1.07..1.55`) edits.
/// - Preserves `synced` 1:1 on Music Video / upload outro tails (`td > ld && td - ld <= 40s`).
/// - Downgrades unexplained cut mismatches to unsynced `plain` rather than showing desynced lines.
LyricsData alignLyrics(LyricsData raw, Track t) {
  if (raw.synced.isEmpty) return raw;
  if (raw.speedScaled || raw.aligned) return raw;

  final td = t.durationSec;
  final lastSyncedSec = raw.synced.last.timeSec;
  final ld = (raw.duration != null && raw.duration! > 0) ? raw.duration! : lastSyncedSec;
  if (td <= 0 || ld <= 0) return raw;

  if ((td - ld).abs() <= 8.0) {
    return raw.copyWith(aligned: true);
  }

  final hay = '${t.title} ${t.artist}';
  final ratio = td / ld;
  final isSped = _spedUpRe.hasMatch(hay) && ratio >= 0.62 && ratio <= 0.93;
  final isSlow = _slowedRe.hasMatch(hay) && ratio >= 1.07 && ratio <= 1.55;
  if (isSped || isSlow) {
    final scaled = <LyricLine>[
      for (final line in raw.synced)
        LyricLine(
          timeSec: ((line.timeSec * ratio) * 100.0).round() / 100.0,
          text: line.text,
        ),
    ];
    return raw.copyWith(
      synced: scaled,
      duration: td,
      speedScaled: true,
      aligned: true,
    );
  }

  if (td > ld && (td - ld) <= 40.0) {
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
      merged[merged.length - 1] = LyricLine(
        timeSec: prev.timeSec,
        text: combined.join('\n'),
      );
    } else {
      merged.add(LyricLine(timeSec: item.timeSec, text: text));
    }
  }
  return merged;
}

class _ParsedRawRow {
  final List<double>? stamps;
  final String text;
  _ParsedRawRow(this.stamps, this.text);
}

/// Parses an `.lrc` document (supporting `[mm:ss.xx]`, `[mm:ss:xx]`, `[hh:mm:ss.xx]`,
/// `[mm.ss.xx]`, `[offset:+/-ms]`, `<mm:ss.xx>` karaoke tag stripping, untimed interlude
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
      rows.add(_ParsedRawRow(stamps, cleaned));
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
        rawCues.add(LyricLine(timeSec: adjustTs(st), text: r.text));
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

class _LyricsCacheItem {
  final (LyricsData, String?)? value;
  final int storedAtMs;
  final int alt;
  const _LyricsCacheItem(this.value, this.storedAtMs, this.alt);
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

/// Cycles to the next lyrics provider/candidate (`alt` `0 -> 1 -> 2 -> 0`) and forces a fresh fetch.
Future<(LyricsData, String?)?> cycleTrackLyricsProvider(Track t) {
  final nextAlt = (peekLyricsAlt(t) + 1) % 3;
  return fetchLyricsWithFallback(t, refresh: true, alt: nextAlt);
}

@visibleForTesting
void clearLyricsMemoryCache() {
  _lyricsMemCache.clear();
  _lyricsInFlight.clear();
  _lyricsOffsetsMem.clear();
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
  (LyricsData, String?)? clientHit;
  try {
    clientHit = await resolveLyricsLocally(t, refresh: refresh, alt: alt);
    if (clientHit != null) {
      final data = clientHit.$1;
      if (alt > 0 || data.instrumental || data.synced.isNotEmpty) {
        return clientHit;
      }
      plainFallback ??= clientHit;
    }
  } catch (_) {}

  // 3. Local Rust FFI LRCLIB fallback (fast offline/local check when direct HTTP missed or only found plain).
  if (clientHit == null || (alt == 0 && !refresh)) {
    final ffiHit = await _fetchLocalFfiLyrics(t);
    if (ffiHit != null) {
      if (alt > 0 ||
          ffiHit.$1.synced.isNotEmpty ||
          ffiHit.$1.instrumental ||
          plainFallback == null) {
        return ffiHit;
      }
    }
  }

  // 4. Server fallback (`/api/music/lyrics`) ONLY when local missed or only found plain text
  //    AND the user has an active server session.
  if (Api.instance.signedIn) {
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

final _lyricHitCache = <String, Future<(Track, String)?>>{};

Future<(Track, String)?> findLyricHit(String query) {
  final q = query.trim();
  if (_words(q).length < 4) return Future.value(null);
  return _lyricHitCache.putIfAbsent(q.toLowerCase(), () => _find(q));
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
