import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/lyric_hit.dart';
import 'package:poly_music/lyric_timing.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/tinyasr_lyrics.dart';

void main() {
  const words = [
    (text: 'Елка,', start: 2.0, end: 2.8),
    (text: 'зимой', start: 3.0, end: 3.8),
    (text: 'елка', start: 8.0, end: 8.8),
    (text: 'зимой!', start: 9.0, end: 10.0),
  ];
  const plain = '[Припев]\nЁлка зимой\nТихая ночь\nЁлка зимой';
  test(
    'matches repeated lines, interpolates gaps and highlights graphemes',
    () {
      final lines = alignTinyAsr(plain, words, 12);
      expect(lines.map((l) => l.timeSec), [2, 5, 8]);
      expect(lines.first.text, 'Ёлка зимой');
      final timing = LyricTiming(lines.first, lines.first.text, 5);
      expect(timing.highlightedEnd(2.4), 2);
      expect(timing.highlightedEnd(3.8), 10);
      expect(lines.last, isA<TimedLyricLine>());
    },
  );
  test('preserves provider cue times and existing karaoke', () {
    final first = TimedLyricLine(1.0, 'Ёлка зимой', {
      'Ёлка зимой': [(offset: 0, seconds: 1.8)],
    });
    final lines = alignTinyAsr(
      '',
      words,
      12,
      synced: [
        first,
        const LyricLine(timeSec: 7.5, text: 'Ёлка зимой'),
      ],
    );
    expect(lines.first, same(first));
    expect(lines.last.timeSec, 7.5);
    expect(
      (lines.last as TimedLyricLine).marks['Ёлка зимой']!.first.seconds,
      8,
    );
  });
  test('rejects noise and weak matches', () {
    expect(alignTinyAsr(plain, [], 12), isEmpty);
    expect(alignTinyAsr('Весна пришла\nСнова тепло', words, 12), isEmpty);
    expect(alignTinyAsr(plain, words.take(1).toList(), 12), isEmpty);
  });

  test('accepts distributed distinct anchors but not a repeated word', () {
    List<LyricLine> align(bool repeat) {
      String token(int i) => repeat ? 'echo' : 'anchor$i';
      final rows = [
        for (var i = 0; i < 15; i++) '${token(i)} first second third',
      ];
      return alignTinyAsr(rows.join('\n'), [
        for (var i = 0; i < rows.length; i++)
          (text: token(i), start: i * 3.0, end: i * 3.0 + .5),
      ], 45);
    }

    expect(align(false), hasLength(15));
    expect(align(true), isEmpty);
  });

  for (final stale in [false, true]) {
    test('background cache update, provider changed = $stale', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      addTearDown(clearLyricsMemoryCache);
      final track = Track(
        source: 'local',
        id: 'song',
        title: 'test',
        artist: 'test',
        durationSec: 12,
        url: 'http://127.0.0.1:${server.port}/t/token/local/12',
      );
      seedLyricsMemoryCache(track, (const LyricsData(plain: plain), 'local'));
      final request = server.first;
      final initial = await fetchLyricsWithFallback(track);
      expect(initial!.$1.synced, isEmpty);
      final req = await request.timeout(const Duration(seconds: 4));
      expect(timingStatusFor(track)!.value, LyricTimingStatus.recognizing);
      expect(req.uri.path, '/asr/token/local/12');
      if (stale) {
        seedLyricsMemoryCache(track, (const LyricsData(plain: 'new'), 'next'));
      }
      final changed = Completer<void>();
      void listener() => changed.complete();
      lyricsRevision.addListener(listener);
      addTearDown(() => lyricsRevision.removeListener(listener));
      req.response.write(
        jsonEncode([
          12,
          [
            for (final w in words) [w.text, w.start, w.end],
          ],
        ]),
      );
      await req.response.close();
      if (stale) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(peekCachedLyrics(track)!.$2, 'next');
        expect(changed.isCompleted, isFalse);
      } else {
        await changed.future.timeout(const Duration(seconds: 4));
        expect(timingStatusFor(track)!.value, LyricTimingStatus.done);
        expect(peekCachedLyrics(track)!.$1.synced.first, isA<TimedLyricLine>());
      }
    });
  }
}
