// Special Theme "Lava Graphite" — GPU GLSL Thermal Lava Wave & Smoked-Graphite
// Liquid Glass primitives for Poly Music (Desktop v6 + Mobile v4).
//
// Design principles:
// - Zero garish gloss: whisper-thin 0.85px optical hairlines, never thick white
//   Vista top bevels or washed-out panel smog.
// - Velvety deep pitch-obsidian darkness across lower 55% (`#060709`–`#0C0D10`).
// - Real GPU GLSL Fragment Shader (`shaders/lava_wave.frag`) with fine analog
//   film grain, driven by `AmbientPulse` ONLY while playing (0% GPU paused/tests)
//   and a matching high-craft `CustomPainter` fallback when running headless.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'ambient_pulse.dart' show AmbientPulse;
import 'anim_settings.dart'
    show animQuality, isAnimationsOff, isReducedMotion;
import 'audio.dart' show PolyAudioHandler;
import 'main.dart' show audio;
import 'silk_wave.dart' show DesktopWaveBridge, DesktopWaveBridgeMetrics;
import 'theme.dart'
    show activeLavaTintColor, harmonizedCompanionHue, themeAccent, themePreset;

/// Core palette constants for the `lava_glass` Special Theme (Desktop v6 / Mobile v4).
abstract final class LavaGlassPalette {
  static const Color obsidianVoid = Color(0xFF020304);
  static const Color obsidianBottom = Color(0xFF040507);
  static const Color smokedTop = Color(0xFF0C0E12);
  static const Color smokedMid = Color(0xFF080A0D);
  static const Color tileFill = Color(0xFF0C0E12);
  static const Color tileHover = Color(0xFF141820);
  static const Color iconWell = Color(0xFF06070A);
  static const Color dockSurface = Color(0xFF07080B);
  static const Color emberAmber = Color(0xFFFF7A38);
  static const Color emberBright = Color(0xFFFFB87A);
  static const Color iceTeal = Color(0xFF5CC8EE);
  static const Color satinWhite = Color(0xFFF8F9FC);
  static const Color satinInk = Color(0xFF07080A);

  /// Active primary Lava accent: user's custom tint when `Lava Graphite` is
  /// color-graded, or signature [emberAmber] when untinted.
  static Color accentPrimary([Color? tint]) =>
      tint ?? activeLavaTintColor() ?? emberAmber;

  /// Luminous highlight companion for progress gradients, glow dots, and thumbs.
  static Color accentBright([Color? tint]) {
    final active = tint ?? activeLavaTintColor();
    if (active == null) return emberBright;
    return Color.lerp(active, Colors.white, 0.36) ?? active;
  }

  /// Secondary companion accent: signature [iceTeal] when untinted, or a
  /// harmonized luminous shift of the user's custom tint when color-graded.
  static Color accentSecondary([Color? tint]) {
    final active = tint ?? activeLavaTintColor();
    if (active == null) return iceTeal;
    final hsl = HSLColor.fromColor(active);
    return HSLColor.fromAHSL(
      1.0,
      harmonizedCompanionHue(hsl.hue, 18.0),
      (hsl.saturation * 0.72).clamp(0.15, 0.85),
      (hsl.lightness + 0.14).clamp(0.45, 0.78),
    ).toColor();
  }
}

PolyAudioHandler? _safeLavaAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Global lazy loader & cache for `shaders/lava_wave.frag`.
class LavaWaveShaderCache {
  LavaWaveShaderCache._();

  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram?>? _loading;

  static ui.FragmentProgram? get program => _program;

  static Future<ui.FragmentProgram?> ensureLoaded() {
    if (_program != null) return Future.value(_program);
    if (AmbientPulse.isWidgetTest) return Future.value(null);
    return _loading ??= ui.FragmentProgram.fromAsset('shaders/lava_wave.frag')
        .then<ui.FragmentProgram?>((p) {
      _program = p;
      return p;
    }).catchError((_) => null);
  }
}

/// Visual mode for [LavaWaveShaderView].
enum LavaWaveMode {
  /// Full-window continuous cross-pane wave behind Desktop's 3 panes.
  desktopCrossPane,

  /// Full-bleed mobile Home «Моя волна» stage.
  mobileHero,

  /// Moody top thermal halo behind Mobile fullscreen Player artwork.
  mobilePlayerHalo,
}

