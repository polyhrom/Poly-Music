import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture, ValueListenable;
import 'package:flutter/material.dart';

import '../anim_settings.dart' show ProgressBarCompanion;
import '../art.dart' show artProvider;
import '../flow_surface.dart' show kFlowSpectralColors;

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

/// High-frequency frame state for [DesktopTopProgressPainter] so playback ticks,
/// scrub drags, reversing, and 60–240 Hz companion pulses repaint via `repaint`
/// listenables without rebuilding the player bar widget tree.
@immutable
class DesktopProgressFrame {
  const DesktopProgressFrame({
    this.progress = 0.0,
    this.bass = 0.0,
    this.energy = 0.0,
    this.animTimeSec = 0.0,
    this.reversing = false,
    this.hoverX,
  });

  final double progress;
  final double bass;
  final double energy;
  final double animTimeSec;
  final bool reversing;
  final double? hoverX;

  DesktopProgressFrame copyWith({
    double? progress,
    double? bass,
    double? energy,
    double? animTimeSec,
    bool? reversing,
    double? hoverX,
  }) => DesktopProgressFrame(
    progress: progress ?? this.progress,
    bass: bass ?? this.bass,
    energy: energy ?? this.energy,
    animTimeSec: animTimeSec ?? this.animTimeSec,
    reversing: reversing ?? this.reversing,
    hoverX: hoverX ?? this.hoverX,
  );
}

/// Always-visible Background Split Fill across the full 80px height of the bar.
/// Draws a delicate subtle veil (`~3%` alpha) with matching `12px` radius clipped
/// from `0` to `prog_x = size.width * progress` without washing out the dark bar.
class DesktopBarBackgroundFillPainter extends CustomPainter {
  DesktopBarBackgroundFillPainter({
    this._progress = 0.0,
    this.progressListenable,
    this.radius = 12.0,
    this.horizontalInset = 0.0,
    this.fillColor = const Color.fromRGBO(255, 255, 255, 0.030),
  }) : super(repaint: progressListenable);

  final double _progress;
  final ValueListenable<double>? progressListenable;
  final double radius;
  final double horizontalInset;
  final Color fillColor;

  final Paint _fillPaint = Paint()..isAntiAlias = true;

  double get progress => progressListenable?.value ?? _progress;

  @override
  void paint(Canvas canvas, Size size) {
    final p = progress.clamp(0.0, 1.0);
    if (p <= 0.0005 || fillColor.a <= 0.0001 || size.width <= 0 || size.height <= 0) {
      return;
    }

    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final trackW = math.max(1.0, size.width - horizontalInset * 2.0);
    final progX = (horizontalInset + trackW * p).clamp(0.0, size.width);

    canvas.save();
    canvas.clipRRect(rrect);
    canvas.clipRect(Rect.fromLTWH(0, 0, progX, size.height));
    _fillPaint.color = fillColor;
    canvas.drawRRect(rrect, _fillPaint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DesktopBarBackgroundFillPainter oldDelegate) =>
      oldDelegate.progressListenable != progressListenable ||
      (progressListenable == null &&
          (oldDelegate._progress - _progress).abs() > 0.0004) ||
      oldDelegate.radius != radius ||
      oldDelegate.horizontalInset != horizontalInset ||
      oldDelegate.fillColor != fillColor;
}

/// Paints the top-edge interactive scrubber (adaptive theme-accent reveal on
/// hover, or permanent audio-reactive companion skin: Car, Duck, Nyan, Cosmic).
class DesktopTopProgressPainter extends CustomPainter {
  DesktopTopProgressPainter({
    this._progress = 0.0,
    this._hoverT = 0.0,
    required this.barTop,
    required this.companion,
    required this.accentColor,
    this._bass = 0.0,
    this._energy = 0.0,
    this._animTimeSec = 0.0,
    required this.playing,
    this._reversing = false,
    this.frameListenable,
    this.hoverAnimation,
    Listenable? repaintListenable,
    this.horizontalInset = 8.0,
    this.hasSnippet = false,
    this.snippetStart = 0.0,
    this.snippetEnd = 0.0,
    this.isLight = false,
    this.trackSeed = 0,
  }) : super(
          repaint:
              repaintListenable ??
              (frameListenable != null && hoverAnimation != null
                  ? Listenable.merge([frameListenable, hoverAnimation])
                  : (frameListenable ?? hoverAnimation)),
        );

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

  static final List<Paint> _nyanStripePaints = <Paint>[
    for (final c in _nyanColors) Paint()..color = c,
  ];

  final double _progress;
  final double _hoverT;
  final double barTop;
  final ProgressBarCompanion companion;
  final Color accentColor;
  final double _bass;
  final double _energy;
  final double _animTimeSec;
  final bool playing;
  final bool _reversing;
  final ValueListenable<DesktopProgressFrame>? frameListenable;
  final Animation<double>? hoverAnimation;
  final double horizontalInset;
  final bool hasSnippet;
  final double snippetStart;
  final double snippetEnd;
  final bool isLight;
  final int trackSeed;

  // Reusable Paint instances hoisted out of hot paint() loops.
  final Paint _solidPaint = Paint();
  final Paint _strokePaint = Paint()..style = PaintingStyle.stroke;
  final Paint _shaderPaint = Paint();

  double get progress => frameListenable?.value.progress ?? _progress;
  double get hoverT => hoverAnimation != null
      ? Curves.easeOutCubic.transform(hoverAnimation!.value)
      : _hoverT;
  double get bass => frameListenable?.value.bass ?? _bass;
  double get energy => frameListenable?.value.energy ?? _energy;
  double get animTimeSec => frameListenable?.value.animTimeSec ?? _animTimeSec;
  bool get reversing => frameListenable?.value.reversing ?? _reversing;
  double? get hoverX => frameListenable?.value.hoverX;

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

    if (companion == ProgressBarCompanion.waveform) {
      _paintWaveform(canvas, trackLeft, trackWidth, barY, fillX);
      return;
    }

    _paintCompanion(canvas, size, trackLeft, trackWidth, barY, fillX);
  }

