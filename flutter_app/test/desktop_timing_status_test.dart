import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_side_panel.dart';
import 'package:poly_music/desktop/motion_cover.dart';
import 'package:poly_music/lyric_hit.dart';
import 'package:poly_music/src/rust/api/core.dart';

void main() {
  const track = Track(
    source: 'soundcloud',
    id: 'example',
    artist: 'Example',
    title: 'Test',
    durationSec: 90,
    url: 'http://127.0.0.1:12345/t/token/soundcloud/1234',
  );

  testWidgets('stage keeps plain lyrics visible during recognition', (
    tester,
  ) async {
    addTearDown(clearLyricsMemoryCache);
    seedLyricsMemoryCache(track, (
      const LyricsData(plain: 'Sample text'),
      'test',
    ));
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: DesktopLyricsView(track: track, stage: true)),
      ),
    );
    expect(find.text('Sample text'), findsOneWidget);
    expect(find.text('Распознавание текста'), findsOneWidget);
    expect(find.textContaining('TinyASR'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('video controls stay hidden while the clip lookup is pending', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MotionCover(
            track: track,
            playing: true,
            position: () => Duration.zero,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(IconButton), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 500));
  });
}
