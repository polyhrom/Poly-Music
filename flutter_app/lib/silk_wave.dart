// Shared reactive borderless «Шёлковый свет» silk wave engine & cross-pane
// desktop bridge for Poly Music (Home «Моя волна», Search Spotlights, Artist /
// Album / Playlist / Collection / Profile heroes, and Player Bar).
//
// Design principles:
// - Zero hard borders: feathered radial ambient glow and 3-layer silk audio
//   strands fade completely to alpha=0 strictly before widget edges.
// - Reactive to ANY playing track (`audio.player.playing`): waves smoothly swell
//   and glide while music plays (with extra boost for featured/active items) and
//   smoothly settle to a complete 0% GPU halt when paused or stopped.
// - Driven solely by `AmbientPulse` via a repaint `ValueNotifier<double>` inside
//   a `RepaintBoundary` so zero widget rebuilds happen per frame.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;

import 'ambient_pulse.dart' show AmbientPulse;
import 'anim_settings.dart' show AnimationQuality, animQuality, isReducedMotion;
import 'app_gradient.dart' show AppGradient, appGradient;
import 'audio.dart' show PolyAudioHandler;
import 'desktop/desktop_motion.dart' show DesktopSmoothScrollWrapper;
import 'desktop/desktop_theme_tokens.dart' show DesktopTokens;
import 'main.dart' show audio;

PolyAudioHandler? _safeWaveAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Geometry & opacity snapshot reported by `DesktopHomeView`'s «Моя волна» stage
/// so `DesktopShell` can paint one continuous, unbroken silk wave across the
/// Left Sidebar, Center Main Pane, and Right Queue Panel with zero seams.
class DesktopWaveBridgeMetrics {
  const DesktopWaveBridgeMetrics({
    required this.top,
    required this.height,
    required this.centerLeft,
    required this.centerRight,
    required this.visibilityAlpha,
    required this.boosted,
  });

  final double top;
  final double height;
  final double centerLeft;
  final double centerRight;
  final double visibilityAlpha;
  final bool boosted;

  bool closelyEquals(DesktopWaveBridgeMetrics other) =>
      (top - other.top).abs() < 0.75 &&
      (height - other.height).abs() < 0.75 &&
      (centerLeft - other.centerLeft).abs() < 0.75 &&
      (centerRight - other.centerRight).abs() < 0.75 &&
      (visibilityAlpha - other.visibilityAlpha).abs() < 0.015 &&
      boosted == other.boosted;
}

/// Coordinates the full-window cross-pane silk wave between `DesktopShell` and
/// `DesktopHomeView`.
class DesktopWaveBridge {
  DesktopWaveBridge._();

  static final ValueNotifier<DesktopWaveBridgeMetrics?> metrics =
      ValueNotifier<DesktopWaveBridgeMetrics?>(null);

  static GlobalKey? shellPanesKey;
  static int _gen = 0;

  static bool get isHosted => shellPanesKey?.currentContext != null;

  static void publish(DesktopWaveBridgeMetrics? next) {
    _gen++;
    final prev = metrics.value;
    if (prev == null && next == null) return;
    if (prev != null && next != null && prev.closelyEquals(next)) return;
    metrics.value = next;
  }

  /// Clears metrics safely: defers notification when called during
  /// build/layout/unmount (`persistentCallbacks`) so ancestor
  /// `ValueListenableBuilder`s are never marked dirty mid-frame.
  static void clear() {
    if (metrics.value == null) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      final token = ++_gen;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_gen == token && metrics.value != null) {
          metrics.value = null;
        }
      });
      return;
    }
    _gen++;
    metrics.value = null;
  }
}