  /// Default E + C + A: clean rounded 3px spectral strip (4.5px on hover),
  /// delicate subtle thermal glow beneath played strip, and horizontal capsule playhead.
  void _paintStandard(
    Canvas canvas,
    double trackLeft,
    double trackWidth,
    double barY,
    double fillX,
  ) {
    final ht = hoverT.clamp(0.0, 1.0);
    final hx = hoverX;
    final p = progress.clamp(0.0, 1.0);
    final trackH = 3.0 + 1.5 * ht;
    final r = Radius.circular(trackH * 0.5);
    final top = barY - trackH * 0.5;
    final railBase = isLight ? const Color(0xFF111214) : Colors.white;

    // 1. Clean rounded unplayed track
    _solidPaint.color = railBase.withValues(alpha: isLight ? 0.14 : 0.12);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(trackLeft, top, trackWidth, trackH),
        r,
      ),
      _solidPaint,
    );

    // Optional snippet highlight
    if (hasSnippet && snippetEnd > snippetStart) {
      final sx = trackLeft + trackWidth * snippetStart.clamp(0.0, 1.0);
      final ex = trackLeft + trackWidth * snippetEnd.clamp(0.0, 1.0);
      if (ex > sx + 1.0) {
        _solidPaint.color = railBase.withValues(alpha: isLight ? 0.24 : 0.24);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(sx, top, ex - sx, trackH),
            r,
          ),
          _solidPaint,
        );
      }
    }

    // Subtle hover preview extension
    if (hx != null && ht > 0.05) {
      final previewRight = hx.clamp(trackLeft, trackLeft + trackWidth);
      if (previewRight > fillX + 1.0) {
        _solidPaint.color = railBase.withValues(alpha: isLight ? 0.22 : 0.22);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(fillX, top, previewRight - fillX, trackH),
            r,
          ),
          _solidPaint,
        );
      }
    }

    final fillW = (fillX - trackLeft).clamp(0.0, trackWidth);
    if (p > 0.0004 && fillW > 0.5) {
      if (isLight) {
        // Light theme (Flow Paper): crisp matte black strip + subtle ink shadow + pure black capsule
        final glowPaint = Paint()
          ..color = const Color(0xFF111214).withValues(alpha: 0.14 + 0.08 * ht)
          ..maskFilter = ui.MaskFilter.blur(ui.BlurStyle.normal, 3.5 + 1.5 * ht);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(trackLeft, top + 0.75, fillW, trackH + 1.5),
            r,
          ),
          glowPaint,
        );

        _solidPaint.color = const Color(0xFF111214);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(trackLeft, top, fillW, trackH),
            r,
          ),
          _solidPaint,
        );
      } else {
        // Dark theme: spectral thermal rainbow strip + delicate soft thermal glow
        final spectralShader = ui.Gradient.linear(
          Offset(trackLeft, barY),
          Offset(trackLeft + math.max(trackWidth, 1.0), barY),
          kFlowSpectralColors,
          const [0.0, 0.22, 0.45, 0.66, 0.84, 1.0],
        );

        final glowPaint = Paint()
          ..shader = spectralShader
          ..maskFilter = ui.MaskFilter.blur(ui.BlurStyle.normal, 4.0 + 1.8 * ht)
          ..color = Colors.white.withValues(alpha: 0.34 + 0.14 * ht);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(trackLeft, top + 0.75, fillW, trackH + 2.0),
            r,
          ),
          glowPaint,
        );

        _shaderPaint.shader = spectralShader;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(trackLeft, top, fillW, trackH),
            r,
          ),
          _shaderPaint,
        );
        _shaderPaint.shader = null;
      }

      // 4. Minimal horizontal capsule playhead from C
      final capW = 9.0 + 3.0 * ht;
      final capH = 5.0 + 1.5 * ht;
      final capRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          (fillX - capW * 0.65).clamp(
            trackLeft,
            math.max(trackLeft, trackLeft + trackWidth - capW),
          ),
          barY - capH * 0.5,
          capW,
          capH,
        ),
        Radius.circular(capH * 0.5),
      );
      final capShadow = Paint()
        ..color = (isLight ? const Color(0xFF0C0C0E) : Colors.white)
            .withValues(alpha: isLight ? 0.24 : (0.38 + 0.16 * ht))
        ..maskFilter = ui.MaskFilter.blur(ui.BlurStyle.normal, 3.0 + 1.5 * ht);
      canvas.drawRRect(capRect, capShadow);

      _solidPaint.color = isLight ? const Color(0xFF0C0C0E) : Colors.white;
      canvas.drawRRect(capRect, _solidPaint);
    }
  }

  void _paintWaveform(
    Canvas canvas,
    double trackLeft,
    double trackWidth,
    double barY,
    double fillX,
  ) {
    final ht = hoverT.clamp(0.0, 1.0);
    final hx = hoverX;
    final p = progress.clamp(0.0, 1.0);

    // Precision Sculpted Acoustic Micro-Waveform along the top edge of the dock.
    // Every track gets a deterministic musical envelope; played bars illuminate
    // in the Flow Surface thermal spectrum and breathe gently with playback.
    const barW = 2.3;
    const pitch = 4.9;
    final count = math.max(12, (trackWidth / pitch).floor());
    final seed = (trackSeed & 0xFFFF) * 0.0173 + 1.37;
    final baseY = barY + 0.5;
    final railBase = isLight ? const Color(0xFF0C0C0E) : Colors.white;

    final spectralShader = ui.Gradient.linear(
      Offset(trackLeft, baseY),
      Offset(trackLeft + math.max(trackWidth, 1.0), baseY),
      kFlowSpectralColors,
      const [0.0, 0.22, 0.44, 0.66, 0.84, 1.0],
    );
    _shaderPaint.shader = spectralShader;

    double barHeightFor(int i, double x, double frac) {
      // Multi-octave organic musical phrase + drum transient peaks
      final phrase =
          0.42 +
          0.26 * math.sin(frac * 9.5 + seed) +
          0.18 * math.sin(frac * 23.0 + seed * 2.3) +
          0.14 * math.cos(frac * 51.0 - seed * 1.7);
      // Hash-like deterministic per-bar micro-variation
      final h = math.sin(i * 12.9898 + seed * 78.233) * 43758.5453;
      final micro = h - h.floorToDouble();
      var amp = (phrase * 0.72 + micro * 0.28).clamp(0.16, 1.0);

      // Gentle taper at extreme left/right corners so bars hug rounded dock
      final edge = math.min(frac * 18.0, (1.0 - frac) * 18.0).clamp(0.28, 1.0);
      amp *= edge;

      // Subtle living motion across played bars & right around playhead when playing
      if (playing && x <= fillX + 18.0) {
        final distToHead = (x - fillX).abs();
        final headBoost = math.exp(-(distToHead * distToHead) / 720.0);
        final travel =
            0.5 + 0.5 * math.sin(frac * 36.0 - animTimeSec * 5.2 + seed);
        amp += (0.12 * travel + 0.28 * headBoost) * (0.45 + 0.55 * bass);
      }

      // Silky Gaussian cursor magnification lens on hover / scrub
      double hoverBoost = 0.0;
      if (hx != null && ht > 0.01) {
        final dx = x - hx;
        hoverBoost = math.exp(-(dx * dx) / 1450.0) * 5.2 * ht;
      }

      final minH = 2.4 + 0.9 * ht;
      final maxH = 8.4 + 3.4 * ht;
      return (minH + amp.clamp(0.0, 1.35) * (maxH - minH) + hoverBoost)
          .clamp(2.2, 16.5);
    }

    // 1. Subtle resting hairline anchor underneath the micro-bars
    _solidPaint.color = railBase.withValues(alpha: isLight ? 0.08 : 0.09);
    canvas.drawRect(Rect.fromLTWH(trackLeft, baseY, trackWidth, 1.0), _solidPaint);

    // 2. Draw all precision vertical capsule micro-bars
    final previewRight = (hx != null && ht > 0.05) ? hx.clamp(trackLeft, trackLeft + trackWidth) : null;
    for (var i = 0; i < count; i++) {
      final frac = (i + 0.5) / count;
      final x = trackLeft + frac * trackWidth;
      final h = barHeightFor(i, x, frac);
      // Anchor 75% upward above top edge, 25% gently seated into bar rim
      final topY = baseY - h * 0.78;
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x - barW * 0.5, topY, barW, h),
        const Radius.circular(1.3),
      );

      final isPlayed = p > 0.0005 && x <= fillX;
      if (isPlayed) {
        canvas.drawRRect(rect, _shaderPaint);
      } else {
        final inSnippet =
            hasSnippet && snippetEnd > snippetStart && frac >= snippetStart && frac <= snippetEnd;
        final inPreview =
            previewRight != null && x > fillX && x <= previewRight;
        final alpha = inPreview
            ? (isLight ? 0.34 : 0.36)
            : (inSnippet
                ? (isLight ? 0.25 : 0.28)
                : ((isLight ? 0.14 : 0.15) + 0.06 * ht));
        _solidPaint.color = railBase.withValues(alpha: alpha);
        canvas.drawRRect(rect, _solidPaint);
      }
    }
    _shaderPaint.shader = null;

    // 3. Soft thermal halo + razor-clean vertical playhead needle
    if (p > 0.0005) {
      final headH = 11.0 + 4.5 * ht + (playing ? bass * 2.2 : 0.0);
      final headTop = baseY - headH * 0.76;

      final glowPaint = Paint()
        ..shader = spectralShader
        ..maskFilter = const ui.MaskFilter.blur(ui.BlurStyle.normal, 5.5)
        ..color = Colors.white.withValues(alpha: isLight ? 0.32 : 0.62);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(fillX - 4.0, headTop - 1.0, 8.0, headH + 2.0),
          const Radius.circular(4.0),
        ),
        glowPaint,
      );

      _solidPaint.color = isLight ? const Color(0xFF0C0C0E) : Colors.white;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(fillX - 1.35, headTop, 2.7, headH),
          const Radius.circular(1.4),
        ),
        _solidPaint,
      );
    }
  }

  void _paintCompanion(
    Canvas canvas,
    Size size,
    double trackLeft,
    double trackWidth,
    double barY,
    double fillX,
  ) {
    final fillW = (fillX - trackLeft).clamp(0.0, trackWidth);

    // Duck companion owns the entire water track (calm unplayed water + animated
    // played ocean wave), so skip the generic monochrome base rail.
    if (companion == ProgressBarCompanion.duck) {
      paintDuckProgressBar(
        canvas: canvas,
        size: size,
        trackLeft: trackLeft,
        trackWidth: trackWidth,
        barY: barY,
        fillX: fillX,
        playing: playing,
        animTimeSec: animTimeSec,
        bass: bass,
        energy: energy,
        isLight: isLight,
        hoverT: hoverT,
        hoverX: hoverX,
        hasSnippet: hasSnippet,
        snippetStart: snippetStart,
        snippetEnd: snippetEnd,
      );
      return;
    }

    // Permanent 3px thin rail: subtle dark hairline in light/Paper mode, white in OLED dark.
    const trackH = 3.0;
    const trackR = Radius.circular(1.5);
    final top = barY - trackH / 2.0;

    _solidPaint.color = (isLight ? const Color(0xFF101012) : Colors.white)
        .withValues(alpha: isLight ? 0.14 : 0.13);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(trackLeft, top, trackWidth, trackH),
        trackR,
      ),
      _solidPaint,
    );

    switch (companion) {
      case ProgressBarCompanion.car:
        _paintCarCompanion(canvas, trackLeft, top, trackH, fillW, fillX, barY);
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
      case ProgressBarCompanion.duck:
      case ProgressBarCompanion.none:
      case ProgressBarCompanion.waveform:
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
    final curBass = bass;
    final curEnergy = energy;
    final curTime = animTimeSec;
    final curReversing = reversing;

    // Red trail (#E82238)
    if (fillW > 0.5) {
      _solidPaint.color = carRed;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(trackLeft, top, fillW, trackH),
          const Radius.circular(1.5),
        ),
        _solidPaint,
      );
    }

    final dir = curReversing ? -1.0 : 1.0;
    final activeMotion = playing || curReversing;
    final vibY = activeMotion
        ? (math.sin(curTime * 44.0) * curBass * 1.35 - curBass * 0.75)
        : 0.0;

    // 1. Translucent gradient headlight beam (ahead of car; left when reversing!)
    final beamOriginX = fillX + dir * 13.0;
    final beamLen = 46.0 + curEnergy * 16.0;
    final beamEndX = beamOriginX + dir * beamLen;
    final beamY = barY - 6.5 + vibY * 0.5;
    final beamPath = Path()
      ..moveTo(beamOriginX, beamY - 2.0)
      ..lineTo(beamEndX, beamY - 10.5)
      ..lineTo(beamEndX, beamY + 6.5)
      ..lineTo(beamOriginX, beamY + 2.2)
      ..close();
    final beamAlpha = activeMotion ? (0.36 + curEnergy * 0.22) : 0.22;
    _shaderPaint.shader = ui.Gradient.linear(
      Offset(beamOriginX, beamY),
      Offset(beamEndX, beamY),
      [
        const Color(0xFFFFF4C2).withValues(alpha: beamAlpha),
        const Color(0xFFFFF4C2).withValues(alpha: 0.0),
      ],
    );
    canvas.drawPath(beamPath, _shaderPaint);

    // 2. Three fading exhaust circles behind tailpipe (right when reversing!)
    if (activeMotion) {
      final tailBaseX = fillX - dir * 14.5;
      final tailBaseY = barY - 3.6;
      for (var i = 0; i < 3; i++) {
        final cycle = (curTime * 2.2 + i / 3.0) % 1.0;
        final puffX = tailBaseX - dir * (4.0 + cycle * 22.0);
        final puffY =
            tailBaseY - cycle * 7.5 + math.sin(cycle * math.pi * 2.0 + i) * 1.4;
        final puffR = 2.0 + cycle * 3.1 + curBass * 0.8;
        final puffA = ((1.0 - cycle) * (0.42 + curBass * 0.22)).clamp(0.0, 0.7);
        _solidPaint.color = const Color(0xFFDCE0EA).withValues(alpha: puffA);
        canvas.drawCircle(
          Offset(puffX, puffY),
          puffR,
          _solidPaint,
        );
      }
    }

    // 3. Vector Car Sprite (mirrored on X when reversing)
    canvas.save();
    canvas.translate(fillX, barY);
    if (curReversing) {
      canvas.scale(-1.0, 1.0);
    }

    // Soft contact shadow on rail
    _solidPaint.color = Colors.black.withValues(alpha: 0.36);
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(0, -0.5), width: 28, height: 3.5),
      _solidPaint,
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

    _shaderPaint.shader = ui.Gradient.linear(
      const Offset(0, -15),
      const Offset(0, -3),
      [const Color(0xFFFF3A4E), carRed, const Color(0xFFB31224)],
      const [0.0, 0.55, 1.0],
    );
    canvas.drawPath(bodyPath, _shaderPaint);

    // Subtle metallic highlight stripe along roof
    _strokePaint
      ..color = Colors.white.withValues(alpha: 0.40)
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      const Offset(-3.2, -13.6),
      const Offset(4.8, -13.6),
      _strokePaint,
    );

    // Cabin windows
    final windowPath = Path()
      ..moveTo(-5.2, -9.8)
      ..lineTo(-2.6, -13.2)
      ..lineTo(4.4, -13.2)
      ..lineTo(7.8, -9.8)
      ..close();
    _shaderPaint.shader = ui.Gradient.linear(
      const Offset(0, -13.2),
      const Offset(0, -9.8),
      [const Color(0xFFD6F1FF), const Color(0xFF7CB6D9)],
    );
    canvas.drawPath(windowPath, _shaderPaint);

    // Window pillar
    _strokePaint
      ..color = const Color(0xFFB31224)
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.butt;
    canvas.drawLine(
      const Offset(0.5, -13.2),
      const Offset(0.0, -9.8),
      _strokePaint,
    );

    // Headlight & taillight lenses
    _solidPaint.color = const Color(0xFFFFF5B8);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(12.2, -7.8, 2.6, 2.2),
        const Radius.circular(1.0),
      ),
      _solidPaint,
    );
    _solidPaint.color = const Color(0xFFFF6B6B);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-14.2, -7.6, 2.0, 2.2),
        const Radius.circular(0.8),
      ),
      _solidPaint,
    );
    canvas.restore(); // end chassis vibration

    // Wheels (grounded on track, spinning rim spoke)
    final wheelAngle = activeMotion ? curTime * 14.0 : 0.0;
    final sx = math.cos(wheelAngle) * 1.4;
    final sy = math.sin(wheelAngle) * 1.4;
    final spokeOff = Offset(sx, sy);
    _strokePaint
      ..color = const Color(0xFF525866)
      ..strokeWidth = 0.9;
    for (final wx in const [-7.8, 8.2]) {
      final center = Offset(wx, -3.2);
      _solidPaint.color = const Color(0xFF191A1F);
      canvas.drawCircle(center, 3.3, _solidPaint);
      _solidPaint.color = const Color(0xFFCFD6E0);
      canvas.drawCircle(center, 1.7, _solidPaint);
      canvas.drawLine(center - spokeOff, center + spokeOff, _strokePaint);
    }

    canvas.restore();
  }

  // Duck companion is rendered via shared [paintDuckProgressBar] below so
  // desktop bar, full player, mini-player, and settings preview stay 1:1.

  void _paintNyanCompanion(
    Canvas canvas,
    double trackLeft,
    double fillW,
    double fillX,
    double barY,
  ) {
    final curBass = bass;
    final curTime = animTimeSec;

    // 6-stripe pixel rainbow in 10px segments alternating up/down by (1 + beat * 2.2)px
    const segW = 10.0;
    const stripeH = 2.0;
    final rainbowTotalH = _nyanColors.length * stripeH;
    final baseTopY = barY - rainbowTotalH * 0.72;
    final waveAmp = 1.0 + (playing ? curBass * 2.2 : 0.0);
    final phaseTick = playing ? (curTime * 6.0).floor() : 0;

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
            _nyanStripePaints[c],
          );
        }
      }
      canvas.restore();
    }

    // Crisp pixel-art Nyan Cat sprite anchored at (fillX, barY)
    final bobY = playing ? math.sin(curTime * 12.0) * (0.9 + curBass * 1.4) : 0.0;
    final step = playing ? ((curTime * 8.0).floor() & 1) : 0;
    const p = 1.65; // pixel size in logical px

    void px(double gx, double gy, double gw, double gh, Color color) {
      _solidPaint.color = color;
      canvas.drawRect(
        Rect.fromLTWH(gx * p, gy * p, gw * p, gh * p),
        _solidPaint,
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
    final curBass = bass;
    final curEnergy = energy;
    final curTime = animTimeSec;

    // Gradient trail #9B84EC -> #52B6FF
    if (fillW > 0.5) {
      final trailRect = Rect.fromLTWH(trackLeft, top - 0.25, fillW, trackH + 0.5);
      _shaderPaint.shader = ui.Gradient.linear(
        Offset(trackLeft, barY),
        Offset(fillX, barY),
        const [cosmicStart, cosmicEnd],
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(trailRect, const Radius.circular(2.0)),
        _shaderPaint,
      );

      // Twinkling 2x2px stardust particles trailing behind sprite
      const starCount = 14;
      final span = math.min(fillW, 140.0);
      for (var i = 0; i < starCount; i++) {
        final seed = (i * 0.6180339887) % 1.0;
        final drift = playing ? (curTime * (0.28 + seed * 0.35)) : 0.0;
        final fracBack = (seed + drift) % 1.0;
        final sx = fillX - 6.0 - fracBack * span;
        if (sx < trackLeft) continue;
        final sy =
            barY -
            3.0 +
            math.sin(i * 2.7 + curTime * 1.9) * 8.5 -
            fracBack * 4.5;
        final twinkle =
            0.25 +
            0.75 *
                (0.5 + 0.5 * math.sin(curTime * (4.0 + i * 0.9) + i * 1.7));
        final fadeOut = (1.0 - fracBack).clamp(0.0, 1.0);
        final alpha = (twinkle * fadeOut * (playing ? 0.95 : 0.55)).clamp(
          0.0,
          1.0,
        );
        final starColor = i % 3 == 0
            ? Colors.white
            : (i % 3 == 1 ? cosmicEnd : cosmicStart);
        _solidPaint.color = starColor.withValues(alpha: alpha);
        canvas.drawRect(Rect.fromLTWH(sx, sy, 2.0, 2.0), _solidPaint);
      }
    }

    final floatY = playing ? math.sin(curTime * 4.5) * (1.8 + curEnergy * 1.5) : 0.0;

    // Soft glow under sprite when bass > 0.25
    if (playing && curBass > 0.25) {
      final glowStrength = ((curBass - 0.25) / 0.75).clamp(0.0, 1.0);
      final glowRadius = 15.0 + glowStrength * 11.0;
      final glowCenter = Offset(fillX, barY - 4.0);
      _shaderPaint.shader = ui.Gradient.radial(
        glowCenter,
        glowRadius,
        [
          cosmicEnd.withValues(alpha: 0.42 * glowStrength),
          cosmicStart.withValues(alpha: 0.24 * glowStrength),
          cosmicStart.withValues(alpha: 0.0),
        ],
        const [0.0, 0.5, 1.0],
      );
      canvas.drawCircle(glowCenter, glowRadius, _shaderPaint);
    }

    // Sleek cosmic rocket / starship sprite
    canvas.save();
    canvas.translate(fillX, barY - 9.0 + floatY);
    canvas.rotate(playing ? math.sin(curTime * 3.8) * 0.06 : 0.0);

    // Thruster flame behind rocket
    if (playing) {
      final flameLen = 7.0 + curBass * 9.0 + math.sin(curTime * 38.0) * 1.8;
      final flamePath = Path()
        ..moveTo(-9.5, -2.2)
        ..lineTo(-9.5 - flameLen, 0.0)
        ..lineTo(-9.5, 2.2)
        ..close();
      _shaderPaint.shader = ui.Gradient.linear(
        const Offset(-9.5, 0),
        Offset(-9.5 - flameLen, 0),
        [
          Colors.white.withValues(alpha: 0.95),
          cosmicEnd.withValues(alpha: 0.85),
          cosmicStart.withValues(alpha: 0.0),
        ],
        const [0.0, 0.45, 1.0],
      );
      canvas.drawPath(flamePath, _shaderPaint);
    }

    // Fins
    _solidPaint.color = cosmicStart;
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
    canvas.drawPath(topFin, _solidPaint);
    canvas.drawPath(botFin, _solidPaint);

    // Rocket fuselage
    final hull = Path()
      ..moveTo(-9.2, -3.6)
      ..quadraticBezierTo(-1.0, -5.8, 10.5, 0.0)
      ..quadraticBezierTo(-1.0, 5.8, -9.2, 3.6)
      ..close();
    _shaderPaint.shader = ui.Gradient.linear(
      const Offset(-9, -5),
      const Offset(10, 5),
      const [Color(0xFFF3F6FF), Color(0xFFD6DCFA), Color(0xFFB5C7F9)],
      const [0.0, 0.5, 1.0],
    );
    canvas.drawPath(hull, _shaderPaint);

    // Nose cone accent
    final nose = Path()
      ..moveTo(5.0, -2.4)
      ..quadraticBezierTo(8.0, -1.2, 10.5, 0.0)
      ..quadraticBezierTo(8.0, 1.2, 5.0, 2.4)
      ..close();
    _solidPaint.color = cosmicEnd;
    canvas.drawPath(nose, _solidPaint);

    // Porthole window
    _solidPaint.color = const Color(0xFF1F2235);
    canvas.drawCircle(const Offset(0.6, 0.0), 2.3, _solidPaint);
    _solidPaint.color = cosmicEnd;
    canvas.drawCircle(const Offset(0.6, 0.0), 1.6, _solidPaint);
    _solidPaint.color = Colors.white;
    canvas.drawCircle(const Offset(1.1, -0.5), 0.55, _solidPaint);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DesktopTopProgressPainter oldDelegate) =>
      oldDelegate.frameListenable != frameListenable ||
      oldDelegate.hoverAnimation != hoverAnimation ||
      (frameListenable == null &&
          ((oldDelegate._progress - _progress).abs() > 0.0004 ||
              (oldDelegate._bass - _bass).abs() > 0.004 ||
              (oldDelegate._energy - _energy).abs() > 0.004 ||
              (companion != ProgressBarCompanion.none &&
                  (oldDelegate._animTimeSec - _animTimeSec).abs() > 0.004) ||
              oldDelegate._reversing != _reversing)) ||
      (hoverAnimation == null &&
          (oldDelegate._hoverT - _hoverT).abs() > 0.001) ||
      oldDelegate.barTop != barTop ||
      oldDelegate.horizontalInset != horizontalInset ||
      oldDelegate.companion != companion ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.playing != playing ||
      oldDelegate.hasSnippet != hasSnippet ||
      oldDelegate.snippetStart != snippetStart ||
      oldDelegate.snippetEnd != snippetEnd ||
      oldDelegate.isLight != isLight ||
      oldDelegate.trackSeed != trackSeed;
}

