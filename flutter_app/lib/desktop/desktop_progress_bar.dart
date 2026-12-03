import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';

import '../anim_settings.dart' show ProgressBarCompanion;
import '../art.dart' show artProvider;

/// Event bus for coordinating shell-level hotkeys (e.g. Left Arrow rewind)
/// with the bottom [DesktopPlayerBar] companion animations (e.g. Car reversing).
abstract final class DesktopPlayerBarBus {
  static final ValueNotifier<int> rewindSeq = ValueNotifier<int>(0);

  static void notifyRewind() {
    rewindSeq.value = rewindSeq.value + 1;
  }
}

/// Target HSL lightness for the adaptive track-cover bar background in dark mode:
/// deep enough to harmonize with Poly Music's dark surfaces while preserving
/// clear cover hue character without looking washed out.
const double adaptiveBarTargetLightness = 0.115;

/// Fallback background color for the 80px desktop player bar when no track is selected.
Color fallbackAdaptiveBarColor(Brightness brightness) =>
    brightness == Brightness.light
        ? const Color(0xFF999999)
        : const Color(0xFF141414);

/// Converts any extracted cover color to a deep velvety adaptive tone
/// (`hsl(h, clampedS, 11.5%)`) that stays dark and readable against the dock UI.
Color computeAdaptiveBarColorFromColor(Color raw) {
  final hsl = HSLColor.fromColor(raw.withValues(alpha: 1.0));
  final sat = (hsl.saturation * 0.72).clamp(0.0, 0.56);
  return HSLColor.fromAHSL(
    1.0,
    hsl.hue,
    sat,
    adaptiveBarTargetLightness,
  ).toColor();
}

/// Computes dominant/average RGB from raw RGBA bytes and locks lightness to `L = 20%`.
/// Prefers chromatic pixels so album covers with dark borders still tint the bar
/// faithfully, falling back to true RGB mean for neutral/monochrome covers.
Color? computeAdaptiveBarColorFromRgba(
  Uint8List rgba,
  int width,
  int height,
) {
  if (width <= 0 || height <= 0 || rgba.length < 4) return null;
  final totalPixels = math.min(width * height, rgba.length ~/ 4);
  if (totalPixels <= 0) return null;

  final stride = math.max(1, totalPixels ~/ 256);
  double wR = 0, wG = 0, wB = 0, wSum = 0;
  double mR = 0, mG = 0, mB = 0, mCount = 0;

  for (var i = 0; i < totalPixels; i += stride) {
    final off = i * 4;
    final a = rgba[off + 3];
    if (a < 32) continue;
    final r = rgba[off] / 255.0;
    final g = rgba[off + 1] / 255.0;
    final b = rgba[off + 2] / 255.0;

    mR += r;
    mG += g;
    mB += b;
    mCount += 1.0;

    final maxC = math.max(r, math.max(g, b));
    final minC = math.min(r, math.min(g, b));
    final delta = maxC - minC;
    final lum = 0.5 * (maxC + minC);
    // Favor mid-tone chromatic pixels without throwing away soft pastel covers.
    final sat = delta < 1e-5 ? 0.0 : delta / (1.0 - (2.0 * lum - 1.0).abs());
    final lumWeight = (1.0 - (lum - 0.5).abs() * 1.4).clamp(0.15, 1.0);
    final weight = (0.18 + sat * 1.65) * lumWeight;

    wR += r * weight;
    wG += g * weight;
    wB += b * weight;
    wSum += weight;
  }

  if (mCount <= 0) return null;
  final double outR;
  final double outG;
  final double outB;
  if (wSum > 0.001) {
    outR = (wR / wSum).clamp(0.0, 1.0);
    outG = (wG / wSum).clamp(0.0, 1.0);
    outB = (wB / wSum).clamp(0.0, 1.0);
  } else {
    outR = (mR / mCount).clamp(0.0, 1.0);
    outG = (mG / mCount).clamp(0.0, 1.0);
    outB = (mB / mCount).clamp(0.0, 1.0);
  }

  return computeAdaptiveBarColorFromColor(
    Color.fromARGB(
      255,
      (outR * 255).round().clamp(0, 255),
      (outG * 255).round().clamp(0, 255),
      (outB * 255).round().clamp(0, 255),
    ),
  );
}

final Map<String, Color> _adaptiveBarColorCache = <String, Color>{};
final Map<String, Future<Color?>> _adaptiveBarColorInFlight =
    <String, Future<Color?>>{};

bool _isWidgetTestEnv() {
  try {
    return WidgetsBinding.instance.runtimeType.toString().contains('Test');
  } catch (_) {
    return false;
  }
}

bool _canFetchBarCoverUrl(String? url) {
  if (url == null || url.isEmpty) return false;
  return url.startsWith('https://') ||
      url.startsWith('http://') ||
      url.startsWith('file://') ||
      url.startsWith('/avatars/');
}

/// Synchronous cache lookup for the track's adaptive `hsl(h, s%, 20%)` bar color.
Color? peekAdaptiveBarColor(String? url) =>
    url == null ? null : _adaptiveBarColorCache[url];