/// GPU-accelerated grainy thermal lava-lamp wave canvas with graceful software
/// fallback for headless widget tests and 0% GPU draw when paused.
class LavaWaveShaderView extends StatefulWidget {
  const LavaWaveShaderView({
    super.key,
    this.mode = LavaWaveMode.desktopCrossPane,
    this.centerLeftFrac = 0.20,
    this.centerRightFrac = 0.76,
    this.grain = 0.052,
    this.isPlayingOverride,
    this.verticalOffset = 0.0,
  });

  final LavaWaveMode mode;
  final double centerLeftFrac;
  final double centerRightFrac;
  final double grain;
  final bool? isPlayingOverride;
  final double verticalOffset;

  @override
  State<LavaWaveShaderView> createState() => _LavaWaveShaderViewState();
}

class _LavaWaveShaderViewState extends State<LavaWaveShaderView> {
  final ValueNotifier<double> _time = ValueNotifier<double>(1.45);
  double _energy = 0.0;
  bool _audioPlaying = false;
  bool _pulseSubscribed = false;
  StreamSubscription<bool>? _playSub;
  ui.FragmentShader? _shader;
  bool _shaderAlive = true;

  bool get _anyPlaying => widget.isPlayingOverride ?? _audioPlaying;

  void _initShaderFromProgram(ui.FragmentProgram? p) {
    if (p == null || _shader != null) return;
    try {
      _shader = p.fragmentShader();
    } catch (_) {
      _shader = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _initShaderFromProgram(LavaWaveShaderCache.program);
    if (_shader == null) {
      LavaWaveShaderCache.ensureLoaded().then((p) {
        if (mounted && p != null) {
          setState(() => _initShaderFromProgram(p));
        }
      });
    }
    _syncAudio();
    _energy = _anyPlaying ? 1.0 : 0.0;
    _hookAudio();
    animQuality.addListener(_onExternalChange);
    themeAccent.addListener(_onTintChange);
    themePreset.addListener(_onTintChange);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant LavaWaveShaderView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isPlayingOverride != widget.isPlayingOverride) {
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
    _shaderAlive = false;
    _unsubscribePulse();
    animQuality.removeListener(_onExternalChange);
    themeAccent.removeListener(_onTintChange);
    themePreset.removeListener(_onTintChange);
    _playSub?.cancel();
    _time.dispose();
    final s = _shader;
    _shader = null;
    if (s != null) {
      // Defer native GPU shader disposal so any in-flight Skia/Impeller raster
      // frame or exiting route DisplayList finishes cleanly without use-after-free.
      Timer(const Duration(milliseconds: 600), () {
        try {
          s.dispose();
        } catch (_) {}
      });
    }
    super.dispose();
  }

  void _syncAudio() {
    final h = _safeLavaAudio();
    _audioPlaying = h?.player.playing ?? false;
  }

  void _hookAudio() {
    final h = _safeLavaAudio();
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

  void _onTintChange() {
    if (mounted) setState(() {});
  }

  bool _canTick() {
    if (!mounted || AmbientPulse.isWidgetTest) return false;
    if (isAnimationsOff || isReducedMotion) return false;
    if (MediaQuery.disableAnimationsOf(context)) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    return true;
  }

  void _syncPulse() {
    // Keep the lava plasma gently drifting even when paused/idle (as long as
    // animations are enabled and the window is visible — AmbientPulse pauses
    // automatically when minimized/hidden). Smoothly ease energy on play/pause.
    final shouldTick = _canTick();
    if (!shouldTick) {
      _unsubscribePulse();
      final target = _anyPlaying ? 1.0 : 0.0;
      if ((_energy - target).abs() > 1e-4) {
        _energy = target;
        _time.value += 1e-5;
      }
      return;
    }
    if (_pulseSubscribed) return;
    AmbientPulse.instance.subscribe(_onPulse, highRate: false);
    _pulseSubscribed = true;
  }

  void _unsubscribePulse() {
    if (!_pulseSubscribed) return;
    AmbientPulse.instance.unsubscribe(_onPulse);
    _pulseSubscribed = false;
  }

  void _onPulse() {
    if (!mounted || !_canTick()) {
      _unsubscribePulse();
      return;
    }
    final dt = AmbientPulse.instance.lastDtSec.clamp(0.0, 0.08);
    final target = _anyPlaying ? 1.0 : 0.0;
    // Gentle ~0.65s velocity & glow ramp so Play/Pause feels visibly alive yet silky.
    if ((_energy - target).abs() > 0.002) {
      _energy += (target - _energy) * (dt * 1.65).clamp(0.0, 1.0);
    } else {
      _energy = target;
    }
    // Phase integration: visibly livelier fluid motion on mobile hero/player,
    // velvety glide on desktop, with zero phase jump on Play/Pause.
    final isMobileMode = widget.mode != LavaWaveMode.desktopCrossPane;
    final speed = isMobileMode
        ? (0.64 + 0.78 * _energy)
        : (0.28 + 0.48 * _energy);
    _time.value += dt * speed;
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: IgnorePointer(
        child: CustomPaint(
          isComplex: true,
          painter: _LavaWavePainter(
            shader: _shader,
            isShaderAlive: () => _shaderAlive,
            timeListenable: _time,
            energyOf: () => _energy,
            mode: widget.mode,
            centerLeftFrac: widget.centerLeftFrac.clamp(0.0, 0.48),
            centerRightFrac: widget.centerRightFrac.clamp(0.52, 1.0),
            grain: widget.grain,
            verticalOffset: widget.verticalOffset,
            tintColor: activeLavaTintColor(),
          ),
        ),
      ),
    );
  }
}

class _LavaWavePainter extends CustomPainter {
  _LavaWavePainter({
    required this.shader,
    required this.isShaderAlive,
    required this.timeListenable,
    required this.energyOf,
    required this.mode,
    required this.centerLeftFrac,
    required this.centerRightFrac,
    required this.grain,
    required this.verticalOffset,
    this.tintColor,
  }) : super(repaint: timeListenable);