/// Computes a refined, luminous complementary satin palette for the Home
/// «Моя волна» wave so it stays vibrant and legible even over bright frosted
/// vivid gradients without clashing with foreground UI buttons.
({Color primary, Color secondary, Color deepGlow}) calmHomeWavePalette(
  ColorScheme cs, {
  bool vivid = false,
}) {
  final hsl = HSLColor.fromColor(cs.primary.withValues(alpha: 1.0));
  final shiftedHue = (hsl.hue + 18.0) % 360.0;
  final secondaryHue = (shiftedHue + 34.0) % 360.0;
  final softSat = (hsl.saturation * (vivid ? 0.80 : 0.68)).clamp(0.30, 0.76);
  return (
    primary: HSLColor.fromAHSL(
      1.0,
      shiftedHue,
      softSat,
      vivid ? 0.84 : 0.78,
    ).toColor(),
    secondary: HSLColor.fromAHSL(
      1.0,
      secondaryHue,
      (softSat * 0.88).clamp(0.24, 0.68),
      vivid ? 0.87 : 0.81,
    ).toColor(),
    deepGlow: HSLColor.fromAHSL(
      1.0,
      shiftedHue,
      (softSat * 0.72).clamp(0.18, 0.48),
      0.30,
    ).toColor(),
  );
}

/// Reusable borderless reactive 3-layer silk wave + optional feathered ambient glow.
class PolySilkWave extends StatefulWidget {
  const PolySilkWave({
    super.key,
    this.showGlow = true,
    this.showStrands = true,
    this.boosted = false,
    this.hovered = false,
    this.intensity = 1.0,
    this.amplitudeScale = 1.0,
    this.verticalCenter = 0.50,
    this.layerSpread = 0.13,
    this.accentOverride,
    this.secondaryOverride,
    this.deepGlowOverride,
    this.isPlayingOverride,
    this.visibleListenable,
    this.pauseOnDesktopScroll = false,
    this.crossPaneCenterLeft,
    this.crossPaneCenterRight,
  });

  final bool showGlow;
  final bool showStrands;
  final bool boosted;
  final bool hovered;
  final double intensity;
  final double amplitudeScale;
  final double verticalCenter;
  final double layerSpread;
  final Color? accentOverride;
  final Color? secondaryOverride;
  final Color? deepGlowOverride;
  final bool? isPlayingOverride;
  final ValueListenable<bool>? visibleListenable;
  final bool pauseOnDesktopScroll;
  final double? crossPaneCenterLeft;
  final double? crossPaneCenterRight;

  @override
  State<PolySilkWave> createState() => _PolySilkWaveState();
}

class _PolySilkWaveState extends State<PolySilkWave> {
  final ValueNotifier<double> _phase = ValueNotifier<double>(0.72);
  double _energy = 0.0;
  bool _audioPlaying = false;
  bool _pulseSubscribed = false;
  bool _pulseHighRate = false;
  StreamSubscription<bool>? _playSub;

  bool get _anyPlaying => widget.isPlayingOverride ?? _audioPlaying;

  double get _targetEnergy {
    if (!_anyPlaying) return 0.0;
    return widget.boosted ? 1.0 : 0.82;
  }

  @override
  void initState() {
    super.initState();
    _syncAudio();
    _energy = _targetEnergy;
    _hookAudio();
    animQuality.addListener(_onExternalChange);
    widget.visibleListenable?.addListener(_onExternalChange);
    if (widget.pauseOnDesktopScroll) {
      DesktopSmoothScrollWrapper.scrollingListenable
          .addListener(_onExternalChange);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant PolySilkWave oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visibleListenable != widget.visibleListenable) {
      oldWidget.visibleListenable?.removeListener(_onExternalChange);
      widget.visibleListenable?.addListener(_onExternalChange);
    }
    if (oldWidget.pauseOnDesktopScroll != widget.pauseOnDesktopScroll) {
      if (oldWidget.pauseOnDesktopScroll) {
        DesktopSmoothScrollWrapper.scrollingListenable
            .removeListener(_onExternalChange);
      }
      if (widget.pauseOnDesktopScroll) {
        DesktopSmoothScrollWrapper.scrollingListenable
            .addListener(_onExternalChange);
      }
    }
    if (oldWidget.isPlayingOverride != widget.isPlayingOverride ||
        oldWidget.boosted != widget.boosted ||
        oldWidget.showStrands != widget.showStrands) {
      _syncPulse();
    }
  }