/// Injects a cached adaptive bar color (primarily for deterministic tests).
@visibleForTesting
void seedAdaptiveBarColorForTest(String url, Color color) {
  _adaptiveBarColorCache[url] = computeAdaptiveBarColorFromColor(color);
}

@visibleForTesting
void clearAdaptiveBarColorCacheForTest() {
  _adaptiveBarColorCache.clear();
  _adaptiveBarColorInFlight.clear();
}

/// Extracts the dominant/average cover color via [artProvider] (`48px` variant),
/// locks lightness to `L = 20%`, and caches up to 64 covers in memory.
Future<Color?> resolveAdaptiveBarColor(String url) {
  final cached = _adaptiveBarColorCache[url];
  if (cached != null) return SynchronousFuture<Color?>(cached);
  if (!_canFetchBarCoverUrl(url) || _isWidgetTestEnv()) {
    return SynchronousFuture<Color?>(null);
  }
  return _adaptiveBarColorInFlight.putIfAbsent(url, () async {
    ImageStream? stream;
    ImageStreamListener? listener;
    try {
      final completer = Completer<ui.Image?>();
      final provider = artProvider(url, size: 48);
      stream = provider.resolve(const ImageConfiguration(size: Size(48, 48)));
      listener = ImageStreamListener(
        (info, _) {
          if (!completer.isCompleted) {
            completer.complete(info.image.clone());
          }
        },
        onError: (_, _) {
          if (!completer.isCompleted) completer.complete(null);
        },
      );
      stream.addListener(listener);
      final image = await completer.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () => null,
      );
      if (image == null) return null;
      try {
        final byteData = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        if (byteData == null) return null;
        final color = computeAdaptiveBarColorFromRgba(
          byteData.buffer.asUint8List(),
          image.width,
          image.height,
        );
        if (color != null) {
          if (_adaptiveBarColorCache.length >= 64) {
            _adaptiveBarColorCache.remove(_adaptiveBarColorCache.keys.first);
          }
          _adaptiveBarColorCache[url] = color;
        }
        return color;
      } finally {
        image.dispose();
      }
    } catch (_) {
      return null;
    } finally {
      if (stream != null && listener != null) {
        try {
          stream.removeListener(listener);
        } catch (_) {}
      }
      _adaptiveBarColorInFlight.remove(url);
    }
  });
}

/// Smoothed audio reactivity values (`bass` and `energy`, each `0..1`).
class ProgressAudioEnergy {
  const ProgressAudioEnergy({required this.bass, required this.energy});

  static const ProgressAudioEnergy zero = ProgressAudioEnergy(
    bass: 0.0,
    energy: 0.0,
  );

  final double bass;
  final double energy;
}

/// Optional hook for feeding real-time DSP FFT `bass`/`energy` when available;
/// when null, [sampleSyntheticProgressAudioEnergy] supplies a smooth musical
/// beat envelope during active playback.
ProgressAudioEnergy Function()? externalProgressAudioEnergySampler;

/// Samples smooth audio-reactive `bass` (0..1) and `energy` (0..1) from an
/// optional DSP hook or a rhythmic multi-harmonic envelope keyed to [timeSec].
ProgressAudioEnergy sampleProgressAudioEnergy({
  required bool playing,
  required double timeSec,
}) {
  if (!playing) return ProgressAudioEnergy.zero;
  final custom = externalProgressAudioEnergySampler;
  if (custom != null) {
    final s = custom();
    return ProgressAudioEnergy(
      bass: s.bass.clamp(0.0, 1.0),
      energy: s.energy.clamp(0.0, 1.0),
    );
  }
  // ~120 BPM kick-like pulse (2 beats/sec) modulated by a slow musical phrase.
  final beatPhase = (timeSec * 2.05) % 1.0;
  final kick = math.pow(math.max(0.0, 1.0 - beatPhase * 2.15), 2.2).toDouble();
  final subWave = 0.5 + 0.5 * math.sin(timeSec * 2.05 * math.pi * 2.0);
  final phrase = 0.68 + 0.32 * math.sin(timeSec * 0.72 + 0.4);
  final bass = ((kick * 0.78 + subWave * 0.22) * phrase).clamp(0.0, 1.0);

  final energy =
      (0.32 +
              0.34 * bass +
              0.20 * (0.5 + 0.5 * math.sin(timeSec * 3.1 + 1.2)) +
              0.14 * (0.5 + 0.5 * math.cos(timeSec * 5.3)))
          .clamp(0.0, 1.0);
  return ProgressAudioEnergy(bass: bass, energy: energy);
}

/// Always-visible Background Split Fill across the full 80px height of the bar.
/// Draws a delicate subtle veil (`~3%` alpha) with matching `12px` radius clipped
/// from `0` to `prog_x = size.width * progress` without washing out the dark bar.
class DesktopBarBackgroundFillPainter extends CustomPainter {
  const DesktopBarBackgroundFillPainter({
    required this.progress,
    this.radius = 12.0,
    this.fillColor = const Color.fromRGBO(255, 255, 255, 0.030),
  });

  final double progress;
  final double radius;
  final Color fillColor;