/// Smooth dual-frequency water surface displacement (positive = upward above
/// `barY`) at horizontal distance [distBehindDuck] (`fillX - x`) behind the duck.
/// Waves radiate backward from the swimming duck while [playing] and settle to
/// a gentle, calm surface when paused.
double duckWaterWaveOffset({
  required double distBehindDuck,
  required double animTimeSec,
  required bool playing,
  double bass = 0.0,
  double energy = 0.0,
  double scale = 1.0,
}) {
  final ampScale = playing ? 1.0 : 0.28;
  final t = playing ? animTimeSec : 0.35;
  final a1 = (1.55 + (playing ? bass.clamp(0.0, 1.0) * 0.45 : 0.0)) *
      scale *
      ampScale;
  final a2 = (0.52 + (playing ? energy.clamp(0.0, 1.0) * 0.22 : 0.0)) *
      scale *
      ampScale;
  final phi1 = distBehindDuck * 0.115 - t * 4.2;
  final phi2 = distBehindDuck * 0.235 - t * 6.8 + 1.1;
  return a1 * math.sin(phi1) + a2 * math.sin(phi2);
}

/// Gentle duck pitch tilt in radians (positive = clockwise / nose down)
/// following the analytical slope of [duckWaterWaveOffset] at the duck's X,
/// bounded within ±6°..±9° (±0.105..±0.157 rad) while playing and calm when paused.
double duckSwimPitchAngle({
  required double animTimeSec,
  required bool playing,
  double bass = 0.0,
  double energy = 0.0,
}) {
  if (!playing) return 0.024;
  final t = animTimeSec;
  final b = bass.clamp(0.0, 1.0);
  final e = energy.clamp(0.0, 1.0);
  final w1 = (1.55 + b * 0.45) * 0.115 * math.cos(-t * 4.2);
  final w2 = (0.52 + e * 0.22) * 0.235 * math.cos(-t * 6.8 + 1.1);
  return ((w1 + w2) * 0.46).clamp(-0.157, 0.157);
}

