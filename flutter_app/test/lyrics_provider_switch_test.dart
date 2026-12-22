import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/client_lyrics_resolver.dart';
import 'package:poly_music/desktop/desktop_side_panel.dart';
import 'package:poly_music/lyric_hit.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;

void main() {
  const track = Track(
    source: 'soundcloud',
    id: 'https://soundcloud.com/test/demo-song',
    title: 'Demo Song',
    artist: 'Test Artist',
    durationSec: 180.0,
    url: '',
  );

  final lrclibSynced = LyricsData(
    provider: 'lrclib',
    duration: 180.0,
    plain: 'Line one\nLine two\nLine three\nLine four',
    synced: const [
      LyricLine(timeSec: 5.0, text: 'Line one'),
      LyricLine(timeSec: 15.0, text: 'Line two'),
      LyricLine(timeSec: 30.0, text: 'Line three'),
      LyricLine(timeSec: 45.0, text: 'Line four'),
    ],
  );

  final neteaseSynced = LyricsData(
    provider: 'netease',
    duration: 180.0,
    plain: 'NetEase one\nNetEase two\nNetEase three',
    synced: const [
      LyricLine(timeSec: 4.0, text: 'NetEase one'),
      LyricLine(timeSec: 20.0, text: 'NetEase two'),
      LyricLine(timeSec: 40.0, text: 'NetEase three'),
    ],
  );

  final geniusPlain = LyricsData(
    provider: 'genius',
    plain: 'Genius plain verse 1\nGenius plain verse 2\nGenius plain chorus\nGenius plain outro',
    synced: const [],
  );

  setUp(() {
    debugDisableClientLyricsDiskCache = true;
    clearClientLyricsResolverState();
    clearLyricsMemoryCache();
  });

  tearDown(() {
    clearClientLyricsResolverState();
    clearLyricsMemoryCache();
    debugDisableClientLyricsDiskCache = false;
  });

  group('Lyrics provider switching & round-trip stability', () {
    test('3 providers: cycles 0 -> 1 -> 2 -> 0 and returns bit-for-bit original lyrics', () async {
      var stage2Calls = 0;
      debugClientLyricsCandidatesOverride = (t, {required bool stage2}) async {
        if (!stage2) {
          return [(lrclibSynced, 'lrclib')];
        }
        stage2Calls++;
        return [
          (neteaseSynced, 'netease'),
          (geniusPlain, 'genius'),
        ];
      };

      // Initial load (alt 0): fast Stage 1 LRCLIB
      final initial = await fetchLyricsWithFallback(track);
      expect(initial, isNotNull);
      expect(initial!.$2, 'LRCLIB');
      expect(initial.$1.synced.length, 4);
      expect(peekLyricsAlt(track), 0);
      expect(stage2Calls, 0);

      // User tweaks manual offset/tempo on provider 0
      await setLyricsOffset(lyricsTrackKey(track), 2.5);
      await setLyricsTempo(lyricsTrackKey(track), 1.10);
      expect(peekLyricsOffset(lyricsTrackKey(track)), 2.5);
      expect(peekLyricsTempo(lyricsTrackKey(track)), 1.10);

      // Switch 1: 0 -> 1 (NetEase), resets stale offset/tempo cleanly
      final alt1 = await cycleTrackLyricsProvider(track);
      expect(alt1, isNotNull);
      expect(alt1!.$2, 'NetEase');
      expect(alt1.$1.synced.first.text, 'NetEase one');
      expect(peekLyricsAlt(track), 1);
      expect(peekLyricsOffset(lyricsTrackKey(track)), 0.0);
      expect(peekLyricsTempo(lyricsTrackKey(track)), 1.0);
      expect(stage2Calls, 1);

      // Switch 2: 1 -> 2 (Genius plain) from warm pool (no redundant network fetch!)
      final alt2 = await cycleTrackLyricsProvider(track);
      expect(alt2, isNotNull);
      expect(alt2!.$2, 'Genius');
      expect(alt2.$1.synced, isEmpty);
      expect(alt2.$1.plain, contains('Genius plain verse 1'));
      expect(peekLyricsAlt(track), 2);
      expect(stage2Calls, 1);

      // Switch 3: 2 -> 0 (back to original LRCLIB!) — bit-for-bit identical, zero network re-fetch
      final back0 = await cycleTrackLyricsProvider(track);
      expect(back0, isNotNull);
      expect(back0!.$2, 'LRCLIB');
      expect(back0.$1.synced.length, 4);
      expect(back0.$1.synced.map((e) => e.text).toList(), [
        'Line one',
        'Line two',
        'Line three',
        'Line four',
      ]);
      expect(peekLyricsAlt(track), 0);
      expect(stage2Calls, 1);

      // Repeat a full second cycle to verify stability over repeated toggles
      final again1 = await cycleTrackLyricsProvider(track);
      expect(again1!.$2, 'NetEase');
      final again2 = await cycleTrackLyricsProvider(track);
      expect(again2!.$2, 'Genius');
      final again0 = await cycleTrackLyricsProvider(track);
      expect(again0!.$2, 'LRCLIB');
      expect(again0.$1.synced.length, 4);
    });

    test('2 providers: wraps 0 -> 1 -> 0 cleanly without dead alt=2 null slot', () async {
      debugClientLyricsCandidatesOverride = (t, {required bool stage2}) async {
        if (!stage2) return [(lrclibSynced, 'lrclib')];
        return [(geniusPlain, 'genius')];
      };

      final r0 = await fetchLyricsWithFallback(track);
      expect(r0!.$2, 'LRCLIB');

      final r1 = await cycleTrackLyricsProvider(track);
      expect(r1!.$2, 'Genius');
      expect(peekLyricsAlt(track), 1);

      // Next switch wraps straight to 0 (LRCLIB), NOT dead alt=2!
      final rBack = await cycleTrackLyricsProvider(track);
      expect(rBack, isNotNull);
      expect(rBack!.$2, 'LRCLIB');
      expect(rBack.$1.synced.length, 4);
      expect(peekLyricsAlt(track), 0);
    });

    test('1 provider: keeps current lyrics intact when no alternatives exist', () async {
      debugClientLyricsCandidatesOverride = (t, {required bool stage2}) async {
        if (!stage2) return [(lrclibSynced, 'lrclib')];
        return const [];
      };

      final r0 = await fetchLyricsWithFallback(track);
      expect(r0!.$2, 'LRCLIB');

      final r1 = await cycleTrackLyricsProvider(track);
      expect(r1, isNotNull);
      expect(r1!.$2, 'LRCLIB');
      expect(r1.$1.synced.length, 4);
      expect(peekLyricsAlt(track), 0);
    });

    test('initial provider stays pinned at index 0 even if Stage 2 returns a higher-ranked variant', () async {
      // Simulate initial alt=0 loaded from disk/cache with plain Genius, then Stage 1+2 finds synced NetEase
      seedLyricsMemoryCache(track, (geniusPlain, 'Genius'), alt: 0);
      debugClientLyricsCandidatesOverride = (t, {required bool stage2}) async {
        if (!stage2) return [(lrclibSynced, 'lrclib')];
        return [(neteaseSynced, 'netease')];
      };

      // First switch must move AWAY from initial Genius to a genuinely different synced provider
      final s1 = await cycleTrackLyricsProvider(track);
      expect(s1!.$2, isNot('Genius'));
      expect(s1.$1.synced, isNotEmpty);

      // Cycling through all candidates eventually lands back on original Genius at index 0
      final s2 = await cycleTrackLyricsProvider(track);
      expect(s2, isNotNull);
      final sBack = await cycleTrackLyricsProvider(track);
      expect(sBack!.$2, 'Genius');
      expect(sBack.$1.plain, geniusPlain.plain);
    });

    testWidgets('DesktopLyricsView cleanly renders synced -> plain -> synced round-trip without stale state', (tester) async {
      debugClientLyricsCandidatesOverride = (t, {required bool stage2}) async {
        if (!stage2) return [(lrclibSynced, 'lrclib')];
        return [(geniusPlain, 'genius')];
      };

      await fetchLyricsWithFallback(track);

      tester.view.physicalSize = const Size(520, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const Scaffold(
            body: SizedBox(
              width: 480,
              height: 640,
              child: DesktopLyricsView(track: track),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Line one'), findsOneWidget);
      expect(find.text('Line four'), findsOneWidget);

      // Switch to plain Genius via shared controller (simulating fullscreen or menu switch)
      await cycleTrackLyricsProvider(track);
      await tester.pumpAndSettle();
      expect(find.textContaining('Genius plain verse 1'), findsOneWidget);
      expect(find.text('Line one'), findsNothing);

      // Switch back to synced LRCLIB — must render all synced lines cleanly again
      await cycleTrackLyricsProvider(track);
      await tester.pumpAndSettle();
      expect(find.text('Line one'), findsOneWidget);
      expect(find.text('Line two'), findsOneWidget);
      expect(find.text('Line three'), findsOneWidget);
      expect(find.text('Line four'), findsOneWidget);
      expect(find.textContaining('Genius plain verse 1'), findsNothing);
    });
  });
}