  @override
  void paint(Canvas canvas, Size size) {
    final p = progress.clamp(0.0, 1.0);
    if (p <= 0.0005 || size.width <= 0 || size.height <= 0) return;

    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final progX = (size.width * p).clamp(0.0, size.width);

    canvas.save();
    canvas.clipRRect(rrect);
    canvas.clipRect(Rect.fromLTWH(0, 0, progX, size.height));
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = fillColor
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DesktopBarBackgroundFillPainter oldDelegate) =>
      (oldDelegate.progress - progress).abs() > 0.0004 ||
      oldDelegate.radius != radius ||
      oldDelegate.fillColor != fillColor;
}

/// Paints the top-edge interactive scrubber (adaptive theme-accent reveal on
/// hover, or permanent audio-reactive companion skin: Car, Duck, Nyan, Cosmic).
class DesktopTopProgressPainter extends CustomPainter {
  const DesktopTopProgressPainter({
    required this.progress,
    required this.hoverT,
    required this.barTop,
    required this.companion,
    required this.accentColor,
    required this.bass,
    required this.energy,
    required this.animTimeSec,
    required this.playing,
    required this.reversing,
    this.horizontalInset = 8.0,
    this.hasSnippet = false,
    this.snippetStart = 0.0,
    this.snippetEnd = 0.0,
  });

  static const Color carRed = Color(0xFFE82238);
  static const Color cosmicStart = Color(0xFF9B84EC);
  static const Color cosmicEnd = Color(0xFF52B6FF);

  static const List<Color> _nyanColors = <Color>[
    Color(0xFFFF0000),
    Color(0xFFFF9900),
    Color(0xFFFFFF00),
    Color(0xFF33FF00),
    Color(0xFF0099FF),
    Color(0xFF6633FF),
  ];

  final double progress;
  final double hoverT;
  final double barTop;
  final ProgressBarCompanion companion;
  final Color accentColor;
  final double bass;
  final double energy;
  final double animTimeSec;
  final bool playing;
  final bool reversing;
  final double horizontalInset;
  final bool hasSnippet;
  final double snippetStart;
  final double snippetEnd;

  @override
  void paint(Canvas canvas, Size size) {
    final trackLeft = horizontalInset;
    final trackRight = math.max(trackLeft + 1.0, size.width - horizontalInset);
    final trackWidth = trackRight - trackLeft;
    final barY = barTop + 2.0;
    final p = progress.clamp(0.0, 1.0);
    final fillX = trackLeft + trackWidth * p;

    if (companion == ProgressBarCompanion.none) {
      _paintStandard(canvas, trackLeft, trackWidth, barY, fillX);
      return;
    }

    _paintCompanion(canvas, trackLeft, trackWidth, barY, fillX);
  }