  @override
  void deactivate() {
    _unsubscribePulse();
    super.deactivate();
  }

  @override
  void dispose() {
    _unsubscribePulse();
    animQuality.removeListener(_onExternalChange);
    widget.visibleListenable?.removeListener(_onExternalChange);
    if (widget.pauseOnDesktopScroll) {
      DesktopSmoothScrollWrapper.scrollingListenable
          .removeListener(_onExternalChange);
    }
    _playSub?.cancel();
    _phase.dispose();
    super.dispose();
  }

  void _syncAudio() {
    final h = _safeWaveAudio();
    _audioPlaying = h?.player.playing ?? false;
  }

  void _hookAudio() {
    final h = _safeWaveAudio();
    if (h == null) return;
    _playSub = h.player.playingStream.distinct().listen((playing) {
      if (!mounted) return;
      if (_audioPlaying != playing) {
        _audioPlaying = playing;
        _syncPulse();
      }
    });
  }

  void _onExternalChange() {
    if (mounted) _syncPulse();
  }

  bool _canTick() {
    if (!mounted || AmbientPulse.isWidgetTest) return false;
    if (animQuality.value == AnimationQuality.off) return false;
    if (MediaQuery.disableAnimationsOf(context)) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    if (widget.visibleListenable != null && !widget.visibleListenable!.value) {
      return false;
    }
    if (widget.pauseOnDesktopScroll && DesktopSmoothScrollWrapper.isScrolling) {
      return false;
    }
    return true;
  }

  void _syncPulse() {
    final target = _targetEnergy;
    final settling = (_energy - target).abs() > 0.008;
    final shouldTick = _canTick() && (_anyPlaying || settling);

    if (!shouldTick) {
      _unsubscribePulse();
      final pausedForScrollOrOffscreen =
          (widget.visibleListenable != null && !widget.visibleListenable!.value) ||
              (widget.pauseOnDesktopScroll &&
                  DesktopSmoothScrollWrapper.isScrolling);
      if (!pausedForScrollOrOffscreen && (_energy - target).abs() > 1e-4) {
        _energy = target;
        _phase.value += 1e-6;
      }
      return;
    }

    final highRate = widget.boosted || settling || !isReducedMotion;
    if (_pulseSubscribed && _pulseHighRate == highRate) return;
    AmbientPulse.instance.subscribe(_onPulse, highRate: highRate);
    _pulseSubscribed = true;
    _pulseHighRate = highRate;
  }

  void _unsubscribePulse() {
    if (!_pulseSubscribed) return;
    AmbientPulse.instance.unsubscribe(_onPulse);
    _pulseSubscribed = false;
  }

  void _onPulse() {
    if (!mounted) {
      _unsubscribePulse();
      return;
    }
    final dt = AmbientPulse.instance.lastDtSec;
    final target = _targetEnergy;
    if ((_energy - target).abs() > 0.004) {
      final step = (dt * 4.4).clamp(0.0, 1.0);
      _energy += (target - _energy) * step;
    } else {
      _energy = target;
    }

    if (!_anyPlaying && _energy <= 0.006) {
      _energy = 0.0;
      _phase.value += 1e-6;
      _unsubscribePulse();
      return;
    }

    final speed = (0.38 + 1.15 * _energy) * (widget.boosted ? 1.08 : 1.0);
    _phase.value += dt * speed;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final animated = _canTick();

    final primary = widget.accentOverride ?? cs.primary;
    final secondary =
        widget.secondaryOverride ??
        (Color.lerp(primary, cs.tertiary, 0.55) ?? cs.tertiary);
    final deepGlow = widget.deepGlowOverride ?? cs.primaryContainer;

    return RepaintBoundary(
      child: CustomPaint(
        painter: PolySilkWavePainter(
          phase: _phase,
          energyOf: () => _energy,
          primary: primary,
          secondary: secondary,
          deepGlow: deepGlow,
          isDark: isDark,
          showGlow: widget.showGlow,
          showStrands: widget.showStrands,
          hovered: widget.hovered,
          animated: animated,
          intensity: widget.intensity,
          amplitudeScale: widget.amplitudeScale,
          verticalCenter: widget.verticalCenter,
          layerSpread: widget.layerSpread,
          crossPaneCenterLeft: widget.crossPaneCenterLeft,
          crossPaneCenterRight: widget.crossPaneCenterRight,
        ),
      ),
    );
  }
}

