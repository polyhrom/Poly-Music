import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/anim_settings.dart'
    show ProgressBarCompanion, progressBarCompanion;
import 'package:poly_music/audio.dart' show PolyAudioHandler;
import 'package:poly_music/desktop/desktop_progress_bar.dart'
    show DesktopTopProgressPainter;
import 'package:poly_music/desktop/win_just_audio.dart'
    show registerWindowsJustAudio;
import 'package:poly_music/main.dart' show MiniPlayer, WavyScrubber, audio;

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    registerWindowsJustAudio(dryRun: true);
    audio = PolyAudioHandler();
  });

  tearDown(() {
    progressBarCompanion.value = ProgressBarCompanion.none;
    audio.mediaItem.add(null);
  });

  testWidgets(
    'Mobile WavyScrubber switches live across all custom ProgressBarCompanion styles in dark and light themes',
    (tester) async {
      for (final brightness in [Brightness.dark, Brightness.light]) {
        progressBarCompanion.value = ProgressBarCompanion.none;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: const Scaffold(
              body: Padding(
                padding: EdgeInsets.all(24),
                child: WavyScrubber(hot: (0.2, 0.45)),
              ),
            ),
          ),
        );
        await tester.pump();

        // Default `none` uses standard Flow / Wave painter (not DesktopTopProgressPainter).
        bool hasCustomCompanionPainter(ProgressBarCompanion expected) {
          final paints = tester.widgetList<CustomPaint>(
            find.descendant(
              of: find.byType(WavyScrubber),
              matching: find.byType(CustomPaint),
            ),
          );
          return paints.any(
            (cp) =>
                cp.painter is DesktopTopProgressPainter &&
                (cp.painter! as DesktopTopProgressPainter).companion == expected,
          );
        }

        expect(hasCustomCompanionPainter(ProgressBarCompanion.none), isFalse);

        for (final style in [
          ProgressBarCompanion.waveform,
          ProgressBarCompanion.car,
          ProgressBarCompanion.duck,
          ProgressBarCompanion.nyan,
          ProgressBarCompanion.cosmic,
        ]) {
          progressBarCompanion.value = style;
          await tester.pump();
          expect(
            hasCustomCompanionPainter(style),
            isTrue,
            reason: 'Expected $style painter on mobile in $brightness mode',
          );
        }

        // Switching back to `none` restores default Flow glowing strip cleanly.
        progressBarCompanion.value = ProgressBarCompanion.none;
        await tester.pump();
        expect(hasCustomCompanionPainter(ProgressBarCompanion.none), isFalse);
      }
    },
  );

  testWidgets(
    'Mobile MiniPlayer supports interactive scrubbing and live ProgressBarCompanion styles',
    (tester) async {
      audio.mediaItem.add(
        const MediaItem(
          id: 'test-mini-1',
          title: 'Xtal',
          artist: 'Aphex Twin',
          duration: Duration(minutes: 4, seconds: 54),
        ),
      );

      for (final brightness in [Brightness.dark, Brightness.light]) {
        progressBarCompanion.value = ProgressBarCompanion.none;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: const Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(width: 390, child: MiniPlayer()),
              ),
            ),
          ),
        );
        await tester.pump();

        final scrubberFinder = find.byKey(const ValueKey('mini_player_scrubber'));
        expect(scrubberFinder, findsOneWidget);

        bool hasMiniCompanionPainter(ProgressBarCompanion expected) {
          final paints = tester.widgetList<CustomPaint>(
            find.descendant(
              of: scrubberFinder,
              matching: find.byType(CustomPaint),
            ),
          );
          return paints.any(
            (cp) =>
                cp.painter is DesktopTopProgressPainter &&
                (cp.painter! as DesktopTopProgressPainter).companion == expected,
          );
        }

        // Interactive horizontal scrub drag on the mini player progress bar shows time pill
        final rect = tester.getRect(scrubberFinder);
        final gesture = await tester.startGesture(
          Offset(rect.left + rect.width * 0.25, rect.center.dy),
        );
        await tester.pump();
        await gesture.moveTo(
          Offset(rect.left + rect.width * 0.50, rect.center.dy),
        );
        await tester.pump();
        // ~50% of 4:54 = 2:27
        expect(find.text('2:27'), findsOneWidget);
        await gesture.up();
        await tester.pump();
        expect(find.text('2:27'), findsNothing);

        // Live custom ProgressBarCompanion switching inside MiniPlayer
        for (final style in [
          ProgressBarCompanion.waveform,
          ProgressBarCompanion.car,
          ProgressBarCompanion.duck,
          ProgressBarCompanion.nyan,
          ProgressBarCompanion.cosmic,
        ]) {
          progressBarCompanion.value = style;
          await tester.pump();
          expect(
            hasMiniCompanionPainter(style),
            isTrue,
            reason: 'Expected $style in MiniPlayer ($brightness)',
          );
        }

        progressBarCompanion.value = ProgressBarCompanion.none;
        await tester.pump();
        expect(hasMiniCompanionPainter(ProgressBarCompanion.none), isFalse);
      }
    },
  );
}