  void _paintStandard(
    Canvas canvas,
    double trackLeft,
    double trackWidth,
    double barY,
    double fillX,
  ) {
    final ht = hoverT.clamp(0.0, 1.0);
    if (ht <= 0.001) return;

    const trackH = 4.0;
    const trackR = Radius.circular(2.0);
    final top = barY - trackH / 2.0;

    // Track rail: rgba(255, 255, 255, 0.15 * hover_t)
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(trackLeft, top, trackWidth, trackH),
        trackR,
      ),
      Paint()..color = Colors.white.withValues(alpha: 0.15 * ht),
    );

    // Optional subtle snippet region marker on rail
    if (hasSnippet && snippetEnd > snippetStart) {
      final sx = trackLeft + trackWidth * snippetStart.clamp(0.0, 1.0);
      final ex = trackLeft + trackWidth * snippetEnd.clamp(0.0, 1.0);
      final sw = math.max(3.0, ex - sx);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(sx, top, sw, trackH),
          trackR,
        ),
        Paint()..color = Colors.white.withValues(alpha: 0.22 * ht),
      );
    }

    // Active fill: adaptive app accent color with alpha hover_t
    final fillW = (fillX - trackLeft).clamp(0.0, trackWidth);
    if (fillW > 0.5) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(trackLeft, top, fillW, trackH),
          trackR,
        ),
        Paint()..color = accentColor.withValues(alpha: ht),
      );
    }

    // Thumb: radius 6px * hover_t (12px diameter) at (fill_x, bar_y)
    final thumbR = 6.0 * ht;
    if (thumbR > 0.2) {
      canvas.drawCircle(
        Offset(fillX, barY + 0.8),
        thumbR + 0.8,
        Paint()..color = Colors.black.withValues(alpha: 0.28 * ht),
      );
      canvas.drawCircle(
        Offset(fillX, barY),
        thumbR,
        Paint()..color = accentColor.withValues(alpha: ht),
      );
    }
  }

  void _paintCompanion(
    Canvas canvas,
    double trackLeft,
    double trackWidth,
    double barY,
    double fillX,
  ) {
    // Permanent 3px thin rail: rgba(255, 255, 255, 0.13)
    const trackH = 3.0;
    const trackR = Radius.circular(1.5);
    final top = barY - trackH / 2.0;

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(trackLeft, top, trackWidth, trackH),
        trackR,
      ),
      Paint()..color = Colors.white.withValues(alpha: 0.13),
    );

    final fillW = (fillX - trackLeft).clamp(0.0, trackWidth);
    switch (companion) {
      case ProgressBarCompanion.car:
        _paintCarCompanion(canvas, trackLeft, top, trackH, fillW, fillX, barY);
      case ProgressBarCompanion.duck:
        _paintDuckCompanion(canvas, trackLeft, top, trackH, fillW, fillX, barY);
      case ProgressBarCompanion.nyan:
        _paintNyanCompanion(canvas, trackLeft, fillW, fillX, barY);
      case ProgressBarCompanion.cosmic:
        _paintCosmicCompanion(
          canvas,
          trackLeft,
          top,
          trackH,
          fillW,
          fillX,
          barY,
        );
      case ProgressBarCompanion.none:
        break;
    }
  }

  void _paintCarCompanion(
    Canvas canvas,
    double trackLeft,
    double top,
    double trackH,
    double fillW,
    double fillX,
    double barY,
  ) {
    // Red trail (#E82238)
    if (fillW > 0.5) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(trackLeft, top, fillW, trackH),
          const Radius.circular(1.5),
        ),
        Paint()..color = carRed,
      );
    }

    final dir = reversing ? -1.0 : 1.0;
    final activeMotion = playing || reversing;
    final vibY = activeMotion
        ? (math.sin(animTimeSec * 44.0) * bass * 1.35 - bass * 0.75)
        : 0.0;

    // 1. Translucent gradient headlight beam (ahead of car; left when reversing!)
    final beamOriginX = fillX + dir * 13.0;
    final beamLen = 46.0 + energy * 16.0;
    final beamEndX = beamOriginX + dir * beamLen;
    final beamY = barY - 6.5 + vibY * 0.5;
    final beamPath = Path()
      ..moveTo(beamOriginX, beamY - 2.0)
      ..lineTo(beamEndX, beamY - 10.5)
      ..lineTo(beamEndX, beamY + 6.5)
      ..lineTo(beamOriginX, beamY + 2.2)
      ..close();
    final beamAlpha = activeMotion ? (0.36 + energy * 0.22) : 0.22;
    canvas.drawPath(
      beamPath,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(beamOriginX, beamY),
          Offset(beamEndX, beamY),
          [
            const Color(0xFFFFF4C2).withValues(alpha: beamAlpha),
            const Color(0xFFFFF4C2).withValues(alpha: 0.0),
          ],
        ),
    );

    // 2. Three fading exhaust circles behind tailpipe (right when reversing!)
    if (activeMotion) {
      final tailBaseX = fillX - dir * 14.5;
      final tailBaseY = barY - 3.6;
      for (var i = 0; i < 3; i++) {
        final cycle = (animTimeSec * 2.2 + i / 3.0) % 1.0;
        final puffX = tailBaseX - dir * (4.0 + cycle * 22.0);
        final puffY =
            tailBaseY - cycle * 7.5 + math.sin(cycle * math.pi * 2.0 + i) * 1.4;
        final puffR = 2.0 + cycle * 3.1 + bass * 0.8;
        final puffA = ((1.0 - cycle) * (0.42 + bass * 0.22)).clamp(0.0, 0.7);
        canvas.drawCircle(
          Offset(puffX, puffY),
          puffR,
          Paint()..color = const Color(0xFFDCE0EA).withValues(alpha: puffA),
        );
      }
    }

    // 3. Vector Car Sprite (mirrored on X when reversing)
    canvas.save();
    canvas.translate(fillX, barY);
    if (reversing) {
      canvas.scale(-1.0, 1.0);
    }

    // Soft contact shadow on rail
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(0, -0.5), width: 28, height: 3.5),
      Paint()..color = Colors.black.withValues(alpha: 0.36),
    );

    // Vibrating car chassis
    canvas.save();
    canvas.translate(0, vibY);

    // Lower sleek body
    final bodyPath = Path()
      ..moveTo(-14.0, -3.0)
      ..lineTo(-14.0, -7.8)
      ..quadraticBezierTo(-13.2, -9.4, -10.0, -9.6)
      ..lineTo(-5.8, -13.6)
      ..quadraticBezierTo(-4.4, -14.8, -1.8, -14.8)
      ..lineTo(4.2, -14.8)
      ..quadraticBezierTo(6.6, -14.8, 8.2, -13.0)
      ..lineTo(10.8, -9.5)
      ..quadraticBezierTo(14.2, -9.2, 14.8, -6.5)
      ..lineTo(14.8, -3.0)
      ..close();

    canvas.drawPath(
      bodyPath,
      Paint()
        ..shader = ui.Gradient.linear(
          const Offset(0, -15),
          const Offset(0, -3),
          [const Color(0xFFFF3A4E), carRed, const Color(0xFFB31224)],
          const [0.0, 0.55, 1.0],
        ),
    );

    // Subtle metallic highlight stripe along roof
    canvas.drawLine(
      const Offset(-3.2, -13.6),
      const Offset(4.8, -13.6),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.40)
        ..strokeWidth = 1.0
        ..strokeCap = StrokeCap.round,
    );

    // Cabin windows
    final windowPath = Path()
      ..moveTo(-5.2, -9.8)
      ..lineTo(-2.6, -13.2)
      ..lineTo(4.4, -13.2)
      ..lineTo(7.8, -9.8)
      ..close();
    canvas.drawPath(
      windowPath,
      Paint()
        ..shader = ui.Gradient.linear(
          const Offset(0, -13.2),
          const Offset(0, -9.8),
          [const Color(0xFFD6F1FF), const Color(0xFF7CB6D9)],
        ),
    );
    // Window pillar
    canvas.drawLine(
      const Offset(0.5, -13.2),
      const Offset(0.0, -9.8),
      Paint()
        ..color = const Color(0xFFB31224)
        ..strokeWidth = 1.1,
    );

    // Headlight & taillight lenses
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(12.2, -7.8, 2.6, 2.2),
        const Radius.circular(1.0),
      ),
      Paint()..color = const Color(0xFFFFF5B8),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-14.2, -7.6, 2.0, 2.2),
        const Radius.circular(0.8),
      ),
      Paint()..color = const Color(0xFFFF6B6B),
    );
    canvas.restore(); // end chassis vibration

    // Wheels (grounded on track, spinning rim spoke)
    final wheelAngle = activeMotion ? animTimeSec * 14.0 : 0.0;
    for (final wx in const [-7.8, 8.2]) {
      final center = Offset(wx, -3.2);
      canvas.drawCircle(center, 3.3, Paint()..color = const Color(0xFF191A1F));
      canvas.drawCircle(center, 1.7, Paint()..color = const Color(0xFFCFD6E0));
      final sx = math.cos(wheelAngle) * 1.4;
      final sy = math.sin(wheelAngle) * 1.4;
      canvas.drawLine(
        center - Offset(sx, sy),
        center + Offset(sx, sy),
        Paint()
          ..color = const Color(0xFF525866)
          ..strokeWidth = 0.9,
      );
    }

    canvas.restore();
  }

  void _paintDuckCompanion(
    Canvas canvas,
    double trackLeft,
    double top,
    double trackH,
    double fillW,
    double fillX,
    double barY,
  ) {
    // Sunny golden trail
    if (fillW > 0.5) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(trackLeft, top, fillW, trackH),
          const Radius.circular(1.5),
        ),
        Paint()
          ..shader = ui.Gradient.linear(
            Offset(trackLeft, barY),
            Offset(fillX, barY),
            const [Color(0xFFFFB224), Color(0xFFFFD84D)],
          ),
      );
    }

    final jumpY = playing ? (-bass * 6.5) : 0.0;
    final pulse = playing ? (1.0 + bass * 0.085) : 1.0;
    final tilt = playing ? math.sin(animTimeSec * 6.8) * 0.07 * energy : 0.0;

    // Ground shadow shrinks as duck bounces higher
    final shadowScale = (1.0 - bass * 0.35).clamp(0.55, 1.0);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(fillX, barY - 0.5),
        width: 18.0 * shadowScale,
        height: 3.4 * shadowScale,
      ),
      Paint()..color = Colors.black.withValues(alpha: 0.34 * shadowScale),
    );

    canvas.save();
    canvas.translate(fillX, barY - 1.5 + jumpY);
    canvas.rotate(tilt);
    canvas.scale(pulse, pulse);

    // Little orange webbed feet
    final footPaint = Paint()..color = const Color(0xFFFF7A18);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-4.5, -2.0, 4.5, 2.0),
        const Radius.circular(1.0),
      ),
      footPaint,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(1.0, -2.0, 4.5, 2.0),
        const Radius.circular(1.0),
      ),
      footPaint,
    );

    // Rounded rubber-duck body + tail
    final bodyPaint = Paint()
      ..shader = ui.Gradient.linear(
        const Offset(0, -18),
        const Offset(0, -1),
        const [Color(0xFFFFEA66), Color(0xFFFFC928)],
      );
    final tailPath = Path()
      ..moveTo(-6.5, -8.5)
      ..quadraticBezierTo(-12.5, -10.5, -11.5, -13.2)
      ..quadraticBezierTo(-8.0, -11.5, -5.2, -10.5)
      ..close();
    canvas.drawPath(tailPath, bodyPaint);
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(-1.0, -6.4), width: 16.5, height: 10.6),
      bodyPaint,
    );

    // Head
    canvas.drawCircle(const Offset(4.4, -14.0), 5.6, bodyPaint);

    // Subtle specular sheen on head
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(2.8, -16.4), width: 4.0, height: 2.2),
      Paint()..color = Colors.white.withValues(alpha: 0.55),
    );

    // Cute wing flapping gently with energy
    canvas.save();
    canvas.translate(-2.0, -6.5);
    canvas.rotate(playing ? -0.15 - energy * 0.28 : -0.10);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: 8.4, height: 4.8),
      Paint()..color = const Color(0xFFF3B41B),
    );
    canvas.restore();

    // Orange beak
    final beakPath = Path()
      ..moveTo(8.8, -14.4)
      ..quadraticBezierTo(13.8, -14.2, 13.4, -12.4)
      ..quadraticBezierTo(11.4, -11.4, 8.6, -12.2)
      ..close();
    canvas.drawPath(beakPath, Paint()..color = const Color(0xFFFF7A18));

    // Dark glossy eye + sparkle
    canvas.drawCircle(
      const Offset(6.2, -14.8),
      1.35,
      Paint()..color = const Color(0xFF1A1A1E),
    );
    canvas.drawCircle(
      const Offset(6.6, -15.3),
      0.45,
      Paint()..color = Colors.white,
    );

    canvas.restore();
  }

  void _paintNyanCompanion(
    Canvas canvas,
    double trackLeft,
    double fillW,
    double fillX,
    double barY,
  ) {
    // 6-stripe pixel rainbow in 10px segments alternating up/down by (1 + beat * 2.2)px
    const segW = 10.0;
    const stripeH = 2.0;
    final rainbowTotalH = _nyanColors.length * stripeH;
    final baseTopY = barY - rainbowTotalH * 0.72;
    final waveAmp = 1.0 + (playing ? bass * 2.2 : 0.0);
    final phaseTick = playing ? (animTimeSec * 6.0).floor() : 0;

    if (fillW > 1.0) {
      canvas.save();
      canvas.clipRect(
        Rect.fromLTRB(
          trackLeft,
          baseTopY - 10.0,
          math.max(trackLeft, fillX - 4.0),
          barY + 10.0,
        ),
      );
      final count = (fillW / segW).ceil() + 1;
      for (var seg = 0; seg < count; seg++) {
        final sx = trackLeft + seg * segW;
        if (sx >= fillX) break;
        final sign = ((seg + phaseTick) & 1) == 0 ? -1.0 : 1.0;
        final dy = sign * waveAmp;
        for (var c = 0; c < _nyanColors.length; c++) {
          canvas.drawRect(
            Rect.fromLTWH(
              sx,
              baseTopY + dy + c * stripeH,
              segW + 0.4,
              stripeH + 0.15,
            ),
            Paint()..color = _nyanColors[c],
          );
        }
      }
      canvas.restore();
    }

    // Crisp pixel-art Nyan Cat sprite anchored at (fillX, barY)
    final bobY = playing ? math.sin(animTimeSec * 12.0) * (0.9 + bass * 1.4) : 0.0;
    final step = playing ? ((animTimeSec * 8.0).floor() & 1) : 0;
    const p = 1.65; // pixel size in logical px

    void px(double gx, double gy, double gw, double gh, Color color) {
      canvas.drawRect(
        Rect.fromLTWH(gx * p, gy * p, gw * p, gh * p),
        Paint()..color = color,
      );
    }

    canvas.save();
    canvas.translate(fillX - 2.0, barY - 12.5 + bobY);

    // Animated tail
    px(-9, step == 0 ? 3 : 2, 2, 1.5, const Color(0xFF999999));
    px(-10.5, step == 0 ? 2 : 3.5, 2, 1.5, const Color(0xFF7D7D7D));

    // Paws
    final pawShift = step == 0 ? 0.0 : 1.0;
    px(-6 + pawShift, 8.2, 2, 1.8, const Color(0xFF999999));
    px(-2 + pawShift, 8.2, 2, 1.8, const Color(0xFF999999));
    px(2.5 - pawShift, 8.2, 2, 1.8, const Color(0xFF999999));
    px(6 - pawShift, 8.2, 2, 1.8, const Color(0xFF999999));

    // Pop-Tart biscuit body (dark outline + toasted crust + pink frosting + sprinkles)
    px(-7.5, -0.5, 13.0, 9.0, const Color(0xFF1F1B24));
    px(-7.0, 0.0, 12.0, 8.0, const Color(0xFFFFCC88));
    px(-6.0, 1.0, 10.0, 6.0, const Color(0xFFFF99CC));
    // Magenta sprinkles
    px(-4.8, 2.0, 1.1, 1.1, const Color(0xFFFF2A85));
    px(-1.5, 4.6, 1.1, 1.1, const Color(0xFFFF2A85));
    px(1.2, 2.2, 1.1, 1.1, const Color(0xFFFF2A85));
    px(-3.2, 5.2, 1.1, 1.1, const Color(0xFFFF2A85));
    px(2.5, 5.0, 1.1, 1.1, const Color(0xFFFF2A85));

    // Cat head + ears
    px(3.0, 1.2, 6.2, 6.2, const Color(0xFF1F1B24));
    px(3.5, 1.7, 5.2, 5.2, const Color(0xFFA0A4AE));
    // Ears
    px(3.5, 0.2, 1.8, 1.6, const Color(0xFFA0A4AE));
    px(6.9, 0.2, 1.8, 1.6, const Color(0xFFA0A4AE));
    // Eyes
    px(4.7, 3.2, 1.0, 1.0, const Color(0xFF16161B));
    px(7.2, 3.2, 1.0, 1.0, const Color(0xFF16161B));
    // Cute pink cheeks + nose
    px(4.0, 4.7, 1.1, 1.0, const Color(0xFFFF7AA2));
    px(7.5, 4.7, 1.1, 1.0, const Color(0xFFFF7AA2));
    px(6.0, 4.6, 0.9, 0.9, const Color(0xFF23232C));

    canvas.restore();
  }

  void _paintCosmicCompanion(
    Canvas canvas,
    double trackLeft,
    double top,
    double trackH,
    double fillW,
    double fillX,
    double barY,
  ) {
    // Gradient trail #9B84EC -> #52B6FF
    if (fillW > 0.5) {
      final trailRect = Rect.fromLTWH(trackLeft, top - 0.25, fillW, trackH + 0.5);
      final grad = ui.Gradient.linear(
        Offset(trackLeft, barY),
        Offset(fillX, barY),
        const [cosmicStart, cosmicEnd],
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(trailRect, const Radius.circular(2.0)),
        Paint()..shader = grad,
      );

      // Twinkling 2x2px stardust particles trailing behind sprite
      const starCount = 14;
      final span = math.min(fillW, 140.0);
      for (var i = 0; i < starCount; i++) {
        final seed = (i * 0.6180339887) % 1.0;
        final drift = playing ? (animTimeSec * (0.28 + seed * 0.35)) : 0.0;
        final fracBack = (seed + drift) % 1.0;
        final sx = fillX - 6.0 - fracBack * span;
        if (sx < trackLeft) continue;
        final sy =
            barY -
            3.0 +
            math.sin(i * 2.7 + animTimeSec * 1.9) * 8.5 -
            fracBack * 4.5;
        final twinkle =
            0.25 +
            0.75 *
                (0.5 + 0.5 * math.sin(animTimeSec * (4.0 + i * 0.9) + i * 1.7));
        final fadeOut = (1.0 - fracBack).clamp(0.0, 1.0);
        final alpha = (twinkle * fadeOut * (playing ? 0.95 : 0.55)).clamp(
          0.0,
          1.0,
        );
        final starColor = i % 3 == 0
            ? Colors.white
            : (i % 3 == 1 ? cosmicEnd : cosmicStart);
        canvas.drawRect(
          Rect.fromLTWH(sx, sy, 2.0, 2.0),
          Paint()..color = starColor.withValues(alpha: alpha),
        );
      }
    }

    final floatY = playing ? math.sin(animTimeSec * 4.5) * (1.8 + energy * 1.5) : 0.0;

    // Soft glow under sprite when bass > 0.25
    if (playing && bass > 0.25) {
      final glowStrength = ((bass - 0.25) / 0.75).clamp(0.0, 1.0);
      final glowRadius = 15.0 + glowStrength * 11.0;
      final glowCenter = Offset(fillX, barY - 4.0);
      canvas.drawCircle(
        glowCenter,
        glowRadius,
        Paint()
          ..shader = ui.Gradient.radial(
            glowCenter,
            glowRadius,
            [
              cosmicEnd.withValues(alpha: 0.42 * glowStrength),
              cosmicStart.withValues(alpha: 0.24 * glowStrength),
              cosmicStart.withValues(alpha: 0.0),
            ],
            const [0.0, 0.5, 1.0],
          ),
      );
    }

    // Sleek cosmic rocket / starship sprite
    canvas.save();
    canvas.translate(fillX, barY - 9.0 + floatY);
    canvas.rotate(playing ? math.sin(animTimeSec * 3.8) * 0.06 : 0.0);

    // Thruster flame behind rocket
    if (playing) {
      final flameLen = 7.0 + bass * 9.0 + math.sin(animTimeSec * 38.0) * 1.8;
      final flamePath = Path()
        ..moveTo(-9.5, -2.2)
        ..lineTo(-9.5 - flameLen, 0.0)
        ..lineTo(-9.5, 2.2)
        ..close();
      canvas.drawPath(
        flamePath,
        Paint()
          ..shader = ui.Gradient.linear(
            const Offset(-9.5, 0),
            Offset(-9.5 - flameLen, 0),
            [
              Colors.white.withValues(alpha: 0.95),
              cosmicEnd.withValues(alpha: 0.85),
              cosmicStart.withValues(alpha: 0.0),
            ],
            const [0.0, 0.45, 1.0],
          ),
      );
    }

    // Fins
    final finPaint = Paint()..color = cosmicStart;
    final topFin = Path()
      ..moveTo(-5.0, -3.5)
      ..lineTo(-10.2, -7.2)
      ..lineTo(-8.5, -2.0)
      ..close();
    final botFin = Path()
      ..moveTo(-5.0, 3.5)
      ..lineTo(-10.2, 7.2)
      ..lineTo(-8.5, 2.0)
      ..close();
    canvas.drawPath(topFin, finPaint);
    canvas.drawPath(botFin, finPaint);

    // Rocket fuselage
    final hull = Path()
      ..moveTo(-9.2, -3.6)
      ..quadraticBezierTo(-1.0, -5.8, 10.5, 0.0)
      ..quadraticBezierTo(-1.0, 5.8, -9.2, 3.6)
      ..close();
    canvas.drawPath(
      hull,
      Paint()
        ..shader = ui.Gradient.linear(
          const Offset(-9, -5),
          const Offset(10, 5),
          const [Color(0xFFF3F6FF), Color(0xFFD6DCFA), Color(0xFFB5C7F9)],
          const [0.0, 0.5, 1.0],
        ),
    );

    // Nose cone accent
    final nose = Path()
      ..moveTo(5.0, -2.4)
      ..quadraticBezierTo(8.0, -1.2, 10.5, 0.0)
      ..quadraticBezierTo(8.0, 1.2, 5.0, 2.4)
      ..close();
    canvas.drawPath(nose, Paint()..color = cosmicEnd);

    // Porthole window
    canvas.drawCircle(
      const Offset(0.6, 0.0),
      2.3,
      Paint()..color = const Color(0xFF1F2235),
    );
    canvas.drawCircle(
      const Offset(0.6, 0.0),
      1.6,
      Paint()..color = cosmicEnd,
    );
    canvas.drawCircle(
      const Offset(1.1, -0.5),
      0.55,
      Paint()..color = Colors.white,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DesktopTopProgressPainter oldDelegate) =>
      (oldDelegate.progress - progress).abs() > 0.0004 ||
      (oldDelegate.hoverT - hoverT).abs() > 0.001 ||
      oldDelegate.barTop != barTop ||
      oldDelegate.companion != companion ||
      oldDelegate.accentColor != accentColor ||
      (oldDelegate.bass - bass).abs() > 0.004 ||
      (oldDelegate.energy - energy).abs() > 0.004 ||
      (companion != ProgressBarCompanion.none &&
          (oldDelegate.animTimeSec - animTimeSec).abs() > 0.004) ||
      oldDelegate.playing != playing ||
      oldDelegate.reversing != reversing ||
      oldDelegate.hasSnippet != hasSnippet ||
      oldDelegate.snippetStart != snippetStart ||
      oldDelegate.snippetEnd != snippetEnd;
}