  final ui.FragmentShader? shader;
  final bool Function() isShaderAlive;
  final ValueNotifier<double> timeListenable;
  final double Function() energyOf;
  final LavaWaveMode mode;
  final double centerLeftFrac;
  final double centerRightFrac;
  final double grain;
  final double verticalOffset;
  final Color? tintColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final s = shader;
    if (s != null && isShaderAlive()) {
      try {
        s.setFloat(0, size.width);
        s.setFloat(1, size.height);
        s.setFloat(2, timeListenable.value);
        s.setFloat(3, energyOf().clamp(0.0, 1.0));
        s.setFloat(4, grain);
        s.setFloat(5, centerLeftFrac);
        s.setFloat(6, centerRightFrac);
        s.setFloat(
          7,
          switch (mode) {
            LavaWaveMode.desktopCrossPane => 0.0,
            LavaWaveMode.mobileHero => 1.0,
            LavaWaveMode.mobilePlayerHalo => 2.0,
          },
        );
        final tc = tintColor;
        if (tc != null) {
          s.setFloat(8, tc.r);
          s.setFloat(9, tc.g);
          s.setFloat(10, tc.b);
          s.setFloat(11, 1.0);
        } else {
          s.setFloat(8, 1.0);
          s.setFloat(9, 0.48);
          s.setFloat(10, 0.22);
          s.setFloat(11, 0.0);
        }
        canvas.save();
        if (verticalOffset.abs() > 0.5) {
          canvas.drawRect(
            Offset.zero & size,
            Paint()..color = LavaGlassPalette.obsidianVoid,
          );
          canvas.translate(0, verticalOffset);
        }
        canvas.drawRect(Offset.zero & size, Paint()..shader = s);
        canvas.restore();
        return;
      } catch (_) {
        // Fall through cleanly to software fallback if GPU context or shader
        // was torn down mid-frame.
      }
    }

    // High-craft software fallback for headless widget tests / shader warm-up.
    _paintSoftwareFallback(canvas, size);
  }

  void _paintSoftwareFallback(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = LavaGlassPalette.obsidianVoid);

    final w = size.width;
    final h = size.height;
    final t = timeListenable.value * 0.3;

    final tc = tintColor;
    final deepCol = tc != null
        ? Color.lerp(Colors.black, tc, 0.28)!
        : const Color(0xFF1D4073);
    final coolCol = tc != null
        ? Color.lerp(const Color(0xFF282B36), tc, 0.56)!
        : const Color(0xFF75C4DE);
    final warmCol = tc ?? const Color(0xFFF06420);
    final coreCol = tc != null
        ? Color.lerp(tc, const Color(0xFFFFF5F2), 0.76)!
        : const Color(0xFFFFEBD0);