/// Paints the signature Poly Music borderless feathered radial glow + 3-layer
/// silk wave strands, optionally spanning continuously across desktop side panes.
class PolySilkWavePainter extends CustomPainter {
  PolySilkWavePainter({
    required this.phase,
    required this.energyOf,
    required this.primary,
    required this.secondary,
    required this.deepGlow,
    required this.isDark,
    this.showGlow = true,
    this.showStrands = true,
    this.hovered = false,
    this.animated = true,
    this.intensity = 1.0,
    this.amplitudeScale = 1.0,
    this.verticalCenter = 0.50,
    this.layerSpread = 0.13,
    this.crossPaneCenterLeft,
    this.crossPaneCenterRight,
  }) : super(repaint: phase);

  final ValueNotifier<double> phase;
  final double Function() energyOf;
  final Color primary;
  final Color secondary;
  final Color deepGlow;
  final bool isDark;
  final bool showGlow;
  final bool showStrands;
  final bool hovered;
  final bool animated;
  final double intensity;
  final double amplitudeScale;
  final double verticalCenter;
  final double layerSpread;
  final double? crossPaneCenterLeft;
  final double? crossPaneCenterRight;

  void _paintRadialLobe(
    Canvas canvas, {
    required Offset center,
    required double rx,
    required double ry,
    required Color color,
    required double peakAlpha,
  }) {
    if (rx <= 1 || ry <= 1 || peakAlpha <= 0.001) return;
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(rx, ry);
    final paint = Paint()
      ..shader = RadialGradient(
        colors: [
          color.withValues(alpha: peakAlpha),
          color.withValues(alpha: peakAlpha * 0.52),
          color.withValues(alpha: peakAlpha * 0.14),
          color.withValues(alpha: 0.0),
        ],
        stops: const [0.0, 0.45, 0.78, 1.0],
      ).createShader(const Rect.fromLTRB(-1, -1, 1, 1));
    canvas.drawCircle(Offset.zero, 1.0, paint);
    canvas.restore();
  }

  Shader _buildStrandShader(
    Rect rect,
    double w,
    double alpha, {
    required bool isVeil,
    Color? startColor,
    Color? endColor,
  }) {
    final pCol = startColor ?? primary;
    final sCol = endColor ?? secondary;
    final cL = crossPaneCenterLeft;
    final cR = crossPaneCenterRight;
    if (cL != null && cR != null && w > 120 && cR > cL + 40) {
      // Cross-pane gradient: luminous across the center «Моя волна» stage while
      // fading to a whisper-subtle continuation on neighboring panes so left
      // sidebar & right queue text remains 100% readable.
      final fL = (cL / w).clamp(0.05, 0.45);
      final fR = (cR / w).clamp(0.55, 0.95);
      final sideA = alpha * (isVeil ? 0.08 : 0.16);
      final midL = (fL + (fR - fL) * 0.22).clamp(fL + 0.02, fR - 0.02);
      final midR = (fL + (fR - fL) * 0.78).clamp(midL + 0.01, fR - 0.01);
      final sideEdgeL = (fL * 0.48).clamp(0.02, fL - 0.01);
      final sideEdgeR = (1.0 - (1.0 - fR) * 0.48).clamp(fR + 0.01, 0.98);
      return LinearGradient(
        colors: [
          pCol.withValues(alpha: 0.0),
          pCol.withValues(alpha: sideA * 0.48),
          pCol.withValues(alpha: sideA),
          pCol.withValues(alpha: alpha),
          sCol.withValues(alpha: alpha * 0.94),
          sCol.withValues(alpha: sideA),
          sCol.withValues(alpha: sideA * 0.48),
          sCol.withValues(alpha: 0.0),
        ],
        stops: [0.0, sideEdgeL, fL, midL, midR, fR, sideEdgeR, 1.0],
      ).createShader(rect);
    }

    return LinearGradient(
      colors: [
        pCol.withValues(alpha: 0.0),
        pCol.withValues(alpha: alpha),
        sCol.withValues(alpha: alpha * 0.92),
        sCol.withValues(alpha: 0.0),
      ],
      stops: const [0.0, 0.20, 0.80, 1.0],
    ).createShader(rect);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w < 8 || h < 6 || intensity <= 0.01) return;

