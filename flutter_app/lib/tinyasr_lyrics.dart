import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import 'lyric_timing.dart';
import 'local_http.dart';
import 'src/rust/api/library.dart' show LyricLine;

const _limit = 4096;
final _word = RegExp(r"[\p{L}\p{N}]+(?:['’ʼ][\p{L}\p{N}]+)*", unicode: true);
final _punctuation = RegExp(r"[^\p{L}\p{N}]", unicode: true);
String _normalize(String word) =>
    word.toLowerCase().replaceAll('ё', 'е').replaceAll(_punctuation, '');
Iterable<String> _tokens(String text) =>
    _word.allMatches(text).map((m) => _normalize(m[0]!));

typedef HeardWord = ({String text, double start, double end});

/// Weighted longest common subsequence. Keep only the traceback matrix and
/// one score row. Prefer longer words over incidental matches on articles.
List<int> _matches(List<String> source, List<String> heard) {
  final width = heard.length;
  final steps = Uint8List(source.length * width);
  final scores = Uint16List(width + 1);
  for (var i = 0; i < source.length; i++) {
    final weight = source[i].length >= 4 ? 3 : 1;
    var diagonal = 0;
    for (var j = 0; j < width; j++) {
      final up = scores[j + 1];
      final left = scores[j];
      final best = math.max(up, left);
      final pos = i * width + j;
      if (source[i] == heard[j] && diagonal + weight > best) {
        scores[j + 1] = diagonal + weight;
        steps[pos] = 2;
      } else {
        scores[j + 1] = best;
        steps[pos] = left > up ? 1 : 0;
      }
      diagonal = up;
    }
  }
  final result = List.filled(source.length, -1);
  var i = source.length;
  var j = width;
  while (i > 0 && j > 0) {
    final step = steps[(i - 1) * width + j - 1];
    if (step == 2) {
      result[--i] = --j;
    } else if (step == 1) {
      j--;
    } else {
      i--;
    }
  }
  return result;
}

/// Keep provider line timestamps and enhanced LRC intact. For each missing
/// timeline, match only words inside its own interval, including repeated choruses.
List<LyricLine> _markLines(
  List<LyricLine> lines,
  List<HeardWord> words,
  double duration,
) {
  final output = <LyricLine>[];
  var cursor = 0;
  var changed = false;
  var budget = _limit;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final start = line.timeSec;
    final stop = i + 1 < lines.length
        ? math.min(duration, lines[i + 1].timeSec)
        : duration;
    while (cursor < words.length && words[cursor].start < start - .15) {
      cursor++;
    }
    final window = <HeardWord>[];
    for (var j = cursor; j < words.length && words[j].start < stop; j++) {
      final w = words[j];
      if (w.end > start && w.end > w.start) window.add(w);
    }
    final marks = <String, List<LyricMark>>{};
    for (final part in line.text.split('\n')) {
      if (window.isEmpty ||
          (line is TimedLyricLine && (line.marks[part]?.isNotEmpty ?? false))) {
        continue;
      }
      final spans = _word.allMatches(part).take(budget + 1).toList();
      budget -= spans.length;
      if (budget < 0) return [];
      if (spans.isEmpty) continue;
      final matched = _matches(_tokens(part).toList(), [
        for (final w in window) _normalize(w.text),
      ]);
      final hits = matched.where((j) => j >= 0).length;
      if (hits * 2 < spans.length || hits < math.min(2, spans.length)) continue;
      final points = <LyricMark>[];
      var offset = 0;
      var pos = 0;
      for (var k = 0; k < spans.length; k++) {
        if (matched[k] < 0) continue;
        final word = window[matched[k]];
        final span = spans[k];
        offset += part.substring(pos, span.start).characters.length;
        points.add((offset: offset, seconds: math.max(start, word.start)));
        offset += span[0]!.characters.length;
        pos = span.end;
        points.add((offset: offset, seconds: math.min(stop, word.end)));
      }
      marks[part] = points;
    }
    if (marks.isEmpty) {
      output.add(line);
    } else {
      changed = true;
      output.add(
        TimedLyricLine(start, line.text, {
          if (line is TimedLyricLine) ...line.marks,
          ...marks,
        }),
      );
    }
  }
  return changed ? output : [];
}

List<LyricLine> alignTinyAsr(
  String plain,
  List<HeardWord> words,
  double duration, {
  List<LyricLine> synced = const [],
}) {
  if (words.isEmpty ||
      words.length > _limit ||
      duration <= 0 ||
      !duration.isFinite) {
    return [];
  }
  final valid = words
      .where(
        (w) =>
            w.start.isFinite &&
            w.end.isFinite &&
            w.start >= 0 &&
            w.start < duration &&
            w.end > w.start,
      )
      .toList();
  if (synced.isNotEmpty) return _markLines(synced, valid, duration);
  final lines = _alignPlain(plain, valid, duration);
  final marked = _markLines(lines, valid, duration);
  return marked.isEmpty ? lines : marked;
}

