import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/audio.dart' show PolyPlayerView;
import 'package:poly_music/karaoke_text.dart';
import 'package:poly_music/lyric_hit.dart';
import 'package:poly_music/lyric_timing.dart';

class _Player implements PolyPlayerView {
  @override
  Duration position = Duration.zero;
  @override
  bool playing = true;
  final positions = StreamController<Duration>.broadcast();
  final states = StreamController<bool>.broadcast();
  @override
  Stream<Duration> get positionStream => positions.stream;
  @override
  Stream<bool> get playingStream => states.stream;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'Enhanced LRC survives repeat, offset, translation, cache and scaling',
    () {
      final data = parseLrcContent('''
[offset:+500]
[00:02.00][00:12.00]<00:03.00>АБ<00:05.00>ВГ<00:06.00>
[00:02.01]ABCD
''')!;
      final cached = LyricsData.fromJson(
        jsonDecode(
          jsonEncode({'synced': data.synced.map(lyricLineJson).toList()}),
        ),
      );
      final first = cached.synced.first as TimedLyricLine;
      expect(first.text, 'АБВГ\nABCD');
      final timing = LyricTiming(first, 'АБВГ', 11.5);
      expect(timing.highlightedEnd(2.4), 0);
      expect(timing.highlightedEnd(3.5), 1);
      expect(timing.highlightedEnd(5), 3);
      expect(
        LyricTiming(first.scaled(2, 3), 'АБВГ', null).highlightedEnd(7),
        1,
      );
      expect(
        LyricTiming(cached.synced.last, 'АБВГ', null).highlightedEnd(13.5),
        1,
      );
    },
  );

  test('Plain LRC respects graphemes and the next line', () {
    const line = LyricLine(timeSec: 1, text: 'е́👋🏽аб');
    final timing = LyricTiming(line, line.text, null);
    expect(timing.highlightedEnd(1.085), 'е́'.length);
    expect(timing.highlightedEnd(1.17), 'е́👋🏽'.length);
    expect(
      LyricTiming(line, line.text, 1.4).highlightedEnd(1.25),
      line.text.length,
    );
  });

  test('Smooth highlight fades a whole grapheme between cues', () {
    const line = LyricLine(timeSec: 0, text: 'А👋🏽БВ');
    final timing = LyricTiming(line, line.text, null);
    final mid = timing.highlight(.1275, smooth: true);
    expect(mid.end, 1);
    expect(line.text.substring(mid.end, mid.next), '👋🏽');
    expect(mid.fraction, closeTo(.5, .0001));
    expect(timing.highlight(.17, smooth: true).end, mid.next);
    expect(timing.highlight(1, smooth: true).end, line.text.length);
  });

  testWidgets(
    'Playback, pause and backward seek update the highlighted prefix',
    (tester) async {
      final player = _Player();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: KaraokeText(
            player: player,
            lines: const [LyricLine(timeSec: 0, text: 'АБВГ')],
            index: 0,
            offsetSec: .2,
            tempo: 1,
            child: const Text(
              'АБВГ',
              style: TextStyle(color: Color(0xFFFFFFFF)),
            ),
          ),
        ),
      );
      String prefix() =>
          (tester.widget<Text>(find.byType(Text)).textSpan as TextSpan)
              .children!
              .first
              .toPlainText();
      expect(prefix(), '');
      player.position = const Duration(milliseconds: 170);
      await tester.pump(const Duration(milliseconds: 170));
      expect(prefix(), 'АБ');
      player.states.add(player.playing = false);
      await tester.pump();
      player.positions.add(player.position = Duration.zero);
      await tester.pump();
      await tester.pump();
      expect(prefix(), '');
      await player.positions.close();
      await player.states.close();
    },
  );
}
