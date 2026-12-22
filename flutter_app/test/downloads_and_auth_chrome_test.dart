import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/auth_page.dart';
import 'package:poly_music/avatar.dart' show PolyStarburstMark;
import 'package:poly_music/desktop/desktop_window_chrome.dart';
import 'package:poly_music/music_folder_io.dart';

void main() {
  group('music_folder_io helpers', () {
    test('offlineHexKey and decodeOfflineHexKey round-trip losslessly', () {
      expect(offlineHexKey('yt', 'ab'), '79743a6162');
      final dec = decodeOfflineHexKey(offlineHexKey('youtube', 'dQw4w9WgXcQ'));
      expect(dec, isNotNull);
      expect(dec!.source, 'youtube');
      expect(dec.id, 'dQw4w9WgXcQ');
      expect(decodeOfflineHexKey('not_hex!'), isNull);
    });

    test('detectAudioExtension identifies container headers accurately', () {
      expect(detectAudioExtension([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70]), 'm4a');
      expect(detectAudioExtension([0x49, 0x44, 0x33, 0x04, 0x00]), 'mp3');
      expect(detectAudioExtension([0xFF, 0xFB, 0x90, 0x00]), 'mp3');
      expect(detectAudioExtension([0x4F, 0x67, 0x67, 0x53, 0x00]), 'ogg');
      expect(detectAudioExtension([0x66, 0x4C, 0x61, 0x43, 0x00]), 'flac');
      expect(detectAudioExtension([0x1A, 0x45, 0xDF, 0xA3, 0x93]), 'webm');
      expect(detectAudioExtension([0x52, 0x49, 0x46, 0x46, 0x00]), 'wav');
      expect(detectAudioExtension([0x01, 0x02, 0x03]), 'm4a');
    });

    test('buildSafeTrackFilename sanitizes illegal characters and reserved names', () {
      expect(
        buildSafeTrackFilename(
          artist: 'AC/DC: Live?',
          title: 'Back * In "Black" <HD>',
          ext: 'mp3',
        ),
        'AC DC Live - Back In Black HD.mp3',
      );
      expect(
        buildSafeTrackFilename(artist: '', title: 'CON', ext: 'm4a'),
        'CON_track.m4a',
      );
      final longName = buildSafeTrackFilename(
        artist: 'Artist',
        title: 'A' * 200,
        ext: 'm4a',
      );
      expect(longName.length, lessThanOrEqualTo(114));
      expect(longName.endsWith('.m4a'), isTrue);
    });
  });

  group('DesktopWindowFrame on AuthPage', () {
    testWidgets(
      'renders minimize, maximize, and close buttons on Windows and invokes poly/windows channel',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final calls = <String>[];
        const ch = MethodChannel('poly/windows');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
          calls.add(call.method);
          return null;
        });
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
        });

        await tester.pumpWidget(const MaterialApp(home: AuthPage()));
        await tester.pump();

        expect(find.byType(DesktopWindowFrame), findsOneWidget);
        expect(find.byType(DesktopWindowControls), findsOneWidget);
        expect(find.byType(PolyStarburstMark), findsOneWidget);
        expect(find.byIcon(Icons.horizontal_rule_rounded), findsOneWidget);
        expect(find.byIcon(Icons.crop_square_rounded), findsOneWidget);
        expect(find.byIcon(Icons.close_rounded), findsOneWidget);

        await tester.tap(find.byIcon(Icons.horizontal_rule_rounded));
        await tester.tap(find.byIcon(Icons.crop_square_rounded));
        await tester.tap(find.byIcon(Icons.close_rounded));
        await tester.pump();

        expect(calls, containsAll(['minimizeWindow', 'toggleMaximizeWindow', 'quitApp']));
      },
    );
  });
}