/// Computes the responsive scale factor for the duck companion so it renders
/// cleanly with zero clipping across compact mini-players (24–28px), Settings
/// previews, full players (36–48px), and the 80px desktop bar.
double duckCompanionScaleForHeadroom(double headroomAboveWater) =>
    ((headroomAboveWater - 2.5) / 21.5).clamp(0.54, 1.0);

double _duckSmoothstep(double e0, double e1, double x) {
  final denom = e1 - e0;
  final t = denom.abs() < 1e-6 ? 0.0 : ((x - e0) / denom).clamp(0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

/// Paints the upgraded Duck progress bar style (1:1 with `shared_flow.js`):
/// - Unplayed right track: sleek calm translucent blue-tinted water line
/// - Played left track: animated dual-frequency ocean-blue sine wave (`#29B6F6`
///   / `#0288D1`) with translucent water fill, subsurface wake ribbon, and
///   crisp foam/crest highlight
/// - Side-profile yellow rubber duck sitting right at the waterline (bottom
///   ~20% subtly dipped behind translucent water + white foam collar), bobbing
///   with the exact water height and rocking gently (±6–9°) with the wave slope
/// - Trailing wake ripples & floating glossy bubbles behind the duck's tail
void paintDuckProgressBar({
  required Canvas canvas,
  required Size size,
  required double trackLeft,
  required double trackWidth,
  required double barY,
  required double fillX,
  required bool playing,
  required double animTimeSec,
  double bass = 0.0,
  double energy = 0.0,
  bool isLight = false,
  double hoverT = 0.0,
  double? hoverX,
  bool hasSnippet = false,
  double snippetStart = 0.0,
  double snippetEnd = 0.0,
}) {
  if (trackWidth <= 1.0) return;

  final trackRight = trackLeft + trackWidth;
  final clampedFillX = fillX.clamp(trackLeft, trackRight);
  final fillW = (clampedFillX - trackLeft).clamp(0.0, trackWidth);
  final curBass = bass.clamp(0.0, 1.0);
  final curEnergy = energy.clamp(0.0, 1.0);
  final ht = hoverT.clamp(0.0, 1.0);

  final s = duckCompanionScaleForHeadroom(barY);
  final availBelow = math.max(3.5, size.height - barY);
  final waterDepth =
      (availBelow * 0.58).clamp(2.2, 4.4) * (0.76 + 0.24 * s);
  final waterBottom = barY + waterDepth;

  final taperLeftLen = math.min(12.0 * s, fillW * 0.35);
  final waterStartX =
      fillW > 1.0 ? trackLeft : math.max(trackLeft, clampedFillX - 9.5 * s);
  final waterEndX = math.min(trackRight, clampedFillX + 10.5 * s);

  double waveYAt(double x) {
    final leftTaper = taperLeftLen > 0.5
        ? ((x - trackLeft) / taperLeftLen).clamp(0.0, 1.0)
        : 1.0;
    final frontBlend = 1.0 -
        _duckSmoothstep(
          clampedFillX + 4.5 * s,
          clampedFillX + 10.5 * s,
          x,
        );
    final off = duckWaterWaveOffset(
      distBehindDuck: clampedFillX - x,
      animTimeSec: animTimeSec,
      playing: playing,
      bass: curBass,
      energy: curEnergy,
      scale: s,
    );
    return barY - off * leftTaper * frontBlend;
  }

  final solidPaint = Paint()..isAntiAlias = true;
  final strokePaint = Paint()
    ..isAntiAlias = true
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  final shaderPaint = Paint()..isAntiAlias = true;

  // -------------------------------------------------------------------------
  // 1. Unplayed calm water line (soft blue-tinted translucent water surface)
  // -------------------------------------------------------------------------
  final calmH = math.max(2.0, 2.5 * s + 0.6 * ht);
  final calmTop = barY + 0.4 - calmH * 0.5;
  final calmBottom = calmTop + calmH;
  final calmR = Radius.circular(calmH * 0.5);

  solidPaint.color = isLight
      ? const Color(0xFF0288D1).withValues(alpha: 0.22 + 0.05 * ht)
      : const Color(0xFF38BDF8).withValues(alpha: 0.20 + 0.06 * ht);
  canvas.drawRRect(
    RRect.fromRectAndRadius(
      Rect.fromLTWH(trackLeft, calmTop, trackWidth, calmH),
      calmR,
    ),
    solidPaint,
  );

  // Subtle calm surface glint on the unplayed right segment
  if (trackRight > clampedFillX + 6.0 * s) {
    final glintStart = math.min(trackRight, clampedFillX + 6.0 * s);
    strokePaint
      ..color = isLight
          ? const Color(0xFF29B6F6).withValues(alpha: 0.34)
          : const Color(0xFFBAE6FD).withValues(alpha: 0.24)
      ..strokeWidth = 0.85;
    canvas.drawLine(
      Offset(glintStart, calmTop + 0.45),
      Offset(trackRight - calmH * 0.4, calmTop + 0.45),
      strokePaint,
    );
  }

  // Optional snippet highlight on calm water
  if (hasSnippet && snippetEnd > snippetStart) {
    final sx = trackLeft + trackWidth * snippetStart.clamp(0.0, 1.0);
    final ex = trackLeft + trackWidth * snippetEnd.clamp(0.0, 1.0);
    if (ex > sx + 1.0) {
      solidPaint.color = const Color(0xFF29B6F6).withValues(
        alpha: isLight ? 0.30 : 0.34,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(sx, calmTop, ex - sx, calmH),
          calmR,
        ),
        solidPaint,
      );
    }
  }

  // Subtle hover preview extension ahead of duck
  if (hoverX != null && ht > 0.05) {
    final prevR = hoverX.clamp(trackLeft, trackRight);
    if (prevR > clampedFillX + 2.0) {
      solidPaint.color = const Color(0xFF29B6F6).withValues(
        alpha: (isLight ? 0.26 : 0.30) * ht,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(clampedFillX, calmTop, prevR - clampedFillX, calmH),
          calmR,
        ),
        solidPaint,
      );
    }
  }

  // -------------------------------------------------------------------------
  // 2. Played animated water surface (dual-frequency ocean/sky-blue sine wave)
  // -------------------------------------------------------------------------
  final waterSpan = waterEndX - waterStartX;
  if (waterSpan > 1.5) {
    final step = math.max(1.8, 2.4 * s);
    final wavePts = <Offset>[];
    for (var x = waterStartX; x < waterEndX; x += step) {
      wavePts.add(Offset(x, waveYAt(x)));
    }
    wavePts.add(Offset(waterEndX, waveYAt(waterEndX)));

    final crestPath = Path()..moveTo(wavePts.first.dx, wavePts.first.dy);
    for (var i = 1; i < wavePts.length; i++) {
      crestPath.lineTo(wavePts[i].dx, wavePts[i].dy);
    }

    // Translucent water fill beneath the undulating wave, curving smoothly
    // into the calm unplayed water line at the bow (zero hard vertical step).
    final bowJoinX =
        math.max(waterStartX + 2.0 * s, math.min(waterEndX - 1.5 * s, clampedFillX + 2.5 * s));
    final fillPath = Path.from(crestPath)
      ..lineTo(waterEndX, calmBottom)
      ..cubicTo(
        math.min(waterEndX, clampedFillX + 7.6 * s),
        calmBottom,
        math.min(waterEndX, clampedFillX + 5.6 * s),
        waterBottom,
        bowJoinX,
        waterBottom,
      )
      ..lineTo(waterStartX + 1.6 * s, waterBottom)
      ..quadraticBezierTo(
        waterStartX,
        waterBottom,
        waterStartX,
        math.min(waterBottom, wavePts.first.dy + 1.2),
      )
      ..close();

    shaderPaint.shader = ui.Gradient.linear(
      Offset(0, barY - 2.8 * s),
      Offset(0, waterBottom),
      isLight
          ? [
              const Color(0xFF29B6F6).withValues(alpha: 0.84),
              const Color(0xFF0288D1).withValues(alpha: 0.88),
              const Color(0xFF0277BD).withValues(alpha: 0.28),
            ]
          : [
              const Color(0xFF29B6F6).withValues(alpha: 0.88),
              const Color(0xFF0288D1).withValues(alpha: 0.72),
              const Color(0xFF01579B).withValues(alpha: 0.22),
            ],
      const [0.0, 0.56, 1.0],
    );
    canvas.drawPath(fillPath, shaderPaint);

    // Subsurface frothy wake ribbon trailing behind the duck (reference image motif)
    if (fillW > 14.0 * s) {
      final wakeLen = math.min(fillW - 2.0, 92.0 * s);
      final wakeStart = math.max(trackLeft + 2.0, clampedFillX - wakeLen);
      final wakeEnd = math.max(wakeStart + 2.0, clampedFillX - 4.0 * s);
      if (wakeEnd > wakeStart + 3.0) {
        final wakePath = Path();
        var first = true;
        for (var x = wakeStart; x <= wakeEnd; x += math.max(2.2, 3.0 * s)) {
          final dist = clampedFillX - x;
          final ribbonY = waveYAt(x) +
              (1.25 + 0.45 * math.sin(dist * 0.19 - animTimeSec * 5.4)) * s;
          final yClamped = ribbonY.clamp(barY - 3.0 * s, waterBottom - 0.5);
          if (first) {
            wakePath.moveTo(x, yClamped);
            first = false;
          } else {
            wakePath.lineTo(x, yClamped);
          }
        }
        strokePaint
          ..shader = ui.Gradient.linear(
            Offset(wakeStart, barY),
            Offset(wakeEnd, barY),
            [
              const Color(0xFF81D4FA).withValues(alpha: 0.0),
              const Color(0xFFB3E5FC).withValues(alpha: isLight ? 0.55 : 0.42),
              const Color(0xFFE1F5FE).withValues(alpha: isLight ? 0.78 : 0.62),
            ],
            const [0.0, 0.55, 1.0],
          )
          ..strokeWidth = math.max(0.9, 1.25 * s);
        canvas.drawPath(wakePath, strokePaint);
        strokePaint.shader = null;
      }
    }

    // Brighter foam/crest highlight along the top wave surface
    strokePaint
      ..shader = ui.Gradient.linear(
        Offset(waterStartX, barY),
        Offset(waterEndX, barY),
        isLight
            ? [
                const Color(0xFF0288D1).withValues(alpha: 0.72),
                const Color(0xFF29B6F6).withValues(alpha: 0.90),
                const Color(0xFFE1F5FE).withValues(alpha: 0.96),
              ]
            : [
                const Color(0xFF4FC3F7).withValues(alpha: 0.72),
                const Color(0xFF81D4FA).withValues(alpha: 0.88),
                const Color(0xFFE1F5FE).withValues(alpha: 0.96),
              ],
        const [0.0, 0.72, 1.0],
      )
      ..strokeWidth = math.max(1.0, 1.35 * s);
    canvas.drawPath(crestPath, strokePaint);
    strokePaint.shader = null;

    // Short frothy wake surface ripples drifting behind the duck's tail
    if (fillW > 12.0 * s) {
      const rippleCount = 4;
      final maxWakeDist = math.min(fillW - 4.0, 56.0 * s);
      for (var i = 0; i < rippleCount; i++) {
        final basePhase = i / rippleCount;
        final drift = playing ? ((animTimeSec * 0.68 + basePhase) % 1.0) : basePhase;
        final dist = 8.5 * s + drift * math.max(6.0, maxWakeDist - 8.5 * s);
        final rx = clampedFillX - dist;
        if (rx < trackLeft + 3.0 * s) continue;
        final segLen = (4.8 - drift * 2.2) * s;
        final fade = _duckSmoothstep(0.0, 0.14, drift) * (1.0 - drift);
        final alpha = (fade * (playing ? 0.78 : 0.42)).clamp(0.0, 0.85);
        if (alpha <= 0.02) continue;

        final x0 = math.max(trackLeft + 1.0, rx - segLen);
        final y0 = waveYAt(x0) - 0.35 * s;
        final xm = (x0 + rx) * 0.5;
        final ym = waveYAt(xm) - 0.75 * s;
        final y1 = waveYAt(rx) - 0.35 * s;
        final rPath = Path()
          ..moveTo(x0, y0)
          ..quadraticBezierTo(xm, ym, rx, y1);
        strokePaint
          ..color = (isLight ? const Color(0xFFFFFFFF) : const Color(0xFFE1F5FE))
              .withValues(alpha: alpha)
          ..strokeWidth = math.max(0.8, (1.15 - drift * 0.35) * s);
        canvas.drawPath(rPath, strokePaint);
      }
    }
  }

  // -------------------------------------------------------------------------
  // 3. Side-view yellow rubber duck swimming & gently bobbing at the waterline
  // -------------------------------------------------------------------------
  final duckWaterY = waveYAt(clampedFillX);
  final pitchAngle = duckSwimPitchAngle(
    animTimeSec: animTimeSec,
    playing: playing,
    bass: curBass,
    energy: curEnergy,
  );

  canvas.save();
  // Clip cleanly at waterBottom so the submerged belly never bleeds below water
  canvas.clipRect(Rect.fromLTRB(
    trackLeft - 24.0,
    -48.0,
    trackRight + 24.0,
    waterBottom,
  ));
  canvas.translate(clampedFillX, duckWaterY);
  canvas.rotate(pitchAngle);
  canvas.scale(s, s);

  // Sculpted side-profile body + upturned tail + plump chest (bottom ~20% below y=0)
  final bodyPath = Path()
    ..moveTo(3.2, -9.2)
    ..cubicTo(7.6, -8.8, 9.5, -4.5, 8.2, -0.3)
    ..cubicTo(6.6, 2.3, -5.8, 2.5, -8.4, -0.3)
    ..cubicTo(-10.3, -2.1, -11.5, -5.8, -11.2, -7.8)
    ..quadraticBezierTo(-9.1, -7.9, -7.3, -6.4)
    ..cubicTo(-4.7, -5.3, -1.1, -5.8, 0.1, -8.7)
    ..close();
  final headRect = Rect.fromCenter(
    center: const Offset(3.5, -11.4),
    width: 9.4,
    height: 8.8,
  );

  // Exterior-only continuous silhouette contour (drawn before fill so zero line
  // crosses the neck join; keeps yellow duck crisp on Flow Paper & Matrix)
  strokePaint
    ..color = const Color(0xFFD98200).withValues(alpha: isLight ? 0.48 : 0.26)
    ..strokeWidth = 1.35;
  canvas.drawPath(bodyPath, strokePaint);
  canvas.drawOval(headRect, strokePaint);

  // Main rubber-duck vertical warm yellow gradient
  shaderPaint.shader = ui.Gradient.linear(
    const Offset(0, -16.0),
    const Offset(0, 2.2),
    const [
      Color(0xFFFFF176),
      Color(0xFFFFD54F),
      Color(0xFFFFC107),
      Color(0xFFF9A825),
    ],
    const [0.0, 0.34, 0.72, 1.0],
  );
  canvas.drawPath(bodyPath, shaderPaint);
  canvas.drawOval(headRect, shaderPaint);
  shaderPaint.shader = null;

  // Warm golden underside contour for soft 3D rubber-duck volume
  final bellyShade = Path()
    ..moveTo(-8.0, -0.8)
    ..cubicTo(-5.4, 1.6, 5.8, 1.7, 7.9, -0.7)
    ..cubicTo(5.6, 0.4, -5.0, 0.3, -8.0, -0.8)
    ..close();
  solidPaint.color = const Color(0xFFF9A825).withValues(alpha: 0.52);
  canvas.drawPath(bellyShade, solidPaint);

  // Soft glossy specular highlights (top of head & plump chest)
  canvas.save();
  canvas.translate(2.2, -14.0);
  canvas.rotate(-0.22);
  solidPaint.color = Colors.white.withValues(alpha: 0.58);
  canvas.drawOval(
    Rect.fromCenter(center: Offset.zero, width: 3.8, height: 1.7),
    solidPaint,
  );
  canvas.restore();

  solidPaint.color = Colors.white.withValues(alpha: 0.30);
  canvas.drawOval(
    Rect.fromCenter(center: const Offset(6.2, -5.4), width: 1.7, height: 2.9),
    solidPaint,
  );

  // Sculpted side wing arc with gentle music-reactive flutter
  canvas.save();
  canvas.translate(-1.5, -4.1);
  final wingAngle = playing
      ? (-0.06 + math.sin(animTimeSec * 5.4) * 0.08 - curEnergy * 0.10)
      : -0.05;
  canvas.rotate(wingAngle);
  final wingPath = Path()
    ..moveTo(3.8, -0.7)
    ..cubicTo(1.7, -2.5, -2.8, -2.3, -4.7, -0.2)
    ..cubicTo(-3.1, 2.2, 1.8, 2.1, 3.8, -0.7)
    ..close();
  shaderPaint.shader = ui.Gradient.linear(
    const Offset(0, -2.4),
    const Offset(0, 2.0),
    const [Color(0xFFFFCA28), Color(0xFFF9A825)],
  );
  canvas.drawPath(wingPath, shaderPaint);
  shaderPaint.shader = null;

  // Crisp wing arc crease (lower edge + delicate upper rim highlight)
  final wingArc = Path()
    ..moveTo(-4.4, -0.1)
    ..cubicTo(-2.8, 2.0, 1.7, 1.9, 3.6, -0.7);
  strokePaint
    ..color = const Color(0xFFD98200).withValues(alpha: 0.62)
    ..strokeWidth = 0.78;
  canvas.drawPath(wingArc, strokePaint);

  final wingTopHighlight = Path()
    ..moveTo(-3.4, -1.1)
    ..quadraticBezierTo(-0.3, -2.2, 2.8, -1.0);
  strokePaint
    ..color = const Color(0xFFFFF59D).withValues(alpha: 0.68)
    ..strokeWidth = 0.68;
  canvas.drawPath(wingTopHighlight, strokePaint);
  canvas.restore();

  // Bright orange side-profile duck beak (#FF7043)
  final beakPath = Path()
    ..moveTo(7.4, -12.3)
    ..cubicTo(9.8, -12.5, 12.8, -12.1, 12.6, -10.8)
    ..cubicTo(12.2, -9.8, 9.5, -9.8, 7.2, -10.3)
    ..close();
  shaderPaint.shader = ui.Gradient.linear(
    const Offset(7.4, -12.5),
    const Offset(12.2, -9.8),
    const [Color(0xFFFF8A65), Color(0xFFFF7043), Color(0xFFF4511E)],
    const [0.0, 0.55, 1.0],
  );
  canvas.drawPath(beakPath, shaderPaint);
  shaderPaint.shader = null;

  // Delicate bill smile line + upper glint
  strokePaint
    ..color = const Color(0xFFBF360C).withValues(alpha: 0.45)
    ..strokeWidth = 0.62;
  canvas.drawLine(
    const Offset(7.8, -10.85),
    const Offset(11.6, -10.95),
    strokePaint,
  );
  solidPaint.color = Colors.white.withValues(alpha: 0.42);
  canvas.drawOval(
    Rect.fromCenter(center: const Offset(10.0, -11.75), width: 1.7, height: 0.75),
    solidPaint,
  );

  // Subtle rosy cheek blush
  solidPaint.color = const Color(0xFFFF7043).withValues(alpha: 0.28);
  canvas.drawOval(
    Rect.fromCenter(center: const Offset(5.1, -10.2), width: 2.2, height: 1.25),
    solidPaint,
  );

  // Crisp dark glossy eye + white catchlight
  solidPaint.color = const Color(0xFF16171C);
  canvas.drawCircle(const Offset(5.3, -12.15), 1.35, solidPaint);
  solidPaint.color = Colors.white;
  canvas.drawCircle(const Offset(5.75, -12.6), 0.48, solidPaint);
  solidPaint.color = Colors.white.withValues(alpha: 0.65);
  canvas.drawCircle(const Offset(4.9, -11.75), 0.22, solidPaint);

  canvas.restore(); // end duck sprite

  // -------------------------------------------------------------------------
  // 4. Foreground water lap + white foam collar overlapping duck's lower ~20%
  // -------------------------------------------------------------------------
  final lapStart = math.max(trackLeft, clampedFillX - 11.5 * s);
  final lapEnd = math.min(trackRight, clampedFillX + 10.5 * s);
  if (lapEnd > lapStart + 2.0) {
    final lapPts = <Offset>[];
    final lapStep = math.max(1.5, 2.0 * s);
    for (var x = lapStart; x < lapEnd; x += lapStep) {
      lapPts.add(Offset(x, waveYAt(x)));
    }
    lapPts.add(Offset(lapEnd, waveYAt(lapEnd)));

    final lapCrest = Path()..moveTo(lapPts.first.dx, lapPts.first.dy);
    for (var i = 1; i < lapPts.length; i++) {
      lapCrest.lineTo(lapPts[i].dx, lapPts[i].dy);
    }

    // Translucent ocean-blue water lap submerging the duck's lower belly with
    // soft horizontal feathering (zero vertical seam at left/right boundaries)
    final lapBowJoinX =
        math.max(lapStart + 2.0 * s, math.min(lapEnd - 1.5 * s, clampedFillX + 2.5 * s));
    final lapFill = Path.from(lapCrest)
      ..lineTo(lapEnd, calmBottom)
      ..cubicTo(
        math.min(lapEnd, clampedFillX + 7.6 * s),
        calmBottom,
        math.min(lapEnd, clampedFillX + 5.6 * s),
        waterBottom,
        lapBowJoinX,
        waterBottom,
      )
      ..lineTo(lapStart, waterBottom)
      ..close();
    shaderPaint.shader = ui.Gradient.linear(
      Offset(lapStart, barY),
      Offset(lapEnd, barY),
      [
        const Color(0xFF0288D1).withValues(alpha: 0.0),
        const Color(0xFF29B6F6).withValues(alpha: isLight ? 0.68 : 0.72),
        const Color(0xFF0288D1).withValues(alpha: isLight ? 0.78 : 0.76),
        const Color(0xFF29B6F6).withValues(alpha: isLight ? 0.56 : 0.58),
        const Color(0xFF29B6F6).withValues(alpha: 0.0),
      ],
      const [0.0, 0.22, 0.52, 0.80, 1.0],
    );
    canvas.drawPath(lapFill, shaderPaint);
    shaderPaint.shader = null;

    // Crisp white waterline foam collar right where the duck parts the water
    final foamStart = math.max(trackLeft, clampedFillX - 9.4 * s);
    final foamEnd = math.min(trackRight, clampedFillX + 8.8 * s);
    if (foamEnd > foamStart + 2.0) {
      final foamPath = Path();
      var first = true;
      for (var x = foamStart; x <= foamEnd; x += math.max(1.5, 2.0 * s)) {
        final y = waveYAt(x) + 0.15 * s;
        if (first) {
          foamPath.moveTo(x, y);
          first = false;
        } else {
          foamPath.lineTo(x, y);
        }
      }
      foamPath.lineTo(foamEnd, waveYAt(foamEnd) + 0.15 * s);
      strokePaint
        ..shader = ui.Gradient.linear(
          Offset(foamStart, barY),
          Offset(foamEnd, barY),
          [
            const Color(0xFFE1F5FE).withValues(alpha: 0.0),
            Colors.white.withValues(alpha: isLight ? 0.96 : 0.90),
            Colors.white.withValues(alpha: isLight ? 1.0 : 0.96),
            const Color(0xFFE1F5FE).withValues(alpha: 0.0),
          ],
          const [0.0, 0.22, 0.78, 1.0],
        )
        ..strokeWidth = math.max(1.1, 1.6 * s);
      canvas.drawPath(foamPath, strokePaint);
      strokePaint.shader = null;
    }
  }

  // -------------------------------------------------------------------------
  // 5. Trailing glossy floating bubbles behind the duck's tail + bow sparkle
  // -------------------------------------------------------------------------
  if (fillW > 10.0 * s) {
    const bubbleCount = 9;
    final maxBubbleSpan = math.min(fillW - 3.0, 94.0 * s);
    for (var i = 0; i < bubbleCount; i++) {
      final seed = (i * 0.6180339887) % 1.0;
      final speed = 0.25 + (i % 3) * 0.085;
      final life = playing ? ((seed + animTimeSec * speed) % 1.0) : seed;
      final bx = clampedFillX - 7.5 * s - life * maxBubbleSpan;
      if (bx < trackLeft + 2.0) continue;

      final wy = waveYAt(bx);
      final isUpper = (i % 3) != 1;
      final lift = isUpper
          ? -(0.9 + math.sin(life * math.pi) * (playing ? 3.8 : 1.5) + (i % 2) * 0.7) * s
          : (0.7 + (i % 3) * 0.55) * s;
      final by = (wy + lift).clamp(2.5, waterBottom - 0.6);

      final fade = _duckSmoothstep(0.0, 0.13, life) * (1.0 - life);
      final baseR = (0.9 + (i % 3) * 0.52) * s * (0.68 + 0.32 * math.sin(life * math.pi));
      final alpha = (fade * (playing ? 0.90 : 0.45)).clamp(0.0, 0.92);
      if (alpha <= 0.03 || baseR < 0.42) continue;

      // Translucent cyan bubble interior
      solidPaint.color = (isLight
              ? const Color(0xFF29B6F6)
              : const Color(0xFF81D4FA))
          .withValues(alpha: alpha * (isLight ? 0.36 : 0.38));
      canvas.drawCircle(Offset(bx, by), baseR, solidPaint);

      // Crisp bubble rim
      strokePaint
        ..color = (isLight
                ? const Color(0xFF0288D1)
                : const Color(0xFFE1F5FE))
            .withValues(alpha: alpha * (isLight ? 0.66 : 0.80))
        ..strokeWidth = math.max(0.55, 0.72 * s);
      canvas.drawCircle(Offset(bx, by), baseR, strokePaint);

      // Tiny glossy catchlight dot on upper-left of bubble
      if (baseR >= 1.10 * s) {
        solidPaint.color = Colors.white.withValues(alpha: alpha * 0.92);
        canvas.drawCircle(
          Offset(bx - baseR * 0.32, by - baseR * 0.32),
          math.max(0.32, baseR * 0.26),
          solidPaint,
        );
      }
    }
  }

  // Tiny bow spray droplets just ahead of the duck's chest while swimming
  if (playing && clampedFillX + 11.5 * s < trackRight) {
    for (var i = 0; i < 2; i++) {
      final cyc = (animTimeSec * 1.45 + i * 0.5) % 1.0;
      final dx = clampedFillX + (8.2 + cyc * 4.2 + i * 1.3) * s;
      final dy = waveYAt(dx) - math.sin(cyc * math.pi) * (2.6 + curBass * 1.4) * s;
      final a = (math.sin(cyc * math.pi) * 0.78).clamp(0.0, 0.82);
      if (a <= 0.04) continue;
      solidPaint.color = (isLight
              ? const Color(0xFF29B6F6)
              : const Color(0xFFE1F5FE))
          .withValues(alpha: a);
      canvas.drawCircle(Offset(dx, dy), (0.75 + (1.0 - cyc) * 0.45) * s, solidPaint);
    }
  }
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
    this.showEdgePills = true,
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
  final bool showEdgePills;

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
          if (showEdgePills)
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
          if (showEdgePills)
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