/// Formats playback durations (`0:00`, `3:45`, or `1:02:15`).
String formatProgressTimecode(Duration d) {
  if (d.isNegative) return '0:00';
  final total = d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  if (h > 0) {
    return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
  return '$m:${s.toString().padLeft(2, '0')}';
}

/// Floating timecode pills (`44x18`, `r=9`, `y = barTop - 24` or `-36` with
/// companion) and hover seek tooltip (`50x22`, `r=11`, clamped `[78, w - 78]`).
class DesktopProgressTimecodeOverlay extends StatelessWidget {
  const DesktopProgressTimecodeOverlay({
    super.key,
    required this.barWidth,
    required this.barTop,
    required this.hoverT,
    required this.hasCompanion,
    required this.currentTime,
    required this.totalDuration,
    required this.canSeek,
    this.scrubHoverX,
    this.scrubHoverTime,
  });

  final double barWidth;
  final double barTop;
  final double hoverT;
  final bool hasCompanion;
  final Duration currentTime;
  final Duration totalDuration;
  final bool canSeek;
  final double? scrubHoverX;
  final Duration? scrubHoverTime;

  @override
  Widget build(BuildContext context) {
    final ht = hoverT.clamp(0.0, 1.0);
    if (ht <= 0.01 || barWidth < 120) {
      return const SizedBox.shrink();
    }

    final pillTop = barTop - (hasCompanion ? 36.0 : 24.0);
    final pillBg = Color.fromRGBO(20, 20, 20, 0.84 * ht);
    final pillFg = const Color(0xFFE6E6E6).withValues(alpha: ht);

    final showTooltip =
        canSeek && scrubHoverX != null && scrubHoverTime != null && barWidth >= 160;
    final double tooltipCenterX = showTooltip
        ? scrubHoverX!.clamp(78.0, math.max(78.0, barWidth - 78.0))
        : 0.0;

    return IgnorePointer(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 8.0,
            top: pillTop,
            child: _TimecodePill(
              key: const ValueKey('desktop_progress_left_pill'),
              text: formatProgressTimecode(currentTime),
              background: pillBg,
              foreground: pillFg,
            ),
          ),
          Positioned(
            left: math.max(56.0, barWidth - 52.0),
            top: pillTop,
            child: _TimecodePill(
              key: const ValueKey('desktop_progress_right_pill'),
              text: formatProgressTimecode(totalDuration),
              background: pillBg,
              foreground: pillFg,
            ),
          ),
          if (showTooltip)
            Positioned(
              left: tooltipCenterX - 25.0,
              top: pillTop - 2.0,
              child: Container(
                key: const ValueKey('desktop_progress_hover_tooltip'),
                width: 50.0,
                height: 22.0,
                decoration: BoxDecoration(
                  color: Color.fromRGBO(20, 20, 20, 0.90 * ht),
                  borderRadius: BorderRadius.circular(11.0),
                ),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 4.0),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    formatProgressTimecode(scrubHoverTime!),
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12.0,
                      fontWeight: FontWeight.w500,
                      height: 1.0,
                      color: Colors.white.withValues(alpha: ht),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TimecodePill extends StatelessWidget {
  const _TimecodePill({
    super.key,
    required this.text,
    required this.background,
    required this.foreground,
  });

  final String text;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 44.0,
      height: 18.0,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(9.0),
      ),
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 4.0),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          text,
          maxLines: 1,
          style: TextStyle(
            fontSize: 11.0,
            fontWeight: FontWeight.w500,
            height: 1.0,
            color: foreground,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}