    if (mode == LavaWaveMode.mobilePlayerHalo) {
      _drawSoftLobe(
        canvas,
        Offset(w * 0.42, h * 0.24),
        w * 0.44,
        h * 0.26,
        warmCol,
        0.52,
      );
      _drawSoftLobe(
        canvas,
        Offset(w * 0.76, h * 0.30),
        w * 0.38,
        h * 0.24,
        coolCol,
        0.44,
      );
      return;
    }

    final isDesktop = mode == LavaWaveMode.desktopCrossPane;
    final baseY = isDesktop ? h * 0.265 + verticalOffset : h * 0.46;
    final amp = isDesktop ? h * 0.075 : h * 0.14;
    final ribbonThick = isDesktop ? h * 0.10 : h * 0.19;

    Path buildRidgePath(double yShift) {
      final path = Path();
      const steps = 64;
      for (var i = 0; i <= steps; i++) {
        final u = i / steps;
        final x = u * w;
        final y = baseY +
            yShift -
            amp * 0.72 * math.cos((u - 0.22) * 5.6 + t) +
            amp * 0.92 * math.sin((u - 0.46) * 4.4 - t * 0.7);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      return path;
    }

    // 1. Deep sapphire / abyssal under-ribbon
    canvas.drawPath(
      buildRidgePath(ribbonThick * 0.95),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ribbonThick * 1.35
        ..strokeCap = StrokeCap.round
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, ribbonThick * 0.55)
        ..color = deepCol.withValues(alpha: 0.78),
    );
    // 2. Ice-teal / smoky tinted lower edge
    canvas.drawPath(
      buildRidgePath(ribbonThick * 0.45),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ribbonThick * 0.80
        ..strokeCap = StrokeCap.round
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, ribbonThick * 0.34)
        ..color = coolCol.withValues(alpha: 0.82),
    );
    // 3. Molten upper band
    canvas.drawPath(
      buildRidgePath(-ribbonThick * 0.42),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ribbonThick * 0.95
        ..strokeCap = StrokeCap.round
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, ribbonThick * 0.40)
        ..color = warmCol.withValues(alpha: 0.88),
    );
    // 4. Incandescent fold core
    canvas.drawPath(
      buildRidgePath(0.0),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ribbonThick * 0.30
        ..strokeCap = StrokeCap.round
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, ribbonThick * 0.16)
        ..color = coreCol.withValues(alpha: 0.86),
    );

    // 5. Deep pitch-obsidian lower dissolve ("а снизу больше темноты")
    if (isDesktop) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0.0, 0.34, 0.54, 1.0],
            colors: [
              LavaGlassPalette.obsidianVoid.withValues(alpha: 0.30),
              Colors.transparent,
              LavaGlassPalette.obsidianVoid.withValues(alpha: 0.94),
              LavaGlassPalette.obsidianVoid,
            ],
          ).createShader(rect),
      );
    } else {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0.0, 0.65, 1.0],
            colors: [
              Colors.transparent,
              LavaGlassPalette.obsidianVoid.withValues(alpha: 0.55),
              LavaGlassPalette.obsidianVoid,
            ],
          ).createShader(rect),
      );
    }
  }

  void _drawSoftLobe(
    Canvas canvas,
    Offset center,
    double rx,
    double ry,
    Color color,
    double alpha,
  ) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(rx, ry);
    canvas.drawCircle(
      Offset.zero,
      1.0,
      Paint()
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: alpha),
            color.withValues(alpha: alpha * 0.42),
            Colors.transparent,
          ],
          stops: const [0.0, 0.5, 1.0],
        ).createShader(const Rect.fromLTRB(-1, -1, 1, 1)),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _LavaWavePainter oldDelegate) =>
      oldDelegate.shader != shader ||
      oldDelegate.mode != mode ||
      (oldDelegate.centerLeftFrac - centerLeftFrac).abs() > 0.005 ||
      (oldDelegate.centerRightFrac - centerRightFrac).abs() > 0.005 ||
      oldDelegate.grain != grain ||
      (oldDelegate.verticalOffset - verticalOffset).abs() > 0.5 ||
      oldDelegate.tintColor != tintColor;
}

