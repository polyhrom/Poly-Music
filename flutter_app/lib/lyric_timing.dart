import 'dart:math' as math;

import 'package:flutter/widgets.dart' show StringCharacters;

import 'src/rust/api/library.dart' show LyricLine;

typedef LyricHighlight = ({int end, int next, double fraction});

typedef LyricMark = ({int offset, double seconds});

/// Separate timelines for simultaneous lines (e.g. original and translation).
class TimedLyricLine extends LyricLine {
  final Map<String, List<LyricMark>> marks;

  TimedLyricLine(double startSec, String text, this.marks)
    : super(timeSec: startSec, text: text);

  static LyricLine fromJson(Map item) {
    final time = (item['time_sec'] as num?)?.toDouble() ?? 0.0;
    final text = (item['text'] as String?) ?? '';
    final marks = <String, List<LyricMark>>{};
    if (item['marks'] case Map raw) {
      for (final part in text.split('\n')) {
        if (raw[part] case List entries) {
          marks[part] = [
            for (final entry in entries)
              if (entry case [int offset, num seconds])
                (offset: offset, seconds: seconds.toDouble()),
          ];
        }
      }
    }
    return marks.isEmpty
        ? LyricLine(timeSec: time, text: text)
        : TimedLyricLine(time, text, marks);
  }

  LyricLine scaled(double ratio, double start) => TimedLyricLine(start, text, {
    for (final entry in marks.entries)
      entry.key: [
        for (final m in entry.value)
          (offset: m.offset, seconds: m.seconds * ratio),
      ],
  });
}

Map<String, dynamic> lyricLineJson(LyricLine line) => {
  'time_sec': line.timeSec,
  'text': line.text,
  if (line is TimedLyricLine)
    'marks': {
      for (final e in line.marks.entries)
        e.key: [
          for (final m in e.value) [m.offset, m.seconds],
        ],
    },
};

/// Interpolate between enhanced LRC boundaries. For an untimed tail use
/// Moka's 85 ms per character with a short gap before the next cue.
class LyricTiming {
  final List<int> _ends = [0];
  final List<LyricMark> _points = [];

  LyricTiming(LyricLine line, String text, double? next) {
    for (final cluster in text.characters) {
      _ends.add(_ends.last + cluster.length);
    }
    final count = _ends.length - 1;
    _points.add((offset: 0, seconds: line.timeSec));
    if (line is TimedLyricLine) {
      for (final mark in line.marks[text] ?? const <LyricMark>[]) {
        if (mark.offset < _points.last.offset ||
            mark.offset > count ||
            !mark.seconds.isFinite ||
            mark.seconds < _points.last.seconds ||
            (next != null && mark.seconds > next)) {
          continue;
        }
        _points.add(mark);
      }
    }
    final last = _points.last;
    if (last.offset < count) {
      var span = (count - last.offset) * .085;
      if (next != null) span = math.min(span, next - last.seconds - .15);
      span = math.max(.25, span);
      if (next != null) span = math.min(span, next - last.seconds);
      _points.add((offset: count, seconds: last.seconds + span));
    }
  }

  /// UTF-16 boundary safe for substring, including emoji and combining accents.
  int highlightedEnd(double seconds) => _ends[_progress(seconds).round()];

  LyricHighlight highlight(double seconds, {required bool smooth}) {
    final progress = _progress(seconds);
    final index = smooth ? progress.floor() : progress.round();
    return (
      end: _ends[index],
      next: _ends[smooth && index < _ends.length - 1 ? index + 1 : index],
      fraction: smooth ? progress - index : 0.0,
    );
  }

  double _progress(double seconds) {
    if (seconds < _points.first.seconds) return 0;
    var start = _points.first;
    for (var i = 1; i < _points.length; i++) {
      final end = _points[i];
      if (seconds < end.seconds) {
        final fraction =
            (seconds - start.seconds) / (end.seconds - start.seconds);
        return start.offset + (end.offset - start.offset) * fraction;
      }
      start = end;
    }
    return (_ends.length - 1).toDouble();
  }
}
