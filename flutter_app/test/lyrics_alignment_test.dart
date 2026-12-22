import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/brand_icons.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/lyric_hit.dart';
import 'package:poly_music/settings_page.dart' show SettingsIcon;
import 'package:poly_music/src/rust/api/core.dart';

Track _track({
  String source = 'youtube',
  String id = 'yt-1',
  String title = 'Test Song',
  String artist = 'Test Artist',
  required double durationSec,
  String url = 'https://example.invalid/stream',
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: null,
      durationSec: durationSec,
      url: url,
    );

LyricsData _sampleSynced({
  double duration = 200.0,
  bool speedScaled = false,
  bool aligned = false,
}) =>
    LyricsData(
      plain: 'First line\nSecond line\nLast line',
      synced: const [
        LrcLine(timeSec: 10.0, text: 'First line'),
        LrcLine(timeSec: 100.0, text: 'Second line'),
        LrcLine(timeSec: 190.0, text: 'Last line'),
      ],
      duration: duration,
      provider: 'lrclib',
      speedScaled: speedScaled,
      aligned: aligned,
    );

void main() {
  setUp(() {
    appLang.value = 'ru';
    clearLyricsMemoryCache();
  });

  group('alignLyrics duration & speed-variant alignment', () {
    test('keeps synced cues 1:1 unscaled within ±8s studio padding', () {
      final raw = _sampleSynced(duration: 200.0);
      final out = alignLyrics(raw, _track(durationSec: 206.0));
      expect(out.synced.length, 3);
      expect(out.synced[0].timeSec, 10.0);
      expect(out.synced[1].timeSec, 100.0);
      expect(out.synced[2].timeSec, 190.0);
      expect(out.speedScaled, isFalse);
      expect(out.aligned, isTrue);
    });

    test('keeps synced cues 1:1 unscaled on Music Video +20s outro tail (<= +40s)', () {
      final raw = _sampleSynced(duration: 200.0);
      final out = alignLyrics(raw, _track(durationSec: 220.0));
      expect(out.synced.length, 3);
      expect(out.synced[0].timeSec, 10.0);
      expect(out.synced[2].timeSec, 190.0);
      expect(out.speedScaled, isFalse);
      expect(out.aligned, isTrue);
    });

    test('scales timestamps proportionally for sped up / nightcore tracks', () {
      final raw = _sampleSynced(duration: 200.0);
      final out = alignLyrics(
        raw,
        _track(title: 'Test Song (sped up)', durationSec: 160.0),
      );
      expect(out.synced.length, 3);
      expect(out.synced[0].timeSec, closeTo(8.0, 0.02));
      expect(out.synced[1].timeSec, closeTo(80.0, 0.02));
      expect(out.synced[2].timeSec, closeTo(152.0, 0.02));
      expect(out.speedScaled, isTrue);
      expect(out.aligned, isTrue);
    });

    test('scales timestamps proportionally for slowed + reverb tracks', () {
      final raw = _sampleSynced(duration: 200.0);
      final out = alignLyrics(
        raw,
        _track(title: 'Test Song (slowed + reverb)', durationSec: 240.0),
      );
      expect(out.synced.length, 3);
      expect(out.synced[0].timeSec, closeTo(12.0, 0.02));
      expect(out.synced[1].timeSec, closeTo(120.0, 0.02));
      expect(out.synced[2].timeSec, closeTo(228.0, 0.02));
      expect(out.speedScaled, isTrue);
      expect(out.aligned, isTrue);
    });

    test('never double-scales when speedScaled or aligned is already true', () {
      final preScaled = _sampleSynced(duration: 160.0, speedScaled: true);
      final out1 = alignLyrics(
        preScaled,
        _track(title: 'Test Song (sped up)', durationSec: 160.0),
      );
      expect(out1.synced[1].timeSec, 100.0);

      final preAligned = _sampleSynced(duration: 200.0, aligned: true);
      final out2 = alignLyrics(
        preAligned,
        _track(title: 'Test Song (slowed)', durationSec: 250.0),
      );
      expect(out2.synced[1].timeSec, 100.0);
      expect(out2.speedScaled, isFalse);
    });

    test('downgrades unexplained duration cut/extended mismatch to unsynced plain', () {
      final raw = _sampleSynced(duration: 210.0);
      final cutTrack = _track(title: 'Test Song (Radio Edit)', durationSec: 150.0);
      final outCut = alignLyrics(raw, cutTrack);
      expect(outCut.synced, isEmpty);
      expect(outCut.plain, contains('First line'));
      expect(outCut.speedScaled, isFalse);
      expect(outCut.aligned, isFalse);

      final longMix = _track(title: 'Test Song (Extended Club Mix)', durationSec: 275.0);
      final outLong = alignLyrics(raw, longMix);
      expect(outLong.synced, isEmpty);
      expect(outLong.plain, contains('Last line'));
    });

    test('scales short tracks even when |td - ld| <= 8s (fixes drift on 90-110s songs)', () {
      final rawShort = LyricsData(
        plain: 'Intro\nHook\nOutro',
        synced: const [
          LrcLine(timeSec: 10.0, text: 'Intro'),
          LrcLine(timeSec: 50.0, text: 'Hook'),
          LrcLine(timeSec: 90.0, text: 'Outro'),
        ],
        duration: 100.0,
        provider: 'lrclib',
      );
      // 7% slowed: diff = +7s (<= 8s!), MUST still scale by 1.07x
      final slowedShort = alignLyrics(
        rawShort,
        _track(title: 'Even (Slowed)', artist: 'Fixupboy', durationSec: 107.0),
      );
      expect(slowedShort.speedScaled, isTrue);
      expect(slowedShort.synced[0].timeSec, closeTo(10.7, 0.02));
      expect(slowedShort.synced[1].timeSec, closeTo(53.5, 0.02));
      expect(slowedShort.synced[2].timeSec, closeTo(96.3, 0.02));

      // 7% sped up: diff = -7s (<= 8s!), MUST still scale by 0.93x
      final spedShort = alignLyrics(
        rawShort,
        _track(title: 'Even (spedup)', artist: 'Fixupboy', durationSec: 93.0),
      );
      expect(spedShort.speedScaled, isTrue);
      expect(spedShort.synced[0].timeSec, closeTo(9.3, 0.02));
      expect(spedShort.synced[1].timeSec, closeTo(46.5, 0.02));
      expect(spedShort.synced[2].timeSec, closeTo(83.7, 0.02));
    });

    test('supports super slowed (1.75x), fast nightcore (0.54x), Russian tags & explicit Nx multipliers', () {
      final raw = _sampleSynced(duration: 200.0);

      final superSlow = alignLyrics(
        raw,
        _track(title: 'After Dark (Ultra Slow)', durationSec: 350.0),
      );
      expect(superSlow.speedScaled, isTrue);
      expect(superSlow.synced[1].timeSec, closeTo(175.0, 0.02));

      final fastNightcore = alignLyrics(
        raw,
        _track(title: 'Rockefeller Street (Найткор)', durationSec: 108.0),
      );
      expect(fastNightcore.speedScaled, isTrue);
      expect(fastNightcore.synced[1].timeSec, closeTo(54.0, 0.02));

      final ruSlow = alignLyrics(
        raw,
        _track(title: 'Трек (замедленная версия)', durationSec: 230.0),
      );
      expect(ruSlow.speedScaled, isTrue);
      expect(ruSlow.synced[1].timeSec, closeTo(115.0, 0.02));

      // Explicit multiplier when reference duration is absent (e.g., provider omitted duration)
      const noDurRaw = LyricsData(
        plain: 'First\nSecond\nLast',
        synced: [
          LrcLine(timeSec: 10.0, text: 'First'),
          LrcLine(timeSec: 80.0, text: 'Second'),
          LrcLine(timeSec: 160.0, text: 'Last'),
        ],
        provider: 'musixmatch',
      );
      final explicitSped = alignLyrics(
        noDurRaw,
        _track(title: 'Song (1.25x)', durationSec: 0),
      );
      expect(explicitSped.speedScaled, isTrue);
      expect(explicitSped.synced[0].timeSec, closeTo(8.0, 0.02));
      expect(explicitSped.synced[1].timeSec, closeTo(64.0, 0.02));
      expect(explicitSped.synced[2].timeSec, closeTo(128.0, 0.02));

      final explicitSlow = alignLyrics(
        noDurRaw,
        _track(title: 'Song [x0,8]', durationSec: 0),
      );
      expect(explicitSlow.speedScaled, isTrue);
      expect(explicitSlow.synced[0].timeSec, closeTo(12.5, 0.02));
      expect(explicitSlow.synced[1].timeSec, closeTo(100.0, 0.02));
      expect(explicitSlow.synced[2].timeSec, closeTo(200.0, 0.02));

      // False-positive guard: "SLOW DANCING IN THE DARK" and "2x2" must NOT auto-scale!
      final joji = alignLyrics(
        raw,
        _track(title: 'SLOW DANCING IN THE DARK', artist: 'Joji', durationSec: 205.0),
      );
      expect(joji.speedScaled, isFalse);
      expect(joji.synced[1].timeSec, 100.0);

      final twoByTwo = alignLyrics(
        raw,
        _track(title: '2x2 Anthem', artist: 'Artist', durationSec: 205.0),
      );
      expect(twoByTwo.speedScaled, isFalse);
    });

    test('realignCachedLyricsWithDuration scales lyrics once audio player decodes true duration', () {
      final tZeroDur = _track(
        id: 'live-dur-1',
        title: 'Problems (Slowed + Reverb)',
        artist: 'Fixupboy',
        durationSec: 0.0,
      );
      final raw = _sampleSynced(duration: 200.0);
      seedLyricsMemoryCache(tZeroDur, (raw, 'LRCLIB'));

      final changed = realignCachedLyricsWithDuration(tZeroDur, 250.0);
      expect(changed, isTrue);

      final updated = peekCachedLyrics(tZeroDur)!.$1;
      expect(updated.speedScaled, isTrue);
      expect(updated.synced[0].timeSec, closeTo(12.5, 0.02));
      expect(updated.synced[1].timeSec, closeTo(125.0, 0.02));
      expect(updated.synced[2].timeSec, closeTo(237.5, 0.02));
    });
  });

  group('Per-track lyrics tempo & full playback timeline simulation', () {
    test('clamps, snaps to 0.05x steps, notifies lyricsRevision, and simulates slowed/sped-up playback', () async {
      var bumps = 0;
      void listener() => bumps++;
      lyricsRevision.addListener(listener);
      try {
        const key = 'youtube:b6ExRiXag8k';
        expect(await getLyricsTempo(key), 1.0);

        await setLyricsTempo(key, 0.84);
        expect(peekLyricsTempo(key), closeTo(0.85, 1e-6));
        expect(formatLyricsTempo(peekLyricsTempo(key)), '0.85×');
        expect(bumps, 1);

        await setLyricsTempo(key, 2.50);
        expect(peekLyricsTempo(key), closeTo(kMaxLyricsTempo, 1e-6));

        await setLyricsTempo(key, 0.20);
        expect(peekLyricsTempo(key), closeTo(kMinLyricsTempo, 1e-6));

        await setLyricsTempo(key, 1.0);
        expect(peekLyricsTempo(key), 1.0);
      } finally {
        lyricsRevision.removeListener(listener);
      }

      // Full realistic song simulation: original lyrics at 1.00x (10 lines across 180s)
      final origLines = <LrcLine>[
        for (var i = 0; i < 10; i++)
          LrcLine(timeSec: 12.0 + i * 16.0, text: 'Verse line ${i + 1}'),
      ];

      // Scenario A: Untagged 0.80x slowed upload (vocal at 12s arrives at 15s, 156s arrives at 195s).
      // Setting manual lyrics tempo = 0.80x aligns every single line across the entire track!
      const slowTempo = 0.80;
      const slowOffset = 0.5;
      for (var i = 0; i < origLines.length; i++) {
        final expectedPlaySec = origLines[i].timeSec / slowTempo + slowOffset;
        final active = findActiveLyricIndex(
          origLines,
          expectedPlaySec + 0.05,
          offsetSec: slowOffset,
          tempo: slowTempo,
          leadSec: 0.20,
        );
        expect(active, i, reason: 'Slowed line $i mismatch at ${expectedPlaySec}s');

        // Tap-to-seek exact inverse check: tapping line i seeks to expectedPlaySec
        final seekSec = lyricSeekTargetSec(
          origLines[i].timeSec,
          offsetSec: slowOffset,
          tempo: slowTempo,
        );
        expect(seekSec, closeTo(expectedPlaySec, 0.001));
        expect(
          findActiveLyricIndex(
            origLines,
            seekSec,
            offsetSec: slowOffset,
            tempo: slowTempo,
            leadSec: 0.01,
          ),
          i,
        );
      }

      // Scenario B: Untagged 1.25x sped-up upload (vocal at 12s arrives at 9.6s, 156s arrives at 124.8s).
      const fastTempo = 1.25;
      const fastOffset = -0.5;
      for (var i = 0; i < origLines.length; i++) {
        final expectedPlaySec = origLines[i].timeSec / fastTempo + fastOffset;
        final active = findActiveLyricIndex(
          origLines,
          expectedPlaySec + 0.05,
          offsetSec: fastOffset,
          tempo: fastTempo,
          leadSec: 0.20,
        );
        expect(active, i, reason: 'Sped-up line $i mismatch at ${expectedPlaySec}s');

        final seekSec = lyricSeekTargetSec(
          origLines[i].timeSec,
          offsetSec: fastOffset,
          tempo: fastTempo,
        );
        expect(seekSec, closeTo(expectedPlaySec, 0.001));
      }
    });
  });

  group('parseLrcContent & tryLoadLocalSidecarLrc', () {
    test('parses [mm:ss:xx], [hh:mm:ss.xx], [mm.ss.xx], [offset:+/-ms], <word> tags & <=40ms \\n merge', () {
      const rawLrc = '''
[ti:Midnight City]
[ar:M83]
[offset:+500]
[00:00.20]作词 : Studio Credits
[00:10.50]<00:10.55>Waiting <00:10.90>in a car
[00:10.52]Жду в машине
[01:23:45]Neon lights
[01.40.25]Looking at the sea
[01:02:03.50]Encore after an hour
''';
      final parsed = parseLrcContent(rawLrc);
      expect(parsed, isNotNull);
      expect(parsed!.provider, 'local');
      expect(parsed.synced.length, 4);

      // 10.50s - 0.50s offset = 10.00s, merged with 10.52s (+20ms <= 40ms) via \n
      expect(parsed.synced[0].timeSec, closeTo(10.0, 0.01));
      expect(parsed.synced[0].text, 'Waiting in a car\nЖду в машине');

      // [01:23:45] -> 83.45s - 0.50s = 82.95s
      expect(parsed.synced[1].timeSec, closeTo(82.95, 0.01));
      expect(parsed.synced[1].text, 'Neon lights');

      // [01.40.25] -> 100.25s - 0.50s = 99.75s
      expect(parsed.synced[2].timeSec, closeTo(99.75, 0.01));
      expect(parsed.synced[2].text, 'Looking at the sea');

      // [01:02:03.50] -> 3723.50s - 0.50s = 3723.00s
      expect(parsed.synced[3].timeSec, closeTo(3723.0, 0.01));
      expect(parsed.synced[3].text, 'Encore after an hour');
    });

    test('interpolates untimed interlude lines between timed cues', () {
      const rawLrc = '''
[00:10.00]Line one
[00:14.00]Line two
Untimed bridge A
Untimed bridge B
[00:23.00]Line three
[00:28.00]Line four
''';
      final parsed = parseLrcContent(rawLrc);
      expect(parsed, isNotNull);
      expect(parsed!.synced.length, 6);
      expect(parsed.synced[2].text, 'Untimed bridge A');
      expect(parsed.synced[3].text, 'Untimed bridge B');
      expect(parsed.synced[2].timeSec, greaterThan(14.0));
      expect(parsed.synced[3].timeSec, greaterThan(parsed.synced[2].timeSec));
      expect(parsed.synced[3].timeSec, lessThan(23.0));
    });

    test('loads sibling <stem>.lrc sidecar file for local tracks', () async {
      final dir = await Directory.systemTemp.createTemp('poly_lrc_sidecar_test_');
      try {
        final mp3File = File('${dir.path}${Platform.pathSeparator}demo_track.mp3');
        final lrcFile = File('${dir.path}${Platform.pathSeparator}demo_track.lrc');
        await mp3File.writeAsBytes(const [0, 1, 2, 3]);
        await lrcFile.writeAsString('[00:04.00]Sidecar line one\n[00:09.50]Sidecar line two\n');

        final localTrack = Track(
          source: 'local',
          id: mp3File.path,
          title: 'Demo Track',
          artist: 'Local Artist',
          artwork: null,
          durationSec: 60,
          url: Uri.file(mp3File.path).toString(),
        );

        final loaded = await tryLoadLocalSidecarLrc(localTrack);
        expect(loaded, isNotNull);
        expect(loaded!.provider, 'local');
        expect(loaded.aligned, isTrue);
        expect(loaded.synced.length, 2);
        expect(loaded.synced.first.timeSec, 4.0);
        expect(loaded.synced.first.text, 'Sidecar line one');
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('Provider badges & per-track sync offsets', () {
    test('maps all backend provider codes cleanly in Russian & English', () {
      expect(formatLyricsProvider('lrclib'), 'LRCLIB');
      expect(formatLyricsProvider('musixmatch'), 'Musixmatch');
      expect(formatLyricsProvider('ytm'), 'YouTube Music');
      expect(formatLyricsProvider('netease'), 'NetEase');
      expect(formatLyricsProvider('genius'), 'Genius');
      expect(formatLyricsProvider('ovh'), 'lyrics.ovh');
      expect(formatLyricsProvider('none'), isNull);

      appLang.value = 'ru';
      expect(formatLyricsProvider('local'), 'Файл .lrc');
      appLang.value = 'en';
      expect(formatLyricsProvider('local'), 'Local .lrc');
    });

    test('clamps, snaps to 0.5s steps, and notifies lyricsRevision on offset updates', () async {
      var bumps = 0;
      void listener() => bumps++;
      lyricsRevision.addListener(listener);
      try {
        expect(await getLyricsOffset('youtube:abc'), 0.0);

        await setLyricsOffset('youtube:abc', 1.49);
        expect(peekLyricsOffset('youtube:abc'), 1.5);
        expect(await getLyricsOffset('youtube:abc'), 1.5);
        expect(bumps, 1);

        await setLyricsOffset('youtube:abc', -14.0);
        expect(peekLyricsOffset('youtube:abc'), -10.0);
        expect(bumps, 2);

        await setLyricsOffset('youtube:abc', 0.0);
        expect(peekLyricsOffset('youtube:abc'), 0.0);
        expect(bumps, 3);
      } finally {
        lyricsRevision.removeListener(listener);
      }
    });
  });

  group('Canonical Google & Telegram sign-in brand icons', () {
    test('parses canonical 48x48 Google G and 24x24 Telegram paper-plane geometry accurately', () {
      final combinedGoogle = Path()
        ..addPath(googleRedPath, Offset.zero)
        ..addPath(googleBluePath, Offset.zero)
        ..addPath(googleYellowPath, Offset.zero)
        ..addPath(googleGreenPath, Offset.zero);
      final gb = combinedGoogle.getBounds();
      expect(gb.left, closeTo(0.0, 0.05));
      expect(gb.top, closeTo(0.0, 0.05));
      expect(gb.right, closeTo(46.98, 0.05));
      expect(gb.bottom, closeTo(48.0, 0.05));

      final tb = telegramPlanePath.getBounds();
      expect(tb.left, closeTo(4.53, 0.15));
      expect(tb.top, closeTo(7.22, 0.15));
      expect(tb.right, closeTo(17.56, 0.15));
      expect(tb.bottom, closeTo(18.02, 0.15));
    });

    testWidgets('SettingsBrandIcon aligns identically with 38x38 SettingsIcon rows', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: const [
                ListTile(
                  leading: SettingsBrandIcon(child: TelegramBrandIcon(size: 22)),
                  title: Text('Telegram'),
                ),
                ListTile(
                  leading: SettingsBrandIcon(child: GoogleBrandIcon(size: 20)),
                  title: Text('Google'),
                ),
                ListTile(
                  leading: SettingsIcon(Icons.lock_rounded),
                  title: Text('Пароль'),
                ),
              ],
            ),
          ),
        ),
      );

      final brandBoxes = find.byType(SettingsBrandIcon);
      expect(brandBoxes, findsNWidgets(2));
      final tgBox = tester.getRect(brandBoxes.at(0));
      final gBox = tester.getRect(brandBoxes.at(1));
      final lockBox = tester.getRect(find.byType(SettingsIcon));

      expect(tgBox.size, const Size(38, 38));
      expect(gBox.size, const Size(38, 38));
      expect(lockBox.size, const Size(38, 38));
      expect(tgBox.left, closeTo(lockBox.left, 0.01));
      expect(gBox.left, closeTo(lockBox.left, 0.01));

      expect(tester.getSize(find.byType(TelegramBrandIcon)), const Size(22, 22));
      expect(tester.getSize(find.byType(GoogleBrandIcon)), const Size(20, 20));
    });
  });
}