/// Full-window cross-pane GPU GLSL lava wave placed BEHIND DesktopShell's 3
/// frosted smoked-graphite panes so the wave flows unbroken across Left Sidebar,
/// Center Main Stage, and Right Queue Panel (Desktop v6 target).
class DesktopCrossPaneLavaBackdrop extends StatelessWidget {
  const DesktopCrossPaneLavaBackdrop({
    super.key,
    required this.isHomeTab,
  });

  final bool isHomeTab;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        return ValueListenableBuilder<DesktopWaveBridgeMetrics?>(
          valueListenable: DesktopWaveBridge.metrics,
          builder: (context, m, _) {
            final cL = (m != null && w > 120)
                ? (m.centerLeft / w).clamp(0.05, 0.44)
                : 0.18;
            final cR = (m != null && w > 120)
                ? (m.centerRight / w).clamp(0.56, 0.95)
                : 0.74;
            final alpha = isHomeTab
                ? (m != null ? m.visibilityAlpha.clamp(0.0, 1.0) : 1.0)
                : 0.36;
            // Gentle 0.38x upward parallax while scrolling so the plasma glides
            // smoothly out of view instead of snapping/teleporting downward.
            final yShift = (isHomeTab && m != null)
                ? ((m.top - 110.0) * 0.38).clamp(-150.0, 48.0)
                : 0.0;

            return Stack(
              fit: StackFit.expand,
              children: [
                const ColoredBox(color: LavaGlassPalette.obsidianVoid),
                // Keep LavaWaveShaderView stably mounted (maintainState: true)
                // so scrolling past the wave never tears down / recreates native
                // GPU FragmentShaders mid-frame, while TickerMode pauses ticking
                // cleanly at 0% GPU whenever scrolled out of view.
                Offstage(
                  offstage: alpha <= 0.01,
                  child: TickerMode(
                    enabled: alpha > 0.01,
                    child: Opacity(
                      opacity: alpha,
                      child: LavaWaveShaderView(
                        mode: LavaWaveMode.desktopCrossPane,
                        centerLeftFrac: cL,
                        centerRightFrac: cR,
                        grain: 0.056,
                        verticalOffset: yShift,
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

/// Smoked-graphite Liquid Glass pane with deep pitch-obsidian lower darkness
/// (`#060709`), whisper-thin `0.85px` glass border, and zero garish white gloss.
class LavaGlassPane extends StatelessWidget {
  const LavaGlassPane({
    super.key,
    required this.child,
    this.borderRadius = 24.0,
    this.isCenterStage = false,
    this.enableBlur = true,
    this.blurSigma = 22.0,
  });

  final Widget child;
  final double borderRadius;
  final bool isCenterStage;
  final bool enableBlur;
  final double blurSigma;

  @override
  Widget build(BuildContext context) {
    final br = BorderRadius.circular(borderRadius);
    final shouldBlur =
        enableBlur && !isReducedMotion && !isAnimationsOff && blurSigma > 0.1;

    // Upper zone is airy translucent smoked glass so the cross-pane GPU lava
    // wave refracts softly and cohesively; lower half melts into pitch obsidian.
    final Gradient surfaceGrad = isCenterStage
        ? LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0.0, 0.24, 0.46, 0.66, 1.0],
            colors: [
              LavaGlassPalette.smokedTop.withValues(alpha: 0.30),
              LavaGlassPalette.smokedMid.withValues(alpha: 0.12),
              LavaGlassPalette.obsidianBottom.withValues(alpha: 0.70),
              LavaGlassPalette.obsidianVoid.withValues(alpha: 0.92),
              LavaGlassPalette.obsidianVoid.withValues(alpha: 0.97),
            ],
          )
        : LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0.0, 0.28, 0.50, 0.70, 1.0],
            colors: [
              LavaGlassPalette.smokedTop
                  .withValues(alpha: shouldBlur ? 0.42 : 0.58),
              LavaGlassPalette.smokedMid
                  .withValues(alpha: shouldBlur ? 0.38 : 0.54),
              LavaGlassPalette.obsidianBottom
                  .withValues(alpha: shouldBlur ? 0.80 : 0.88),
              LavaGlassPalette.obsidianVoid.withValues(alpha: 0.94),
              LavaGlassPalette.obsidianVoid.withValues(alpha: 0.98),
            ],
          );

    Widget body = DecoratedBox(
      decoration: BoxDecoration(gradient: surfaceGrad),
      child: child,
    );

    // Note: The cross-pane GLSL wave already softens and attenuates smoothly
    // behind the side panes (`centerBoost = 0.62`), so avoiding full-height
    // per-frame BackdropFilter saveLayers prevents D3D11/ANGLE texture churn
    // and keeps Desktop 100% crash-free at high FPS.

    return ClipRRect(
      borderRadius: br,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: br,
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.055),
            width: 0.85,
          ),
        ),
        child: body,
      ),
    );
  }
}

/// Restrained iOS-26 / Apple optical Liquid Glass capsule pill (e.g. «Настроить»
/// over the lava wave, calm active sidebar pill, or segmented tab bar).
/// Strictly zero blinding white glare — crisp `0.85px` glass hairline only.
class LavaGlassPill extends StatefulWidget {
  const LavaGlassPill({
    super.key,
    required this.child,
    this.onTap,
    this.active = false,
    this.enableBlur = true,
    this.blurSigma = 18.0,
    this.borderRadius = 999.0,
    this.padding,
    this.height,
    this.warmEdgeHint = false,
  });

