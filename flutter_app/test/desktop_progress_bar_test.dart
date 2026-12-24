import 'dart:async';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode, ProcessingState;
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/app_gradient.dart' show AppGradient, appGradient;
import 'package:poly_music/audio.dart' show PolyAudioHandler, PolyPlayerView;
import 'package:poly_music/desktop/desktop_player_bar.dart';
import 'package:poly_music/desktop/desktop_progress_bar.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/theme.dart' show polyTheme, resolveAccentColor;

class _FakePlayerView implements PolyPlayerView {
  _FakePlayerView({
    required this.playing,
    required this.position,
    required this.duration,
  });

  final StreamController<bool> _playingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<Duration> _posCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durCtrl =
      StreamController<Duration?>.broadcast();
  final StreamController<LoopMode> _loopCtrl =
      StreamController<LoopMode>.broadcast();

  @override
  bool playing;

  @override
  Duration position;

  @override
  Duration? duration;

  @override
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;

  @override
  Stream<Duration?> get durationStream => _durCtrl.stream;

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  Stream<LoopMode> get loopModeStream => _loopCtrl.stream;

  @override
  int? get currentIndex => 0;

  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();

  @override
  double get speed => 1.0;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Duration get bufferedPosition => position;

  @override
  bool get hasNext => false;

  @override
  bool get hasPrevious => false;

  void setPosition(Duration next) {
    position = next;
    _posCtrl.add(next);
  }

  void setPlaying(bool next) {
    playing = next;
    _playingCtrl.add(next);
  }

  void dispose() {
    _playingCtrl.close();
    _posCtrl.close();
    _durCtrl.close();
    _loopCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeAudioHandler extends BaseAudioHandler implements PolyAudioHandler {
  _FakeAudioHandler({Track? initialTrack, Duration? pos, Duration? dur})
    : _current = initialTrack,
      player = _FakePlayerView(
        playing: false,
        position: pos ?? Duration.zero,
        duration: dur,
      ) {
    if (initialTrack != null) {
      mediaItem.add(
        MediaItem(
          id: initialTrack.url,
          title: initialTrack.title,
          artist: initialTrack.artist,
          artUri: initialTrack.artwork == null
              ? null
              : Uri.tryParse(initialTrack.artwork!),
          duration: dur,
        ),
      );
      playbackState.add(
        PlaybackState(
          playing: false,
          processingState: AudioProcessingState.ready,
          queueIndex: 0,
        ),
      );
    } else {
      mediaItem.add(null);
      playbackState.add(PlaybackState());
    }
  }

  final Track? _current;
  final List<Duration> seeks = <Duration>[];

  @override
  final _FakePlayerView player;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(1.0);

  @override
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);

  @override
  Track? get current => _current;

  @override
  List<Track> get tracks => _current == null ? const [] : <Track>[_current];

  @override
  DateTime? get sleepAt => null;

  @override
  int? get sleepAfterTracks => null;

  @override
  bool loopOn(Track t) => false;

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    player.setPosition(position);
  }

  void setPlaying(bool v) {
    player.setPlaying(v);
    playbackState.add(
      PlaybackState(
        playing: v,
        processingState: AudioProcessingState.ready,
        queueIndex: 0,
      ),
    );
  }