    final p = phase.value;
    final energy = energyOf().clamp(0.0, 1.0);
    final hoverBoost = hovered ? 1.14 : 1.0;
    final liveDrift = animated && energy > 0.01;
    final driftX = liveDrift ? math.sin(p * 0.34) * w * 0.014 * energy : 0.0;
    final driftY = liveDrift ? math.cos(p * 0.27) * h * 0.024 * energy : 0.0;
    final breath = liveDrift ? (0.90 + 0.10 * math.sin(p * 0.48)) : 1.0;

    // 1. Feathered dual-lobe ambient glow reaching alpha=0 strictly inside bounds.
    if (showGlow) {
      final glowBoost = (0.78 + 0.28 * energy) * breath * hoverBoost * intensity;
      final leftPeak = (isDark ? 0.50 : 0.22) * glowBoost;
      final rightPeak = (isDark ? 0.24 : 0.13) * glowBoost;
      _paintRadialLobe(
        canvas,
        center: Offset(w * 0.26 + driftX, h * 0.50 + driftY),
        rx: math.max(1.0, w * 0.26 - driftX.abs()),
        ry: math.max(1.0, h * 0.49 - driftY.abs()),
        color: deepGlow,
        peakAlpha: leftPeak.clamp(0.0, 0.72),
      );
      _paintRadialLobe(
        canvas,
        center: Offset(w * 0.78 - driftX, h * 0.50 - driftY),
        rx: math.max(1.0, w * 0.22 - driftX.abs()),
        ry: math.max(1.0, h * 0.47 - driftY.abs()),
        color: primary,
        peakAlpha: rightPeak.clamp(0.0, 0.42),
      );
    }

    if (!showStrands) return;

    // 2. 3-layer luminous silk wave strands.
    final ampEnv = (0.44 + 0.56 * energy) * amplitudeScale;
    final maxAmp = math.min(20.0 * amplitudeScale, h * 0.28);
    final step = (w / 84).clamp(3.0, 10.0);
    final rect = Rect.fromLTWH(0, 0, w, h);
    final freqScale = w > 900 ? 0.0078 : 0.0105;

    for (var l = 0; l < 3; l++) {
      final path = Path();
      final baseY = h * (verticalCenter + (l - 1) * layerSpread);
      final amp = math.min(maxAmp, (11.0 - l * 2.3) * ampEnv);
      final freq = freqScale + l * (freqScale * 0.36);
      final speed = p * (1.0 + l * 0.32) + l * 2.05;

      for (double x = 0; x <= w + step * 0.5; x += step) {
        final cx = x > w ? w : x;
        final u = cx / w;
        final env = math.sin(u * math.pi);
        final y = baseY +
            math.sin(cx * freq + speed) * amp * (0.35 + 0.65 * env) +
            math.cos(cx * freq * 1.65 - speed * 0.72) * (amp * 0.32 * env);
        if (x == 0) {
          path.moveTo(cx, y);
        } else {
          path.lineTo(cx, y);
        }
      }

      final baseAlpha = ((isDark ? 0.22 : 0.15) +
              (isDark ? 0.30 : 0.20) * energy -
              l * 0.06) *
          hoverBoost *
          intensity;
      final a = baseAlpha.clamp(0.03, 0.74);

      if (l == 0) {
        final veilAlpha = (((isDark ? 0.11 : 0.06) + 0.14 * energy) *
                hoverBoost *
                intensity)
            .clamp(0.024, 0.32);
        final veilPaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 12.0 * amplitudeScale.clamp(0.80, 1.35)
          ..strokeCap = StrokeCap.round
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7.5)
          ..shader = _buildStrandShader(rect, w, veilAlpha, isVeil: true);
        canvas.drawPath(path, veilPaint);
      }