  final Widget child;
  final VoidCallback? onTap;
  final bool active;
  final bool enableBlur;
  final double blurSigma;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;
  final double? height;
  final bool warmEdgeHint;

  @override
  State<LavaGlassPill> createState() => _LavaGlassPillState();
}

class _LavaGlassPillState extends State<LavaGlassPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final br = BorderRadius.circular(widget.borderRadius);
    final shouldBlur =
        widget.enableBlur && !isReducedMotion && !isAnimationsOff;

    final Color bg = widget.active
        ? Color.alphaBlend(
            Colors.white.withValues(alpha: _hovered ? 0.13 : 0.095),
            const Color(0xFF14161B).withValues(alpha: shouldBlur ? 0.68 : 0.86),
          )
        : Color.alphaBlend(
            Colors.white.withValues(alpha: _hovered ? 0.10 : 0.055),
            const Color(0xFF101216).withValues(alpha: shouldBlur ? 0.52 : 0.78),
          );

    final borderColor = widget.warmEdgeHint
        ? Color.lerp(Colors.white, LavaGlassPalette.accentBright(), 0.28)!
            .withValues(alpha: _hovered ? 0.24 : 0.16)
        : Colors.white.withValues(
            alpha: widget.active
                ? (_hovered ? 0.22 : 0.15)
                : (_hovered ? 0.18 : 0.11),
          );

    Widget content = widget.padding != null
        ? Padding(padding: widget.padding!, child: widget.child)
        : widget.child;

    Widget box = DecoratedBox(
      decoration: BoxDecoration(color: bg),
      child: content,
    );

    if (shouldBlur) {
      box = BackdropFilter(
        filter: ui.ImageFilter.blur(
          sigmaX: widget.blurSigma,
          sigmaY: widget.blurSigma,
        ),
        child: box,
      );
    }

    Widget pill = ClipRRect(
      borderRadius: br,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: br,
          border: Border.all(color: borderColor, width: 0.85),
        ),
        child: box,
      ),
    );

    if (widget.height != null) {
      pill = SizedBox(height: widget.height, child: pill);
    }

    if (widget.onTap != null) {
      pill = Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: br,
          splashColor: Colors.white.withValues(alpha: 0.08),
          highlightColor: Colors.white.withValues(alpha: 0.04),
          hoverColor: Colors.transparent,
          onTap: widget.onTap,
          child: pill,
        ),
      );
    }

    return MouseRegion(
      cursor: widget.onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) {
        if (!_hovered && mounted) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered && mounted) setState(() => _hovered = false);
      },
      child: pill,
    );
  }
}

/// Tactile matte smoked-graphite quick tile with recessed dark icon well
/// (Desktop v6 `Любимое`, `Плейлист дня`, `Ночной драйв`, `Vinyl Classics`).
class LavaGlassQuickTile extends StatefulWidget {
  const LavaGlassQuickTile({
    super.key,
    required this.leading,
    required this.title,
    required this.onOpen,
    this.onPlay,
    this.height = 60.0,
  });

  final Widget leading;
  final String title;
  final VoidCallback onOpen;
  final VoidCallback? onPlay;
  final double height;

