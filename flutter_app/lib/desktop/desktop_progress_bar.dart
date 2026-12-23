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

    _paintCompanion(canvas, trackLeft, trackWidth, barY, fillX);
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
    double trackLeft,
    double trackWidth,
    double barY,
    double fillX,
  ) {
    // Permanent 3px thin rail: rgba(255, 255, 255, 0.13)
    const trackH = 3.0;
    const trackR = Radius.circular(1.5);
    final top = barY - trackH / 2.0;

    _solidPaint.color = Colors.white.withValues(alpha: 0.13);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(trackLeft, top, trackWidth, trackH),
        trackR,
      ),
      _solidPaint,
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

  void _paintDuckCompanion(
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

    // Sunny golden trail
    if (fillW > 0.5) {
      _shaderPaint.shader = ui.Gradient.linear(
        Offset(trackLeft, barY),
        Offset(fillX, barY),
        const [Color(0xFFFFB224), Color(0xFFFFD84D)],
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(trackLeft, top, fillW, trackH),
          const Radius.circular(1.5),
        ),
        _shaderPaint,
      );
    }

    final jumpY = playing ? (-curBass * 6.5) : 0.0;
    final pulse = playing ? (1.0 + curBass * 0.085) : 1.0;
    final tilt = playing ? math.sin(curTime * 6.8) * 0.07 * curEnergy : 0.0;

    // Ground shadow shrinks as duck bounces higher
    final shadowScale = (1.0 - curBass * 0.35).clamp(0.55, 1.0);
    _solidPaint.color = Colors.black.withValues(alpha: 0.34 * shadowScale);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(fillX, barY - 0.5),
        width: 18.0 * shadowScale,
        height: 3.4 * shadowScale,
      ),
      _solidPaint,
    );

    canvas.save();
    canvas.translate(fillX, barY - 1.5 + jumpY);
    canvas.rotate(tilt);
    canvas.scale(pulse, pulse);

    // Little orange webbed feet
    _solidPaint.color = const Color(0xFFFF7A18);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-4.5, -2.0, 4.5, 2.0),
        const Radius.circular(1.0),
      ),
      _solidPaint,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(1.0, -2.0, 4.5, 2.0),
        const Radius.circular(1.0),
      ),
      _solidPaint,
    );

    // Rounded rubber-duck body + tail
    _shaderPaint.shader = ui.Gradient.linear(
      const Offset(0, -18),
      const Offset(0, -1),
      const [Color(0xFFFFEA66), Color(0xFFFFC928)],
    );
    final tailPath = Path()
      ..moveTo(-6.5, -8.5)
      ..quadraticBezierTo(-12.5, -10.5, -11.5, -13.2)
      ..quadraticBezierTo(-8.0, -11.5, -5.2, -10.5)
      ..close();
    canvas.drawPath(tailPath, _shaderPaint);
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(-1.0, -6.4), width: 16.5, height: 10.6),
      _shaderPaint,
    );

    // Head
    canvas.drawCircle(const Offset(4.4, -14.0), 5.6, _shaderPaint);

    // Subtle specular sheen on head
    _solidPaint.color = Colors.white.withValues(alpha: 0.55);
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(2.8, -16.4), width: 4.0, height: 2.2),
      _solidPaint,
    );

    // Cute wing flapping gently with energy
    canvas.save();
    canvas.translate(-2.0, -6.5);
    canvas.rotate(playing ? -0.15 - curEnergy * 0.28 : -0.10);
    _solidPaint.color = const Color(0xFFF3B41B);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: 8.4, height: 4.8),
      _solidPaint,
    );
    canvas.restore();

    // Orange beak
    final beakPath = Path()
      ..moveTo(8.8, -14.4)
      ..quadraticBezierTo(13.8, -14.2, 13.4, -12.4)
      ..quadraticBezierTo(11.4, -11.4, 8.6, -12.2)
      ..close();
    _solidPaint.color = const Color(0xFFFF7A18);
    canvas.drawPath(beakPath, _solidPaint);

    // Dark glossy eye + sparkle
    _solidPaint.color = const Color(0xFF1A1A1E);
    canvas.drawCircle(const Offset(6.2, -14.8), 1.35, _solidPaint);
    _solidPaint.color = Colors.white;
    canvas.drawCircle(const Offset(6.6, -15.3), 0.45, _solidPaint);

    canvas.restore();
  }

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