List<LyricLine> _alignPlain(
  String plain,
  List<HeardWord> words,
  double duration,
) {
  final rows = <({String text, int begin, int end})>[];
  final source = <String>[];
  for (final raw in const LineSplitter().convert(plain)) {
    final text = raw.trim();
    if (text.startsWith('[') && text.endsWith(']')) continue;
    final begin = source.length;
    source.addAll(_tokens(text).take(_limit + 1));
    if (source.length > _limit) return [];
    if (source.length > begin) {
      rows.add((text: text, begin: begin, end: source.length));
    }
  }
  if (rows.isEmpty) return [];
  final heard = <String>[];
  final times = <HeardWord>[];
  for (final word in words) {
    for (final token in _tokens(word.text)) {
      if (heard.length == _limit) return [];
      heard.add(token);
      times.add(word);
    }
  }
  final matches = _matches(source, heard);
  final count = matches.where((m) => m >= 0).length;
  // Missing verses and repeated hooks can dominate the written text. Accept
  // sparse transcripts only with diverse anchors across the whole song.
  final strong = [
    for (var i = 0; i < matches.length; i++)
      if (matches[i] >= 0 && source[i].length >= 4) i,
  ];
  final distributed =
      count * 5 >= source.length &&
      count * 2 >= heard.length &&
      strong.map((i) => source[i]).toSet().length >= 12 &&
      strong.first * 3 < source.length &&
      strong.last * 3 >= source.length * 2 &&
      times[matches[strong.last]].start - times[matches[strong.first]].start >=
          duration * .45;
  if ((count < 4 && count != source.length) ||
      (count * 3 < source.length && !distributed) ||
      count * 4 < heard.length) {
    return [];
  }

  final starts = List<double>.filled(rows.length, -1);
  var anchors = 0;
  var previous = -1;
  var lastEnd = 0.0;
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    var first = -1;
    var weight = 0;
    var end = 0.0;
    for (var j = row.begin; j < row.end; j++) {
      if (matches[j] < 0) continue;
      if (first < 0) first = j;
      weight += source[j].length >= 4 ? 3 : 1;
      end = times[matches[j]].end;
    }
    if (first < 0 || (weight < 2 && row.end - row.begin > 1)) continue;
    final time = times[matches[first]].start;
    final lead = math.min(3, first - row.begin) * 0.2;
    final start = math.max(0.0, time - lead);
    if (previous >= 0 && start <= starts[previous]) continue;
    starts[i] = start;
    anchors++;
    // Fill unmatched rows only where the recording has room for them.
    if (previous + 1 < i) {
      final left = previous < 0
          ? math.max(0.0, start - 3 * i)
          : starts[previous];
      final base = math.max(previous, 0);
      final step = (start - left) / (i - base);
      if (step < 0.15) return [];
      for (var k = previous + 1; k < i; k++) {
        starts[k] = left + step * (k - base);
      }
    }
    previous = i;
    lastEnd = end;
  }
  if (anchors < math.min(2, rows.length)) return [];
  final remaining = rows.length - 1 - previous;
  if (remaining > 0) {
    final step = math.min(3.0, (duration - starts[previous]) / (remaining + 1));
    if (step < 0.15) return [];
    final next = math.min(
      duration - step * remaining,
      math.max(lastEnd, starts[previous] + step),
    );
    for (var i = 0; i < remaining; i++) {
      starts[previous + i + 1] = next + i * step;
    }
  }
  return List.generate(
    rows.length,
    (i) => LyricLine(timeSec: starts[i], text: rows[i].text),
  );
}

List<LyricLine> _decodeAndAlign((String, Uint8List, List<LyricLine>) job) {
  final data = jsonDecode(utf8.decode(job.$2)) as List;
  final words = [
    for (final w in data[1] as List)
      (
        text: w[0] as String,
        start: (w[1] as num).toDouble(),
        end: (w[2] as num).toDouble(),
      ),
  ];
  return alignTinyAsr(
    job.$1,
    words,
    (data[0] as num).toDouble(),
    synced: job.$3,
  );
}

Future<List<LyricLine>?> requestTinyAsr(
  String url,
  String plain,
  List<LyricLine> synced,
  bool Function() current, {
  void Function(bool waiting)? onWaiting,
}) async {
  final uri = Uri.tryParse(url);
  if (kIsWeb ||
      uri == null ||
      uri.scheme != 'http' ||
      uri.host != '127.0.0.1' ||
      !uri.path.startsWith('/t/')) {
    return null;
  }
  final endpoint = uri.replace(
    path: uri.path.replaceFirst('/t/', '/asr/'),
    query: '',
  );
  final client = createLocalDirectHttpClient();
  try {
    // Playback may still be writing the cache when lyrics arrive.
    for (var attempt = 0; attempt < 64; attempt++) {
      final delay = attempt == 0 ? 0 : (attempt < 5 ? 2 : 5);
      if (delay > 0) await Future<void>.delayed(Duration(seconds: delay));
      if (!current()) return null;
      if (attempt > 0) {
        final probe = await client
            .head(endpoint)
            .timeout(const Duration(seconds: 5));
        if (probe.statusCode == 404) continue;
        if (!current()) return null;
      }
      onWaiting?.call(false);
      final response = await client
          .get(endpoint)
          .timeout(const Duration(minutes: 5));
      if (response.statusCode == 404) {
        if (current()) onWaiting?.call(true);
        continue;
      }
      if (response.statusCode != 200 || !current()) return null;
      return await compute(_decodeAndAlign, (
        plain,
        response.bodyBytes,
        synced,
      ));
    }
    return null;
  } finally {
    client.close();
  }
}