  @override
  State<LavaGlassQuickTile> createState() => _LavaGlassQuickTileState();
}

class _LavaGlassQuickTileState extends State<LavaGlassQuickTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final br = BorderRadius.circular(16);
    final wellBr = BorderRadius.circular(11);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        if (!_hovered && mounted) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered && mounted) setState(() => _hovered = false);
      },
      child: Stack(
        alignment: Alignment.center,
        children: [
          AnimatedContainer(
            duration: isAnimationsOff
                ? Duration.zero
                : const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            height: widget.height,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: _hovered ? 0.075 : 0.038),
              borderRadius: br,
              border: Border.all(
                color: Colors.white.withValues(alpha: _hovered ? 0.105 : 0.052),
                width: 0.85,
              ),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                borderRadius: br,
                splashColor: Colors.white.withValues(alpha: 0.06),
                highlightColor: Colors.white.withValues(alpha: 0.03),
                hoverColor: Colors.transparent,
                onTap: widget.onOpen,
                child: Row(
                  children: [
                    const SizedBox(width: 9),
                    Container(
                      width: 42,
                      height: 42,
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.28),
                        borderRadius: wellBr,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.045),
                          width: 0.75,
                        ),
                      ),
                      child: widget.leading,
                    ),
                    const SizedBox(width: 13),
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(
                          right: (_hovered && widget.onPlay != null) ? 48 : 14,
                        ),
                        child: Text(
                          widget.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            height: 1.18,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFECEEF2),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_hovered && widget.onPlay != null)
            Positioned(
              right: 10,
              child: LavaGlassCircleButton(
                size: 34,
                primary: true,
                onPressed: widget.onPlay,
                icon: const Icon(Icons.play_arrow_rounded, size: 19),
              ),
            ),
        ],
      ),
    );
  }
}

/// Crisp matte circular or squircle control button for Lava Graphite theme.
/// When [primary] is true, renders flat satin alabaster `#F3F4F7` with jet-black
/// icon (zero blinding glow, zero Vista gloss).
class LavaGlassCircleButton extends StatefulWidget {
  const LavaGlassCircleButton({
    super.key,
    required this.icon,
    this.onPressed,
    this.tooltip,
    this.size = 38.0,
    this.primary = false,
    this.borderRadius,
  });

  final Widget icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final double size;
  final bool primary;
  final double? borderRadius;

  @override
  State<LavaGlassCircleButton> createState() => _LavaGlassCircleButtonState();
}

class _LavaGlassCircleButtonState extends State<LavaGlassCircleButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final br = BorderRadius.circular(widget.borderRadius ?? widget.size * 0.5);
    final bg = widget.primary
        ? LavaGlassPalette.satinWhite.withValues(
            alpha: enabled ? (_hovered ? 1.0 : 0.96) : 0.42,
          )
        : (_hovered
            ? const Color(0xFF1E2128).withValues(alpha: 0.92)
            : const Color(0xFF13151A).withValues(alpha: 0.84));
    final fg = widget.primary
        ? LavaGlassPalette.satinInk
        : const Color(0xFFECEEF2).withValues(alpha: enabled ? 0.90 : 0.35);

    Widget btn = SizedBox.square(
      dimension: widget.size,
      child: AnimatedContainer(
        duration: isAnimationsOff
            ? Duration.zero
            : const Duration(milliseconds: 120),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: br,
          border: widget.primary
              ? null
              : Border.all(
                  color: Colors.white.withValues(alpha: _hovered ? 0.16 : 0.09),
                  width: 0.85,
                ),
          boxShadow: widget.primary && enabled
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.45),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ]
              : null,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: br,
            splashColor: (widget.primary ? Colors.black : Colors.white)
                .withValues(alpha: 0.08),
            highlightColor: Colors.transparent,
            hoverColor: Colors.transparent,
            onTap: widget.onPressed,
            child: Center(
              child: IconTheme.merge(
                data: IconThemeData(color: fg),
                child: widget.icon,
              ),
            ),
          ),
        ),
      ),
    );

    btn = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) {
        if (!_hovered && mounted) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered && mounted) setState(() => _hovered = false);
      },
      child: btn,
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      btn = Tooltip(message: widget.tooltip!, child: btn);
    }
    return btn;
  }
}
