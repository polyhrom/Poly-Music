import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/anim_settings.dart' show ProgressBarCompanion;
import 'package:poly_music/desktop/desktop_progress_bar.dart';
import 'package:poly_music/poly_settings_controls.dart'
    show PolyProgressBarPreviewStrip;

void main() {
  group('Duck water-wave physics & scaling unit tests', () {
    test('wave oscillates smoothly while playing and settles calmly when paused', () {
      final playingValues = <double>[];
      for (var t = 0.0; t < 2.0; t += 0.1) {
        playingValues.add(
          duckWaterWaveOffset(
            distBehindDuck: 0.0,
            animTimeSec: t,
            playing: true,
            bass: 0.5,
            energy: 0.6,
            scale: 1.0,
          ),
        );
      }
      final playMin = playingValues.reduce(math.min);
      final playMax = playingValues.reduce(math.max);
      expect(playMax - playMin, greaterThan(2.5));
      expect(playMin, lessThan(-1.0));
      expect(playMax, greaterThan(1.0));

      // Paused surface stays calm & static regardless of animTimeSec
      final paused0 = duckWaterWaveOffset(
        distBehindDuck: 0.0,
        animTimeSec: 0.0,
        playing: false,
        bass: 0.8,
        energy: 0.9,
        scale: 1.0,
      );
      final paused1 = duckWaterWaveOffset(
        distBehindDuck: 0.0,
        animTimeSec: 1.7,
        playing: false,
        bass: 0.8,
        energy: 0.9,
        scale: 1.0,
      );
      expect(paused0, closeTo(paused1, 1e-6));
      expect(paused0.abs(), lessThan(0.75));
    });

    test('pitch angle rocks gently within ±6°..±9° while playing and rests calm on pause', () {
      var minPitch = double.infinity;
      var maxPitch = double.negativeInfinity;
      for (var t = 0.0; t < 6.0; t += 0.05) {
        final angle = duckSwimPitchAngle(
          animTimeSec: t,
          playing: true,
          bass: 0.45,
          energy: 0.60,
        );
        expect(angle.abs(), lessThanOrEqualTo(0.158)); // <= ~9.05 deg
        if (angle < minPitch) minPitch = angle;
        if (angle > maxPitch) maxPitch = angle;
      }
      // Reaches at least ~6° (0.105 rad) rocking in both directions
      expect(maxPitch, greaterThan(0.105));
      expect(minPitch, lessThan(-0.105));

      final pausedPitch = duckSwimPitchAngle(
        animTimeSec: 2.3,
        playing: false,
        bass: 0.9,
        energy: 0.9,
      );
      expect(pausedPitch.abs(), lessThan(0.035)); // < 2 deg calm rest
    });

    test('responsive scale adapts smoothly from compact mini-player to normal player', () {
      final compact24 = duckCompanionScaleForHeadroom(18.0);
      final mini26 = duckCompanionScaleForHeadroom(21.0);
      final normal38 = duckCompanionScaleForHeadroom(30.0);
      final desktop = duckCompanionScaleForHeadroom(44.0);

      expect(compact24, inInclusiveRange(0.65, 0.80));
      expect(mini26, inInclusiveRange(0.80, 0.92));
      expect(normal38, 1.0);
      expect(desktop, 1.0);
    });
  });

  group('Duck progress bar visual & widget rendering tests', () {
    testWidgets(
      'renders cleanly across Flow Matrix dark, Flow Paper light, compact mini-player, full player, playing & paused frames, and edge progress 0%..100%',
      (tester) async {
        Future<void> pumpScene({
          required bool isLight,
          required bool playing,
          required double progress,
          required double height,
          required double barTop,
          required double animTimeSec,
        }) async {
          final frame = DesktopProgressFrame(
            progress: progress,
            bass: playing ? 0.55 : 0.0,
            energy: playing ? 0.65 : 0.0,
            animTimeSec: animTimeSec,
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: isLight
                  ? ThemeData.light(useMaterial3: true)
                  : ThemeData.dark(useMaterial3: true),
              home: Scaffold(
                backgroundColor:
                    isLight ? const Color(0xFFF4F3EE) : const Color(0xFF000000),
                body: Center(
                  child: SizedBox(
                    width: 360,
                    height: height,
                    child: CustomPaint(
                      key: const ValueKey('duck_bar_canvas'),
                      painter: DesktopTopProgressPainter(
                        barTop: barTop,
                        companion: ProgressBarCompanion.duck,
                        accentColor: const Color(0xFF29B6F6),
                        playing: playing,
                        frameListenable: ValueNotifier<DesktopProgressFrame>(frame),
                        horizontalInset: 14.0,
                        isLight: isLight,
                        hasSnippet: true,
                        snippetStart: 0.72,
                        snippetEnd: 0.86,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byKey(const ValueKey('duck_bar_canvas')), findsOneWidget);
          expect(tester.takeException(), isNull);
        }

        // Matrix dark + Paper light across compact (24px, 28px) & normal (38px, 48px)
        for (final isLight in const [false, true]) {
          for (final spec in const <(double, double)>[
            (24.0, 16.0),
            (28.0, 19.0),
            (38.0, 28.0),
            (48.0, 36.0),
          ]) {
            for (final playing in const [true, false]) {
              for (final progress in const [0.0, 0.32, 0.62, 1.0]) {
                await pumpScene(
                  isLight: isLight,
                  playing: playing,
                  progress: progress,
                  height: spec.$1,
                  barTop: spec.$2,
                  animTimeSec: playing ? 0.75 : 0.0,
                );
              }
            }
          }
        }
      },
    );

    testWidgets(
      'PolyProgressBarPreviewStrip renders upgraded duck water preview in dark and light themes',
      (tester) async {
        for (final brightness in const [Brightness.dark, Brightness.light]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(brightness: brightness),
              home: const Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 320,
                    child: PolyProgressBarPreviewStrip(
                      style: ProgressBarCompanion.duck,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byType(PolyProgressBarPreviewStrip), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );

    test('renders non-blank pixels across playing animation frames and optional visual preview capture', () async {
      // Verify actual offscreen rasterization produces distinct frames over time
      Future<List<int>> rasterizeFrame(double timeSec, {required bool playing, required bool isLight}) async {
        final rec = ui.PictureRecorder();
        final canvas = Canvas(rec);
        const size = Size(320, 40);
        canvas.drawRect(
          Offset.zero & size,
          Paint()..color = isLight ? const Color(0xFFF4F3EE) : const Color(0xFF000000),
        );
        paintDuckProgressBar(
          canvas: canvas,
          size: size,
          trackLeft: 16,
          trackWidth: 288,
          barY: 30,
          fillX: 16 + 288 * 0.62,
          playing: playing,
          animTimeSec: timeSec,
          bass: playing ? 0.45 : 0.0,
          energy: playing ? 0.60 : 0.0,
          isLight: isLight,
        );
        final pic = rec.endRecording();
        final img = await pic.toImage(size.width.toInt(), size.height.toInt());
        final bytes = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        img.dispose();
        pic.dispose();
        return bytes!.buffer.asUint8List();
      }

      final f0 = await rasterizeFrame(0.0, playing: true, isLight: false);
      final f1 = await rasterizeFrame(0.45, playing: true, isLight: false);
      final paused = await rasterizeFrame(0.45, playing: false, isLight: false);
      final light = await rasterizeFrame(0.45, playing: true, isLight: true);

      int diffBytes(List<int> a, List<int> b) {
        var changed = 0;
        for (var i = 0; i < a.length; i += 4) {
          if (a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2]) {
            changed++;
          }
        }
        return changed;
      }

      // Playing frames visibly animate (water waves, duck bob/pitch, bubbles)
      expect(diffBytes(f0, f1), greaterThan(120));
      // Paused frame differs from energetic playing frame
      expect(diffBytes(f1, paused), greaterThan(80));
      // Light theme renders crisp non-trivial content
      expect(diffBytes(f1, light), greaterThan(1000));

      // Optional preview sheet PNG generation when DUCK_PREVIEW_OUT env var is set
      final outPath = Platform.environment['DUCK_PREVIEW_OUT'];
      if (outPath != null && outPath.isNotEmpty) {
        await _renderDuckShowcaseSheet(outPath);
      }
    });
  });
}

Future<void> _renderDuckShowcaseSheet(String outPath) async {
  // Load real system sans-serif font so showcase captions are crisp instead of Ahem blocks.
  String? fontFamily;
  final regFont = File(r'C:\Windows\Fonts\segoeui.ttf');
  final boldFont = File(r'C:\Windows\Fonts\segoeuib.ttf');
  if (await regFont.exists()) {
    final loader = FontLoader('PreviewSans');
    loader.addFont(regFont.readAsBytes().then((b) => b.buffer.asByteData()));
    if (await boldFont.exists()) {
      loader.addFont(boldFont.readAsBytes().then((b) => b.buffer.asByteData()));
    }
    await loader.load();
    fontFamily = 'PreviewSans';
  }

  const double w = 1120;
  const double h = 920;
  const double scale = 2.0;

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(scale, scale);

  // Outer backdrop
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, w, h),
    Paint()..color = const Color(0xFF0A0B0E),
  );

  void drawText(
    String text,
    Offset pos, {
    double fontSize = 13,
    FontWeight weight = FontWeight.w500,
    Color color = Colors.white,
  }) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontFamily: fontFamily,
          fontSize: fontSize,
          fontWeight: weight,
          color: color,
          letterSpacing: -0.1,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, pos);
  }

  void drawPanel({
    required Rect rect,
    required Color bg,
    required Color border,
  }) {
    final rr = RRect.fromRectAndRadius(rect, const Radius.circular(14));
    canvas.drawRRect(rr, Paint()..color = bg);
    canvas.drawRRect(
      rr,
      Paint()
        ..color = border
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0,
    );
  }

  // Header
  drawText(
    'POLY MUSIC — UPGRADED DUCK PROGRESS BAR (SIDE-VIEW WATER SWIM)',
    const Offset(32, 22),
    fontSize: 15,
    weight: FontWeight.w700,
    color: Colors.white,
  );
  drawText(
    'Animated dual-frequency water waves • trailing foam & bubbles • waterline-dipped rubber duck bobbing ±6–9° • 1:1 Flutter & Web',
    const Offset(32, 44),
    fontSize: 11.5,
    color: const Color(0xFF8E95A3),
  );

  // -------------------------------------------------------------------------
  // Section 1: 4 Animation Frames on Flow Matrix (#000000)
  // -------------------------------------------------------------------------
  const matrixRect = Rect.fromLTWH(28, 74, 650, 396);
  drawPanel(
    rect: matrixRect,
    bg: const Color(0xFF000000),
    border: const Color.fromRGBO(255, 255, 255, 0.12),
  );
  drawText(
    'FLOW MATRIX (#000000) — 4 ANIMATION FRAMES (PLAYING) + PAUSED CALM',
    const Offset(48, 90),
    fontSize: 11,
    weight: FontWeight.w700,
    color: const Color(0xFF8E95A3),
  );

  const frames = <(String, double, double, bool, double, double)>[
    ('Frame 1 · t = 0.00s (crest pitch)', 0.00, 0.56, true, 0.55, 0.65),
    ('Frame 2 · t = 0.38s (rising bob)', 0.38, 0.59, true, 0.35, 0.58),
    ('Frame 3 · t = 0.76s (nose-up lift)', 0.76, 0.62, true, 0.62, 0.72),
    ('Frame 4 · t = 1.14s (gliding trough)', 1.14, 0.65, true, 0.42, 0.55),
    ('Paused · calm floating water', 0.76, 0.62, false, 0.0, 0.0),
  ];

  for (var i = 0; i < frames.length; i++) {
    final f = frames[i];
    final rowTop = 116.0 + i * 68.0;
    drawText(
      f.$1,
      Offset(48, rowTop),
      fontSize: 11,
      color: f.$4 ? const Color(0xFFB8C0CC) : const Color(0xFF7B8798),
    );
    final pitchDeg =
        (duckSwimPitchAngle(animTimeSec: f.$2, playing: f.$4, bass: f.$5, energy: f.$6) *
                180.0 /
                math.pi)
            .toStringAsFixed(1);
    drawText(
      'pitch $pitchDeg°',
      Offset(578, rowTop),
      fontSize: 10.5,
      color: const Color(0xFF6B778C),
    );

    canvas.save();
    canvas.translate(48, rowTop + 16);
    paintDuckProgressBar(
      canvas: canvas,
      size: const Size(610, 42),
      trackLeft: 8,
      trackWidth: 594,
      barY: 32,
      fillX: 8 + 594 * f.$3,
      playing: f.$4,
      animTimeSec: f.$2,
      bass: f.$5,
      energy: f.$6,
      isLight: false,
    );
    canvas.restore();
  }

  // -------------------------------------------------------------------------
  // Section 2: 3.2x Magnified Hero Detail Callout (Dark + Light Split)
  // -------------------------------------------------------------------------
  const zoomDarkRect = Rect.fromLTWH(696, 74, 396, 192);
  drawPanel(
    rect: zoomDarkRect,
    bg: const Color(0xFF000000),
    border: const Color.fromRGBO(255, 255, 255, 0.14),
  );
  drawText(
    '3× DETAIL ZOOM — FLOW MATRIX (WATERLINE & WAKE)',
    const Offset(716, 90),
    fontSize: 10.5,
    weight: FontWeight.w700,
    color: const Color(0xFF8E95A3),
  );
  canvas.save();
  canvas.clipRRect(
    RRect.fromRectAndRadius(zoomDarkRect.deflate(2), const Radius.circular(12)),
  );
  canvas.translate(716, 118);
  canvas.scale(3.0, 3.0);
  paintDuckProgressBar(
    canvas: canvas,
    size: const Size(124, 46),
    trackLeft: 2,
    trackWidth: 120,
    barY: 34,
    fillX: 90,
    playing: true,
    animTimeSec: 0.72,
    bass: 0.55,
    energy: 0.65,
    isLight: false,
  );
  canvas.restore();

  const zoomLightRect = Rect.fromLTWH(696, 278, 396, 192);
  drawPanel(
    rect: zoomLightRect,
    bg: const Color(0xFFF4F3EE),
    border: const Color.fromRGBO(20, 20, 22, 0.14),
  );
  drawText(
    '3× DETAIL ZOOM — FLOW PAPER (#F4F3EE)',
    const Offset(716, 294),
    fontSize: 10.5,
    weight: FontWeight.w700,
    color: const Color(0xFF6B6B73),
  );
  canvas.save();
  canvas.clipRRect(
    RRect.fromRectAndRadius(zoomLightRect.deflate(2), const Radius.circular(12)),
  );
  canvas.translate(716, 322);
  canvas.scale(3.0, 3.0);
  paintDuckProgressBar(
    canvas: canvas,
    size: const Size(124, 46),
    trackLeft: 2,
    trackWidth: 120,
    barY: 34,
    fillX: 90,
    playing: true,
    animTimeSec: 0.15,
    bass: 0.50,
    energy: 0.60,
    isLight: true,
  );
  canvas.restore();

  // -------------------------------------------------------------------------
  // Section 3: Flow Paper (#F4F3EE) Full Player Playing + Paused
  // -------------------------------------------------------------------------
  const paperRect = Rect.fromLTWH(28, 488, 650, 208);
  drawPanel(
    rect: paperRect,
    bg: const Color(0xFFF4F3EE),
    border: const Color.fromRGBO(20, 20, 22, 0.14),
  );
  drawText(
    'FLOW PAPER (#F4F3EE) — FULL PLAYER (PLAYING & PAUSED)',
    const Offset(48, 504),
    fontSize: 11,
    weight: FontWeight.w700,
    color: const Color(0xFF6B6B73),
  );

  drawText(
    'Playing · t = 0.62s (38px height)',
    const Offset(48, 530),
    fontSize: 11,
    color: const Color(0xFF45454C),
  );
  canvas.save();
  canvas.translate(48, 548);
  paintDuckProgressBar(
    canvas: canvas,
    size: const Size(610, 38),
    trackLeft: 8,
    trackWidth: 594,
    barY: 29,
    fillX: 8 + 594 * 0.60,
    playing: true,
    animTimeSec: 0.62,
    bass: 0.48,
    energy: 0.62,
    isLight: true,
  );
  canvas.restore();

  drawText(
    'Paused · calm water surface (38px height)',
    const Offset(48, 608),
    fontSize: 11,
    color: const Color(0xFF6B6B73),
  );
  canvas.save();
  canvas.translate(48, 626);
  paintDuckProgressBar(
    canvas: canvas,
    size: const Size(610, 38),
    trackLeft: 8,
    trackWidth: 594,
    barY: 29,
    fillX: 8 + 594 * 0.44,
    playing: false,
    animTimeSec: 0.0,
    bass: 0.0,
    energy: 0.0,
    isLight: true,
  );
  canvas.restore();

  // -------------------------------------------------------------------------
  // Section 4: Compact Mini-Player (24px & 26px) + Edge 0% / 96% checks
  // -------------------------------------------------------------------------
  const compactRect = Rect.fromLTWH(696, 488, 396, 208);
  drawPanel(
    rect: compactRect,
    bg: const Color(0xFF111318),
    border: const Color.fromRGBO(255, 255, 255, 0.12),
  );
  drawText(
    'COMPACT MINI-PLAYER (24–26px) — ZERO CLIPPING',
    const Offset(716, 504),
    fontSize: 10.5,
    weight: FontWeight.w700,
    color: const Color(0xFF8E95A3),
  );

  // Dark compact 24px card
  drawPanel(
    rect: const Rect.fromLTWH(716, 532, 356, 60),
    bg: const Color(0xFF000000),
    border: const Color.fromRGBO(255, 255, 255, 0.10),
  );
  drawText(
    'Matrix Mini-Player (24px strip)',
    const Offset(728, 538),
    fontSize: 10,
    color: const Color(0xFF8E95A3),
  );
  canvas.save();
  canvas.translate(728, 558);
  paintDuckProgressBar(
    canvas: canvas,
    size: const Size(332, 24),
    trackLeft: 10,
    trackWidth: 312,
    barY: 18,
    fillX: 10 + 312 * 0.66,
    playing: true,
    animTimeSec: 0.42,
    bass: 0.5,
    energy: 0.6,
    isLight: false,
  );
  canvas.restore();

  // Light compact 26px card
  drawPanel(
    rect: const Rect.fromLTWH(716, 610, 356, 66),
    bg: const Color(0xFFF4F3EE),
    border: const Color.fromRGBO(20, 20, 22, 0.12),
  );
  drawText(
    'Paper Mini-Player (26px strip)',
    const Offset(728, 617),
    fontSize: 10,
    color: const Color(0xFF6B6B73),
  );
  canvas.save();
  canvas.translate(728, 639);
  paintDuckProgressBar(
    canvas: canvas,
    size: const Size(332, 26),
    trackLeft: 10,
    trackWidth: 312,
    barY: 20,
    fillX: 10 + 312 * 0.54,
    playing: true,
    animTimeSec: 0.85,
    bass: 0.45,
    energy: 0.55,
    isLight: true,
  );
  canvas.restore();

  // -------------------------------------------------------------------------
  // Section 5: Desktop Bottom Bar Top-Rim Context + Settings Preview Strip
  // -------------------------------------------------------------------------
  const desktopBarOuter = Rect.fromLTWH(28, 714, 1064, 178);
  drawPanel(
    rect: desktopBarOuter,
    bg: const Color(0xFF000000),
    border: const Color.fromRGBO(255, 255, 255, 0.12),
  );
  drawText(
    'DESKTOP BOTTOM PLAYER BAR CONTEXT (FLOW MATRIX #000000) + SETTINGS PREVIEW',
    const Offset(48, 730),
    fontSize: 11,
    weight: FontWeight.w700,
    color: const Color(0xFF8E95A3),
  );

  // Mock desktop dock rim with duck riding right along its top border
  const dockRect = Rect.fromLTWH(48, 796, 660, 74);
  drawPanel(
    rect: dockRect,
    bg: const Color(0xFF0A0B0E),
    border: const Color.fromRGBO(255, 255, 255, 0.09),
  );
  drawText(
    'Xtal',
    const Offset(70, 818),
    fontSize: 13,
    weight: FontWeight.w600,
    color: Colors.white,
  );
  drawText(
    'Aphex Twin',
    const Offset(70, 836),
    fontSize: 11,
    color: const Color(0xFF8E95A3),
  );
  drawText(
    '2:38 / 4:54',
    const Offset(622, 826),
    fontSize: 11,
    color: const Color(0xFF8E95A3),
  );
  canvas.save();
  canvas.translate(48, 754);
  paintDuckProgressBar(
    canvas: canvas,
    size: const Size(660, 116),
    trackLeft: 16,
    trackWidth: 628,
    barY: 42,
    fillX: 16 + 628 * 0.54,
    playing: true,
    animTimeSec: 0.52,
    bass: 0.52,
    energy: 0.64,
    isLight: false,
  );
  canvas.restore();

  // Settings preview dark + light side-by-side
  for (var idx = 0; idx < 2; idx++) {
    final isLight = idx == 1;
    final y = 768.0 + idx * 54.0;
    const x = 734.0;
    drawPanel(
      rect: Rect.fromLTWH(x, y, 336, 36),
      bg: isLight ? const Color(0xFFF4F3EE) : const Color(0xFF08080A),
      border: isLight
          ? const Color.fromRGBO(20, 20, 22, 0.14)
          : const Color.fromRGBO(255, 255, 255, 0.12),
    );
    drawText(
      '1:48',
      Offset(x + 12, y + 11),
      fontSize: 10.5,
      color: isLight ? const Color(0xFF6B6B73) : const Color(0xFF6B7280),
    );
    drawText(
      '2:23',
      Offset(x + 298, y + 11),
      fontSize: 10.5,
      color: isLight ? const Color(0xFF6B6B73) : const Color(0xFF6B7280),
    );
    canvas.save();
    canvas.translate(x + 48, y + 6);
    paintDuckProgressBar(
      canvas: canvas,
      size: const Size(240, 24),
      trackLeft: 4,
      trackWidth: 232,
      barY: 18,
      fillX: 4 + 232 * 0.64,
      playing: true,
      animTimeSec: 0.72,
      bass: 0.35,
      energy: 0.55,
      isLight: isLight,
    );
    canvas.restore();
  }

  final picture = recorder.endRecording();
  final image = await picture.toImage((w * scale).toInt(), (h * scale).toInt());
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();

  final file = File(outPath);
  await file.parent.create(recursive: true);
  await file.writeAsBytes(png!.buffer.asUint8List());
}