  void dispose() {
    player.dispose();
    mediaItem.close();
    playbackState.close();
    shuffleOn.dispose();
    masterVolume.dispose();
    muted.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Track _sampleTrack({String? artwork}) => Track(
  source: 'soundcloud',
  id: 'yandex_bar_1',
  title: 'Night Drive',
  artist: 'Poly Synth',
  artwork: artwork,
  durationSec: 200.0,
  url: 'https://example.com/track/1',
);

void main() {
  tearDown(() {
    progressBarCompanion.value = ProgressBarCompanion.none;
    animQuality.value = AnimationQuality.smooth;
    appGradient.value = const AppGradient();
    externalProgressAudioEnergySampler = null;
    clearAdaptiveBarColorCacheForTest();
  });

  group('Adaptive cover HSL & audio energy unit tests', () {
    test('computeAdaptiveBarColorFromColor locks HSL lightness to dark 11.5%', () {
      for (final raw in const <Color>[
        Color(0xFFFF3344),
        Color(0xFF00E5FF),
        Color(0xFFFED42B),
        Color(0xFF4CAF50),
        Color(0xFF9B84EC),
      ]) {
        final adapted = computeAdaptiveBarColorFromColor(raw);
        final rawHsl = HSLColor.fromColor(raw);
        final outHsl = HSLColor.fromColor(adapted);
        expect(outHsl.lightness, closeTo(adaptiveBarTargetLightness, 0.012));
        expect(outHsl.hue, closeTo(rawHsl.hue, 3.0));
        expect(outHsl.saturation, lessThanOrEqualTo(0.58));
      }
    });

    test('computeAdaptiveBarColorFromRgba extracts chromatic dominant at deep dark L', () {
      // 4x4 bright cyan RGBA image
      final rgba = Uint8List(4 * 4 * 4);
      for (var i = 0; i < 16; i++) {
        rgba[i * 4] = 40;
        rgba[i * 4 + 1] = 200;
        rgba[i * 4 + 2] = 250;
        rgba[i * 4 + 3] = 255;
      }
      final color = computeAdaptiveBarColorFromRgba(rgba, 4, 4);
      expect(color, isNotNull);
      final hsl = HSLColor.fromColor(color!);
      expect(hsl.lightness, closeTo(adaptiveBarTargetLightness, 0.012));
      expect(hsl.hue, inInclusiveRange(180.0, 210.0));
    });

    test('fallback colors match #141414 (dark) and #999999 (light)', () {
      expect(fallbackAdaptiveBarColor(Brightness.dark), const Color(0xFF141414));
      expect(
        fallbackAdaptiveBarColor(Brightness.light),
        const Color(0xFF999999),
      );
    });

    test('parseProgressBarCompanion round-trips all companion skins', () {
      expect(parseProgressBarCompanion(null), ProgressBarCompanion.none);
      expect(parseProgressBarCompanion('none'), ProgressBarCompanion.none);
      expect(parseProgressBarCompanion('car'), ProgressBarCompanion.car);
      expect(parseProgressBarCompanion('duck'), ProgressBarCompanion.duck);
      expect(parseProgressBarCompanion('nyan'), ProgressBarCompanion.nyan);
      expect(parseProgressBarCompanion('cosmic'), ProgressBarCompanion.cosmic);
    });

    test('sampleProgressAudioEnergy is zero on pause and bounded while playing', () {
      final paused = sampleProgressAudioEnergy(playing: false, timeSec: 2.5);
      expect(paused.bass, 0.0);
      expect(paused.energy, 0.0);

      for (var t = 0.0; t < 4.0; t += 0.13) {
        final active = sampleProgressAudioEnergy(playing: true, timeSec: t);
        expect(active.bass, inInclusiveRange(0.0, 1.0));
        expect(active.energy, inInclusiveRange(0.0, 1.0));
      }
    });
  });

  group('DesktopPlayerBar modern 80px Yandex-style progress bar widget tests', () {
    testWidgets('artist link highlights on hover and opens the artist', (
      tester,
    ) async {
      final track = _sampleTrack();
      final fake = _FakeAudioHandler(initialTrack: track);
      audio = fake;
      final nav = DesktopNavController();
      addTearDown(fake.dispose);
      addTearDown(nav.dispose);
      tester.view.physicalSize = const Size(1100, 220);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: DesktopPlayerBar(nav: nav),
            ),
          ),
        ),
      );
      await tester.pump();
      final artist = find.text(track.artist);
      TextStyle style() => tester.widget<Text>(artist).style!;
      final initial = style();
      expect(initial.decoration, TextDecoration.none);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(artist));
      await tester.pump();
      expect(style().decoration, TextDecoration.underline);
      expect(style().color, Theme.of(tester.element(artist)).colorScheme.onSurface);
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      expect(style(), initial);
      await tester.tap(artist);
      expect(nav.activeArtistName, track.artist);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      '80px geometry, 12px radius, adaptive HSL cover bg, fallback colors, and always-visible Background Split Fill',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final fake = _FakeAudioHandler(initialTrack: null);
        audio = fake;
        final nav = DesktopNavController();
        addTearDown(() {
          nav.dispose();
          fake.dispose();
          debugDefaultTargetPlatformOverride = null;
        });

        try {
          tester.view.physicalSize = const Size(1000, 200);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          // 1. Dark theme with no track -> fallback #141414
          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: DesktopPlayerBar(
                    nav: nav,
                    topHeadroom: DesktopPlayerBar.defaultTopHeadroom,
                    bottomHeadroom: DesktopPlayerBar.defaultBottomHeadroom,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final containerFinder = find.byKey(
            const ValueKey('desktop_player_bar_container'),
          );
          expect(containerFinder, findsOneWidget);
          expect(tester.getSize(containerFinder).height, 80.0);

          final darkBox = tester.widget<AnimatedContainer>(containerFinder);
          final darkDec = darkBox.decoration! as BoxDecoration;
          // Default mode != 'track': uses cohesive DesktopTokens.barSurface
          expect(darkDec.color, isNotNull);
          expect(darkDec.borderRadius, BorderRadius.circular(12.0));

          // Always-visible subtle Background Split Fill exists even unhovered
          final fillPaint = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('desktop_player_bg_split_fill')),
          );
          final fillPainter =
              fillPaint.painter! as DesktopBarBackgroundFillPainter;
          expect(fillPainter.fillColor.a, closeTo(0.032, 0.01));
          expect(fillPainter.radius, 12.0);

          // Top scrubber uses adaptive app accent color (not hardcoded yellow)
          final topPainter =
              tester
                      .widget<CustomPaint>(
                        find.byKey(const ValueKey('desktop_top_progress_paint')),
                      )
                      .painter!
                  as DesktopTopProgressPainter;
          expect(
            topPainter.accentColor,
            polyTheme(resolveAccentColor('violet')).colorScheme.primary,
          );

          // 2. Light theme with no track -> fallback #999999
          await tester.pumpWidget(
            MaterialApp(
              key: const ValueKey('light_theme_app'),
              theme: ThemeData.light(useMaterial3: true),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: DesktopPlayerBar(nav: nav),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          final lightBox = tester.widget<AnimatedContainer>(containerFinder);
          expect(
            (lightBox.decoration! as BoxDecoration).color,
            const Color(0xFF999999),
          );

          // 3. Track with cached cover color: stays theme-consistent when mode=='off',
          //    and adapts to cover HSL when appGradient.mode=='track'
          const artUrl = 'https://example.com/vivid-cover.jpg';
          seedAdaptiveBarColorForTest(artUrl, const Color(0xFFFF3050));
          final fakeWithTrack = _FakeAudioHandler(
            initialTrack: _sampleTrack(artwork: artUrl),
            pos: const Duration(seconds: 50),
            dur: const Duration(seconds: 200),
          );
          audio = fakeWithTrack;
          addTearDown(fakeWithTrack.dispose);

          await tester.pumpWidget(
            MaterialApp(
              key: const ValueKey('track_theme_app'),
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: DesktopPlayerBar(nav: nav),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          // When appGradient.mode == 'off', bar does NOT override user's theme with red cover
          final offTrackColor =
              (tester.widget<AnimatedContainer>(containerFinder).decoration!
                      as BoxDecoration)
                  .color!;
          expect(offTrackColor, isNot(peekAdaptiveBarColor(artUrl)));

          // When appGradient.mode == 'track', bar adapts smoothly to cover HSL(h, s, 11.5%)
          appGradient.value = const AppGradient(mode: 'track');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          final trackBox = tester.widget<AnimatedContainer>(containerFinder);
          final trackColor = (trackBox.decoration! as BoxDecoration).color!;
          expect(
            trackColor.withValues(alpha: 1.0),
            peekAdaptiveBarColor(artUrl),
          );
          expect(trackColor.a, closeTo(0.68, 0.02));
          expect(
            HSLColor.fromColor(trackColor.withValues(alpha: 1.0)).lightness,
            closeTo(adaptiveBarTargetLightness, 0.015),
          );

          // Vivid color backdrop visibly tints menuSurface (opaque) & barSurface (glass)
          appGradient.value = const AppGradient(
            mode: 'color',
            color: Color(0xFF3F51B5),
            vivid: true,
          );
          await tester.pump();
          final ctx = tester.element(containerFinder);
          final menuCol = DesktopTokens.menuSurface(ctx);
          final barCol = DesktopTokens.barSurface(ctx);
          expect(menuCol.a, closeTo(1.0, 1e-6));
          expect(menuCol.b, greaterThan(menuCol.r + 0.04));
          expect(barCol.a, closeTo(0.40, 0.02));
          expect(barCol.b, greaterThan(barCol.r + 0.02));

          // Like & Not Interested pill sits snugly beside short track title (not stranded)
          final titleRect = tester.getRect(find.text('Night Drive'));
          final actionsRect = tester.getRect(
            find.byKey(const ValueKey('desktop_player_track_actions')),
          );
          expect(actionsRect.left - titleRect.right, lessThan(40.0));

          final activeSplitFill =
              tester
                      .widget<CustomPaint>(
                        find.byKey(
                          const ValueKey('desktop_player_bg_split_fill'),
                        ),
                      )
                      .painter!
                  as DesktopBarBackgroundFillPainter;
          expect(activeSplitFill.progress, closeTo(0.25, 0.005));

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'hover reveal (150ms), floating 44x18 timecodes at -24px, clamped 50x22 tooltip, local preview drag, single seek on pointerup, and fullscreen hiding',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        WinPlatformService.instance.windowMinimized.value = false;
        WinPlatformService.instance.hiddenToTray.value = false;
        final fake = _FakeAudioHandler(
          initialTrack: _sampleTrack(),
          pos: const Duration(seconds: 60),
          dur: const Duration(seconds: 200),
        );
        audio = fake;
        final nav = DesktopNavController();
        addTearDown(() {
          nav.dispose();
          fake.dispose();
          debugDefaultTargetPlatformOverride = null;
        });

        try {
          tester.view.physicalSize = const Size(1000, 220);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: DesktopPlayerBar(
                    nav: nav,
                    topHeadroom: DesktopPlayerBar.defaultTopHeadroom,
                    bottomHeadroom: DesktopPlayerBar.defaultBottomHeadroom,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          // Initially unhovered: timecode pills & tooltip hidden
          expect(
            find.byKey(const ValueKey('desktop_progress_left_pill')),
            findsNothing,
          );
          expect(
            find.byKey(const ValueKey('desktop_progress_hover_tooltip')),
            findsNothing,
          );

          final barRect = tester.getRect(
            find.byKey(const ValueKey('desktop_player_bar_container')),
          );
          expect(barRect.height, 80.0);

          // Hover inside expanded top scrub zone (4px above barTop)
          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: Offset.zero);
          addTearDown(mouse.removePointer);

          await mouse.moveTo(Offset(barRect.left + 12.0, barRect.top - 3.0));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 160));

          // Left & right timecode pills appear: 44x18 at y = barTop - 24px
          final leftPillFinder = find.byKey(
            const ValueKey('desktop_progress_left_pill'),
          );
          final rightPillFinder = find.byKey(
            const ValueKey('desktop_progress_right_pill'),
          );
          final tooltipFinder = find.byKey(
            const ValueKey('desktop_progress_hover_tooltip'),
          );
          expect(leftPillFinder, findsOneWidget);
          expect(rightPillFinder, findsOneWidget);
          expect(tooltipFinder, findsOneWidget);

          final leftRect = tester.getRect(leftPillFinder);
          final rightRect = tester.getRect(rightPillFinder);
          final tipRectLeftClamped = tester.getRect(tooltipFinder);

          expect(leftRect.size, const Size(44.0, 18.0));
          expect(rightRect.size, const Size(44.0, 18.0));
          expect(leftRect.top, closeTo(barRect.top - 24.0, 0.5));
          expect(rightRect.top, closeTo(barRect.top - 24.0, 0.5));
          expect(leftRect.left, closeTo(barRect.left + 8.0, 0.5));
          expect(rightRect.left, closeTo(barRect.right - 52.0, 0.5));

          // Tooltip is 50x22 and clamped on left to barRect.left + 78.0
          expect(tipRectLeftClamped.size, const Size(50.0, 22.0));
          expect(
            tipRectLeftClamped.center.dx,
            closeTo(barRect.left + 78.0, 0.5),
          );

          // Hover near right edge -> clamped to barRect.right - 78.0
          await mouse.moveTo(Offset(barRect.right - 6.0, barRect.top + 2.0));
          await tester.pump();
          final tipRectRightClamped = tester.getRect(tooltipFinder);
          expect(
            tipRectRightClamped.center.dx,
            closeTo(barRect.right - 78.0, 0.5),
          );

          // Local preview during drag: zero seeks during move, 1 seek on up!
          final scrubCenterY = barRect.top + 2.0;
          final dragStart = Offset(barRect.left + 8.0 + (barRect.width - 16.0) * 0.50, scrubCenterY);
          final dragMid = Offset(barRect.left + 8.0 + (barRect.width - 16.0) * 0.75, scrubCenterY);

          await mouse.moveTo(dragStart);
          await tester.pump();
          await mouse.down(dragStart);
          await tester.pump();
          await mouse.moveTo(dragMid);
          await tester.pump();

          expect(fake.seeks, isEmpty);
          // Left timecode pill shows live 75% of 200s = 150s = 2:30
          expect(
            find.descendant(of: leftPillFinder, matching: find.text('2:30')),
            findsOneWidget,
          );

          // Release commits seek ONCE at ~150s
          await mouse.up();
          await tester.pump();
          expect(fake.seeks.length, 1);
          expect(fake.seeks.single.inSeconds, closeTo(150, 2));

          // Fullscreen player hides top scrubber, hit-zone, and timecode pills
          nav.setFullscreenPlayer(true);
          await tester.pump();
          expect(
            find.byKey(const ValueKey('desktop_top_progress_paint')),
            findsNothing,
          );
          expect(
            find.byKey(const ValueKey('desktop_progress_scrub_zone')),
            findsNothing,
          );
          expect(leftPillFinder, findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'all companion modes render cleanly, shift pills to -36px, and Car reverses for 0.65s on rewind',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final fake = _FakeAudioHandler(
          initialTrack: _sampleTrack(),
          pos: const Duration(seconds: 100),
          dur: const Duration(seconds: 200),
        );
        fake.setPlaying(true);
        audio = fake;
        final nav = DesktopNavController();
        addTearDown(() {
          nav.dispose();
          fake.dispose();
          debugDefaultTargetPlatformOverride = null;
        });

        try {
          tester.view.physicalSize = const Size(1000, 220);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            MaterialApp(
              theme: polyTheme(resolveAccentColor('violet')),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: DesktopPlayerBar(
                    nav: nav,
                    topHeadroom: DesktopPlayerBar.defaultTopHeadroom,
                    bottomHeadroom: DesktopPlayerBar.defaultBottomHeadroom,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final barRect = tester.getRect(
            find.byKey(const ValueKey('desktop_player_bar_container')),
          );
          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: Offset.zero);
          addTearDown(mouse.removePointer);

          for (final mode in const <ProgressBarCompanion>[
            ProgressBarCompanion.car,
            ProgressBarCompanion.duck,
            ProgressBarCompanion.nyan,
            ProgressBarCompanion.cosmic,
          ]) {
            progressBarCompanion.value = mode;
            await tester.pump();
            await mouse.moveTo(Offset(barRect.center.dx, barRect.top - 10.0));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 160));

            // Pills sit at y = barTop - 36px when companion is enabled
            final leftPillRect = tester.getRect(
              find.byKey(const ValueKey('desktop_progress_left_pill')),
            );
            expect(leftPillRect.top, closeTo(barRect.top - 36.0, 0.5));

            // Hit-zone spans [barTop - 22, barTop + 12] = 34px tall
            final hitRect = tester.getRect(
              find.byKey(const ValueKey('desktop_progress_scrub_zone')),
            );
            expect(hitRect.top, closeTo(barRect.top - 22.0, 0.5));
            expect(hitRect.height, closeTo(34.0, 0.5));
          }

          // Car reversing on Left-Arrow hotkey bus for ~0.65s
          progressBarCompanion.value = ProgressBarCompanion.car;
          await tester.pump();

          DesktopTopProgressPainter readPainter() =>
              tester
                      .widget<CustomPaint>(
                        find.byKey(const ValueKey('desktop_top_progress_paint')),
                      )
                      .painter!
                  as DesktopTopProgressPainter;

          expect(readPainter().reversing, isFalse);

          DesktopPlayerBarBus.notifyRewind();
          await tester.pump();
          expect(readPainter().reversing, isTrue);

          await tester.pump(const Duration(milliseconds: 400));
          expect(readPainter().reversing, isTrue);

          await tester.pump(const Duration(milliseconds: 300));
          expect(readPainter().reversing, isFalse);

          // Car reversing also triggers when clicking to the left of current position
          final clickLeft = Offset(
            barRect.left + 8.0 + (barRect.width - 16.0) * 0.20,
            barRect.top - 6.0,
          );
          await mouse.moveTo(clickLeft);
          await tester.pump();
          await mouse.down(clickLeft);
          await tester.pump();
          await mouse.up();
          await tester.pump();
          expect(readPainter().reversing, isTrue);

          await tester.pump(const Duration(milliseconds: 700));
          expect(readPainter().reversing, isFalse);

          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