      final coreStart = l == 0 && isDark
          ? (Color.lerp(primary, Colors.white, 0.34) ?? primary)
          : primary;
      final coreEnd = l == 0 && isDark
          ? (Color.lerp(secondary, Colors.white, 0.34) ?? secondary)
          : secondary;
      final strokePaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = (2.25 - l * 0.42) * amplitudeScale.clamp(0.85, 1.2)
        ..strokeCap = StrokeCap.round
        ..shader = _buildStrandShader(
          rect,
          w,
          a,
          isVeil: false,
          startColor: coreStart,
          endColor: coreEnd,
        );
      canvas.drawPath(path, strokePaint);
    }
  }

  @override
  bool shouldRepaint(covariant PolySilkWavePainter oldDelegate) =>
      oldDelegate.primary != primary ||
      oldDelegate.secondary != secondary ||
      oldDelegate.deepGlow != deepGlow ||
      oldDelegate.isDark != isDark ||
      oldDelegate.showGlow != showGlow ||
      oldDelegate.showStrands != showStrands ||
      oldDelegate.hovered != hovered ||
      oldDelegate.animated != animated ||
      oldDelegate.intensity != intensity ||
      oldDelegate.amplitudeScale != amplitudeScale ||
      oldDelegate.verticalCenter != verticalCenter ||
      oldDelegate.layerSpread != layerSpread ||
      oldDelegate.crossPaneCenterLeft != crossPaneCenterLeft ||
      oldDelegate.crossPaneCenterRight != crossPaneCenterRight;
}

/// Full-window cross-pane silk wave overlay hosted inside `DesktopShell`'s
/// 3-pane `Stack`. Stretches «Моя волна»'s 3-layer silk ribbons continuously
/// into the left sidebar and right queue panel with zero seams.
class DesktopCrossPaneSilkWaveOverlay extends StatelessWidget {
  const DesktopCrossPaneSilkWaveOverlay({
    super.key,
    required this.isHomeTab,
  });

  final bool isHomeTab;

  @override
  Widget build(BuildContext context) {
    if (!isHomeTab) return const SizedBox.shrink();
    return ValueListenableBuilder<AppGradient>(
      valueListenable: appGradient,
      builder: (context, grad, _) => ValueListenableBuilder<DesktopWaveBridgeMetrics?>(
        valueListenable: DesktopWaveBridge.metrics,
        builder: (context, m, _) {
          if (m == null || m.visibilityAlpha <= 0.01 || m.height <= 4) {
            return const SizedBox.shrink();
          }
          final glass = DesktopTokens.isGlass(grad);
          final vivid = DesktopTokens.isVividGlass(grad);
          final palette = calmHomeWavePalette(
            Theme.of(context).colorScheme,
            vivid: vivid,
          );
          final strength = vivid ? 1.30 : (glass ? 1.15 : 1.0);
          return ClipRect(
            clipper: const _BelowTopBarClipper(topInset: 58.0),
            child: Stack(
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: m.top,
                  height: m.height,
                  child: PolySilkWave(
                    showGlow: false,
                    showStrands: true,
                    boosted: m.boosted,
                    intensity: m.visibilityAlpha * strength,
                    amplitudeScale: 1.02,
                    verticalCenter: 0.50,
                    layerSpread: 0.12,
                    accentOverride: palette.primary,
                    secondaryOverride: palette.secondary,
                    deepGlowOverride: palette.deepGlow,
                    pauseOnDesktopScroll: true,
                    crossPaneCenterLeft: m.centerLeft,
                    crossPaneCenterRight: m.centerRight,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _BelowTopBarClipper extends CustomClipper<Rect> {
  const _BelowTopBarClipper({required this.topInset});

  final double topInset;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTRB(0, math.min(topInset, size.height), size.width, size.height);

  @override
  bool shouldReclip(covariant _BelowTopBarClipper oldClipper) =>
      oldClipper.topInset != topInset;
}
