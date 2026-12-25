// Poly Music — Flow Surface (Dark OLED #000000 & Light Paper #F4F3EE)
// Animated halftone micro-square thermal wave + animated LED dot-matrix fluid orb.
// Driven by GPU GLSL shader (`shaders/flow_surface.frag`) with a crisp software
// CustomPainter fallback for headless widget tests and software renderers.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, ValueListenable, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;

import 'ambient_pulse.dart' show AmbientPulse;
import 'anim_settings.dart'
    show AnimPausePolicy, AnimationQuality, animPausePolicy, animQuality;
import 'audio.dart' show PolyAudioHandler;
import 'desktop/win_platform_service.dart' show WinPlatformService;
import 'main.dart' show audio;

PolyAudioHandler? _safeFlowAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Global lazy cache for `shaders/flow_surface.frag`.
class FlowSurfaceShaderCache {
  FlowSurfaceShaderCache._();

  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram?>? _loading;

  static ui.FragmentProgram? get program => _program;

  static Future<ui.FragmentProgram?> ensureLoaded() {
    if (_program != null) return Future.value(_program);
    if (AmbientPulse.isWidgetTest) return Future.value(null);
    return _loading ??= ui.FragmentProgram.fromAsset('shaders/flow_surface.frag')
        .then<ui.FragmentProgram?>((p) {
      _program = p;
      return p;
    }).catchError((_) => null);
  }
}

/// Visual mode for [FlowSurfaceCanvas].
enum FlowSurfaceMode {
  /// Full-bleed borderless halftone micro-square thermal wave.
  halftoneWave,

  /// Circular animated LED dot-matrix fluid sphere.
  ledOrb,
}

/// Morphable plasma geometry target so the shared Flow Surface plasma smoothly
/// glides, reshapes, and changes intensity across app tabs without resetting.
@immutable
class FlowPlasmaTarget {
  const FlowPlasmaTarget({
    this.centerX = 0.80,
    this.centerY = 0.50,
    this.spread = 0.90,
    this.intensity = 1.0,
    this.paletteMix = 0.0,
    this.safeLeftPx = 360.0,
    this.minSafeLeft = 0.44,
    this.maxSafeLeft = 0.66,
  });

  final double centerX;
  final double centerY;
  final double spread;
  final double intensity;

  /// 0.0 = Thermal plasma (vermilion/gold/cyan), 1.0 = Cryo Ice-Blue halftone fluid.
  final double paletteMix;

  /// Pixel width of the left typography zone that plasma naturally clears before reaching.
  final double safeLeftPx;
  final double minSafeLeft;
  final double maxSafeLeft;

  double resolvedSafeLeft(double width) {
    if (width <= 1.0) return minSafeLeft;
    return (safeLeftPx / width).clamp(minSafeLeft, maxSafeLeft);
  }

  static const FlowPlasmaTarget home = FlowPlasmaTarget(
    centerX: 0.80,
    centerY: 0.50,
    spread: 0.90,
    intensity: 1.0,
    paletteMix: 0.0,
    safeLeftPx: 365.0,
    minSafeLeft: 0.44,
    maxSafeLeft: 0.62,
  );
  static const FlowPlasmaTarget search = FlowPlasmaTarget(
    centerX: 0.85,
    centerY: 0.42,
    spread: 0.88,
    intensity: 0.88,
    paletteMix: 0.72,
    safeLeftPx: 465.0,
    minSafeLeft: 0.56,
    maxSafeLeft: 0.72,
  );
  static const FlowPlasmaTarget library = FlowPlasmaTarget(
    centerX: 0.86,
    centerY: 0.34,
    spread: 0.82,
    intensity: 0.64,
    paletteMix: 0.90,
    safeLeftPx: 420.0,
    minSafeLeft: 0.56,
    maxSafeLeft: 0.72,
  );
  static const FlowPlasmaTarget profile = FlowPlasmaTarget(
    centerX: 0.85,
    centerY: 0.36,
    spread: 0.84,
    intensity: 0.84,
    paletteMix: 1.0,
    safeLeftPx: 440.0,
    minSafeLeft: 0.56,
    maxSafeLeft: 0.72,
  );
  static const FlowPlasmaTarget week = FlowPlasmaTarget(
    centerX: 0.84,
    centerY: 0.36,
    spread: 0.78,
    intensity: 0.0,
    paletteMix: 0.0,
    safeLeftPx: 440.0,
    minSafeLeft: 0.58,
    maxSafeLeft: 0.74,
  );
  static const FlowPlasmaTarget settings = FlowPlasmaTarget(
    centerX: 0.89,
    centerY: 0.36,
    spread: 0.78,
    intensity: 0.56,
    paletteMix: 0.0,
    safeLeftPx: 540.0,
    minSafeLeft: 0.66,
    maxSafeLeft: 0.78,
  );
  static const FlowPlasmaTarget ambient = FlowPlasmaTarget(
    centerX: 0.86,
    centerY: 0.32,
    spread: 0.78,
    intensity: 0.52,
    paletteMix: 0.35,
    safeLeftPx: 420.0,
    minSafeLeft: 0.58,
    maxSafeLeft: 0.74,
  );
  static const FlowPlasmaTarget hidden = FlowPlasmaTarget(
    centerX: 0.82,
    centerY: 0.38,
    spread: 0.80,
    intensity: 0.0,
    paletteMix: 0.0,
    safeLeftPx: 400.0,
    minSafeLeft: 0.50,
    maxSafeLeft: 0.70,
  );

  /// Variant 2 scroll response: gently compresses and dims plasma into a quiet
  /// ~16–20% accent in the top-right corner while scrolling down through tracks.
  FlowPlasmaTarget withScroll(double scrollT) {
    final t = scrollT.clamp(0.0, 1.0);
    if (t <= 0.001 || intensity <= 0.001) return this;
    return FlowPlasmaTarget(
      centerX: centerX + (0.91 - centerX) * t,
      centerY: centerY + (0.16 - centerY) * t,
      spread: spread + (0.60 - spread) * t,
      intensity: intensity * (1.0 - 0.80 * t),
      paletteMix: paletteMix,
      safeLeftPx: safeLeftPx + (560.0 - safeLeftPx) * t,
      minSafeLeft: minSafeLeft + (0.72 - minSafeLeft) * t,
      maxSafeLeft: maxSafeLeft + (0.82 - maxSafeLeft) * t,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FlowPlasmaTarget &&
          other.centerX == centerX &&
          other.centerY == centerY &&
          other.spread == spread &&
          other.intensity == intensity &&
          other.paletteMix == paletteMix &&
          other.safeLeftPx == safeLeftPx &&
          other.minSafeLeft == minSafeLeft &&
          other.maxSafeLeft == maxSafeLeft;

  @override
  int get hashCode => Object.hash(
        centerX,
        centerY,
        spread,
        intensity,
        paletteMix,
        safeLeftPx,
        minSafeLeft,
        maxSafeLeft,
      );
}

/// Live animated Flow Surface / LED Dot-Matrix Orb canvas.
/// Animates continuously at gentle speed when idle, speeds up smoothly while
/// audio is playing, and fluidly morphs between [FlowPlasmaTarget] states on
/// tab transitions (0% GPU cost when hidden, animations-off, or in tests).
class FlowSurfaceCanvas extends StatefulWidget {
  const FlowSurfaceCanvas({
    super.key,
    required this.mode,
    this.isLight = false,
    this.visibleListenable,
    this.isPlayingOverride,
    this.plasmaTarget = FlowPlasmaTarget.home,
  });

  final FlowSurfaceMode mode;
  final bool isLight;
  final ValueListenable<bool>? visibleListenable;
  final bool? isPlayingOverride;
  final FlowPlasmaTarget plasmaTarget;

  @override
  State<FlowSurfaceCanvas> createState() => _FlowSurfaceCanvasState();
}

class _FlowSurfaceCanvasState extends State<FlowSurfaceCanvas>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final ValueNotifier<double> _time = ValueNotifier<double>(0.85);
  double _energy = 0.25;
  double _speed = 1.05;
  late double _curCenterX = widget.plasmaTarget.centerX;
  late double _curCenterY = widget.plasmaTarget.centerY;
  late double _curSpread = widget.plasmaTarget.spread;
  late double _curIntensity = widget.plasmaTarget.intensity;
  late double _curPaletteMix = widget.plasmaTarget.paletteMix;
  late double _curSafeLeftPx = widget.plasmaTarget.safeLeftPx;
  late double _curMinSafeLeft = widget.plasmaTarget.minSafeLeft;
  late double _curMaxSafeLeft = widget.plasmaTarget.maxSafeLeft;
  bool _audioPlaying = false;
  Ticker? _ticker;
  Duration? _lastElapsed;
  double _reducedAccum = 0.0;
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;
  StreamSubscription<bool>? _playSub;
  ui.FragmentShader? _shader;

  late final Listenable _motionListenable = Listenable.merge([
    animQuality,
    animPausePolicy,
    AmbientPulse.instance.pausedListenable,
    WinPlatformService.instance.hiddenToTray,
    WinPlatformService.instance.windowMinimized,
    WinPlatformService.instance.windowFocused,
  ]);

  bool get _anyPlaying => widget.isPlayingOverride ?? _audioPlaying;
  bool get _visible => widget.visibleListenable?.value ?? true;
  bool get _isSettledHidden =>
      widget.plasmaTarget.intensity <= 0.001 && _curIntensity <= 0.001;

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  bool get _isLifecyclePaused {
    final st = _lifecycleState;
    if (st == AppLifecycleState.paused ||
        st == AppLifecycleState.hidden ||
        st == AppLifecycleState.detached) {
      return true;
    }
    if (!_isDesktopNative && st == AppLifecycleState.inactive) {
      return animPausePolicy.value == AnimPausePolicy.unfocused;
    }
    return false;
  }

  bool get _shouldTick {
    if (!mounted || _ticker == null || AmbientPulse.isWidgetTest) return false;
    if (!_visible || _isSettledHidden) return false;
    if (animQuality.value == AnimationQuality.off) return false;
    if (MediaQuery.disableAnimationsOf(context)) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    if (_isLifecyclePaused) return false;
    if (AmbientPulse.instance.isPaused) return false;
    if (_isDesktopNative && !WinPlatformService.instance.shouldRunAmbientMotion) {
      return false;
    }
    return true;
  }

  void _snapToTarget() {
    _curCenterX = widget.plasmaTarget.centerX;
    _curCenterY = widget.plasmaTarget.centerY;
    _curSpread = widget.plasmaTarget.spread;
    _curIntensity = widget.plasmaTarget.intensity;
    _curPaletteMix = widget.plasmaTarget.paletteMix;
    _curSafeLeftPx = widget.plasmaTarget.safeLeftPx;
    _curMinSafeLeft = widget.plasmaTarget.minSafeLeft;
    _curMaxSafeLeft = widget.plasmaTarget.maxSafeLeft;
  }

  void _initShader(ui.FragmentProgram? p) {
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
    _lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _initShader(FlowSurfaceShaderCache.program);
    if (_shader == null) {
      FlowSurfaceShaderCache.ensureLoaded().then((p) {
        if (mounted && p != null) {
          setState(() => _initShader(p));
        }
      });
    }
    final h = _safeFlowAudio();
    if (h != null) {
      _audioPlaying = h.player.playing;
      _energy = _audioPlaying ? 1.0 : 0.28;
      _playSub = h.player.playingStream.listen((playing) {
        if (!mounted || _audioPlaying == playing) return;
        _audioPlaying = playing;
      });
    }
    if (!AmbientPulse.isWidgetTest) {
      _ticker = createTicker(_onTick);
    }
    _motionListenable.addListener(_onMotionPolicyChanged);
    widget.visibleListenable?.addListener(_syncTicker);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    _syncTicker();
  }

  void _onMotionPolicyChanged() {
    _syncTicker();
    if (mounted && animQuality.value == AnimationQuality.off) {
      _snapToTarget();
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant FlowSurfaceCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visibleListenable != widget.visibleListenable) {
      oldWidget.visibleListenable?.removeListener(_syncTicker);
      widget.visibleListenable?.addListener(_syncTicker);
    }
    _syncTicker();
  }

  void _syncTicker() {
    if (!mounted || _ticker == null) return;
    final shouldTick = _shouldTick;
    if (shouldTick && !_ticker!.isActive) {
      _lastElapsed = null;
      _reducedAccum = 0.0;
      _ticker!.start();
    } else if (!shouldTick && _ticker!.isActive) {
      _ticker!.stop();
      _lastElapsed = null;
      _reducedAccum = 0.0;
    }
  }

  void _onTick(Duration elapsed) {
    if (!_shouldTick) {
      _syncTicker();
      return;
    }
    final prev = _lastElapsed;
    _lastElapsed = elapsed;
    final rawDt = prev == null
        ? (1.0 / 60.0)
        : ((elapsed - prev).inMicroseconds / 1000000.0).clamp(0.001, 0.05);

    double dt = rawDt;
    if (animQuality.value == AnimationQuality.reduced) {
      _reducedAccum += rawDt;
      if (_reducedAccum < 0.036) return;
      dt = _reducedAccum.clamp(0.001, 0.05);
      _reducedAccum = 0.0;
    }

    final targetEnergy = _anyPlaying ? 1.0 : 0.30;
    final energyK = (dt * 1.35).clamp(0.0, 0.12);
    _energy += (targetEnergy - _energy) * energyK;

    // Fluid spring-like morph toward active tab's plasma target (position + palette)
    final morphK = (dt * 4.4).clamp(0.02, 0.24);
    final tgt = widget.plasmaTarget;
    _curCenterX += (tgt.centerX - _curCenterX) * morphK;
    _curCenterY += (tgt.centerY - _curCenterY) * morphK;
    _curSpread += (tgt.spread - _curSpread) * morphK;
    _curIntensity += (tgt.intensity - _curIntensity) * morphK;
    _curPaletteMix += (tgt.paletteMix - _curPaletteMix) * morphK;
    _curSafeLeftPx += (tgt.safeLeftPx - _curSafeLeftPx) * morphK;
    _curMinSafeLeft += (tgt.minSafeLeft - _curMinSafeLeft) * morphK;
    _curMaxSafeLeft += (tgt.maxSafeLeft - _curMaxSafeLeft) * morphK;

    // Smoothly ease playback speed so Play <-> Pause decelerates like silk with zero jerk.
    final targetSpeed = _anyPlaying ? 1.55 : 1.05;
    _speed += (targetSpeed - _speed) * (dt * 1.45).clamp(0.0, 0.14);
    _time.value = (_time.value + dt * _speed) % 6283.185;

    if (_isSettledHidden) {
      _curIntensity = 0.0;
      _syncTicker();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _motionListenable.removeListener(_onMotionPolicyChanged);
    _ticker?.dispose();
    _ticker = null;
    widget.visibleListenable?.removeListener(_syncTicker);
    _playSub?.cancel();
    final s = _shader;
    _shader = null;
    if (s != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => s.dispose());
    }
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (AmbientPulse.isWidgetTest ||
        animQuality.value == AnimationQuality.off ||
        MediaQuery.disableAnimationsOf(context)) {
      _snapToTarget();
    }
    return RepaintBoundary(
      child: CustomPaint(
        painter: _FlowSurfacePainter(
          shader: _shader,
          timeNotifier: _time,
          energyGetter: () => _energy,
          plasmaGetter: () => (
            _curCenterX,
            _curCenterY,
            _curSpread,
            _curIntensity,
            _curPaletteMix,
            _curSafeLeftPx,
            _curMinSafeLeft,
            _curMaxSafeLeft,
          ),
          plasmaTarget: widget.plasmaTarget,
          mode: widget.mode,
          isLight: widget.isLight,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _FlowSurfacePainter extends CustomPainter {
  _FlowSurfacePainter({
    required this.shader,
    required this.timeNotifier,
    required this.energyGetter,
    required this.plasmaGetter,
    required this.plasmaTarget,
    required this.mode,
    required this.isLight,
  }) : super(repaint: timeNotifier);

  final ui.FragmentShader? shader;
  final ValueNotifier<double> timeNotifier;
  final double Function() energyGetter;
  final (double, double, double, double, double, double, double, double) Function()
      plasmaGetter;
  final FlowPlasmaTarget plasmaTarget;
  final FlowSurfaceMode mode;
  final bool isLight;

  static Color _heatmapColor(double t, bool light, double paletteMix) {
    if (paletteMix > 0.5 && !light) {
      const cStops = [0.00, 0.28, 0.56, 0.80, 1.00];
      const cColors = [
        Color(0xFF082A82),
        Color(0xFF1880F6),
        Color(0xFF60BCFF),
        Color(0xFFC8E8FF),
        Color(0xFFFFFFFF),
      ];
      final clamped = t.clamp(0.0, 1.0);
      for (var i = 1; i < cStops.length; i++) {
        if (clamped <= cStops[i]) {
          final f = (clamped - cStops[i - 1]) / (cStops[i] - cStops[i - 1]);
          return Color.lerp(cColors[i - 1], cColors[i], f) ?? cColors[i];
        }
      }
      return cColors.last;
    }
    const stops = [0.00, 0.22, 0.44, 0.62, 0.74, 0.86, 1.00];
    final colors = [
      light ? const Color(0xFFB4C6E8) : const Color(0xFF061256),
      const Color(0xFF0A3EE0),
      const Color(0xFF00B8FF),
      const Color(0xFF76F55C),
      const Color(0xFFFFD40A),
      const Color(0xFFFF6604),
      const Color(0xFFFF1C08),
    ];
    final clamped = t.clamp(0.0, 1.0);
    for (var i = 1; i < stops.length; i++) {
      if (clamped <= stops[i]) {
        final f = (clamped - stops[i - 1]) / (stops[i] - stops[i - 1]);
        return Color.lerp(colors[i - 1], colors[i], f) ?? colors[i];
      }
    }
    return colors.last;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 1) return;
    final t = timeNotifier.value;
    final energy = energyGetter().clamp(0.0, 1.0);

    final s = shader;
    final (cx, cy, spread, intensity, palMix, safeLeftPx, minSl, maxSl) =
        plasmaGetter();
    final safeLeft =
        (safeLeftPx / math.max(1.0, size.width)).clamp(minSl, maxSl);
    if (s != null) {
      s.setFloat(0, size.width);
      s.setFloat(1, size.height);
      s.setFloat(2, t);
      s.setFloat(3, energy);
      s.setFloat(4, mode == FlowSurfaceMode.ledOrb ? 1.0 : 0.0);
      s.setFloat(5, isLight ? 1.0 : 0.0);
      s.setFloat(6, cx);
      s.setFloat(7, cy);
      s.setFloat(8, spread);
      s.setFloat(9, intensity);
      s.setFloat(10, palMix);
      s.setFloat(11, safeLeft);
      canvas.drawRect(Offset.zero & size, Paint()..shader = s);
      return;
    }

    if (mode == FlowSurfaceMode.ledOrb) {
      _paintLedOrbFallback(canvas, size, t);
    } else {
      _paintHalftoneFallback(
        canvas,
        size,
        t,
        energy,
        cx,
        cy,
        spread,
        intensity,
        palMix,
        safeLeft,
      );
    }
  }

  void _paintHalftoneFallback(
    Canvas canvas,
    Size size,
    double t,
    double energy,
    double cx,
    double cy,
    double spread,
    double intensity,
    double palMix,
    double safeLeft,
  ) {
    if (intensity <= 0.01) return;
    final invSpread = 1.0 / math.max(spread, 0.42);
    const cell = 7.5;
    final cols = (size.width / cell).ceil();
    final rows = (size.height / cell).ceil();
    final fillPaint = Paint()..style = PaintingStyle.fill;

    for (var r = 0; r < rows; r++) {
      final ny = (r + 0.5) / math.max(1, rows);
      final topFade = ((ny - 0.02) / 0.16).clamp(0.0, 1.0);
      final bottomFade = (1.0 - ((ny - 0.72) / 0.25).clamp(0.0, 1.0));
      final vFade = topFade * bottomFade;
      if (vFade <= 0.01) continue;
      for (var c = 0; c < cols; c++) {
        final nx = (c + 0.5) / math.max(1, cols);
        final leftFade = ((nx - safeLeft) / 0.16).clamp(0.0, 1.0);
        final rightFade = (1.0 - ((nx - 0.86) / 0.13).clamp(0.0, 1.0));
        final hFade = leftFade * rightFade;
        if (hFade <= 0.01) continue;
        final spineX = cx + 0.07 * math.sin((ny - cy) * 6.0 + t * 0.36) - (ny - cy) * 0.26;
        final dx = (nx - spineX) * invSpread / 0.12;
        final dy = (ny - cy) * invSpread / 0.25;
        final v = (math.exp(-(dx * dx + dy * dy) * 1.45) *
                vFade *
                hFade *
                (0.95 + 0.10 * energy) *
                intensity)
            .clamp(0.0, 1.0);
        if (v < 0.05) continue;

        final col = _heatmapColor((v * 1.08).clamp(0.0, 1.0), isLight, palMix);
        final norm = ((v - 0.05) / 0.80).clamp(0.0, 1.0);
        final side = cell * (0.22 + 0.70 * math.pow(norm, 0.78));
        final rad = side * (0.50 - 0.28 * ((v - 0.22) / 0.46).clamp(0.0, 1.0));
        final cxPx = (c + 0.5) * cell;
        final cyPx = (r + 0.5) * cell;
        fillPaint.color = col.withValues(
          alpha: (((v - 0.04) / 0.20).clamp(0.0, 1.0) * (isLight ? 0.72 : 0.94)),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset(cxPx, cyPx), width: side, height: side),
            Radius.circular(rad),
          ),
          fillPaint,
        );
      }
    }
  }

  void _paintLedOrbFallback(Canvas canvas, Size size, double t) {
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final rad = math.min(size.width, size.height) * 0.43;
    final step = math.max(5.0, rad / 16.0);
    final paint = Paint()..style = PaintingStyle.fill;

    for (var y = step * 0.5; y < size.height; y += step) {
      for (var x = step * 0.5; x < size.width; x += step) {
        final dx = (x - cx) / rad;
        final dy = (y - cy) / rad;
        final r = math.sqrt(dx * dx + dy * dy);
        if (r > 1.04) continue;
        final wave = math.sin(dx * 2.8 - dy * 1.9 + t * 1.15) * 0.38 +
            math.cos(dy * 2.6 + dx * 1.4 - t * 0.82) * 0.28;
        final brightBand = math.exp(-math.pow(dx * 0.55 + dy * 0.72 - 0.16 - wave * 0.55, 2) * 3.8);
        final rimGlow = math.exp(-math.pow(r - 0.92, 2) * 42.0) * 0.65;
        final edgeFade = (1.0 - math.pow(r / 1.03, 7)).clamp(0.0, 1.0);
        final intensity = ((0.28 + brightBand * 0.85 + rimGlow) * edgeFade).clamp(0.0, 1.0);
        if (intensity < 0.06) continue;
        final hueMix = ((dx + 0.75) * 0.62 + brightBand * 0.45).clamp(0.0, 1.0);
        final col = hueMix < 0.48
            ? Color.lerp(const Color(0xFF1830EE), const Color(0xFF18DCFA), hueMix / 0.48)!
            : Color.lerp(const Color(0xFF18DCFA), const Color(0xFFD4FFFF), (hueMix - 0.48) / 0.52)!;
        final dot = (step * 0.66) * (0.45 + intensity * 0.58);
        paint.color = col.withValues(alpha: (intensity * 1.15).clamp(0.0, 1.0));
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset(x, y), width: dot, height: dot),
            Radius.circular(dot * 0.22),
          ),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _FlowSurfacePainter oldDelegate) =>
      oldDelegate.shader != shader ||
      oldDelegate.timeNotifier != timeNotifier ||
      oldDelegate.mode != mode ||
      oldDelegate.isLight != isLight ||
      oldDelegate.plasmaTarget != plasmaTarget;
}

/// Flow Surface spectral rainbow gradient shared by the wavy progress bar and
/// theme accents (cobalt -> cyan -> acid lime -> solar yellow -> orange -> vermilion).
const List<Color> kFlowSpectralColors = <Color>[
  Color(0xFF0E42FF),
  Color(0xFF00D2FF),
  Color(0xFF4BE87A),
  Color(0xFFFFE600),
  Color(0xFFFF6A00),
  Color(0xFFFF2414),
];

/// Pass-through wrapper kept for API compatibility.
/// Flow Surface plasma now naturally clears typography directly inside
/// `shaders/flow_surface.frag` (`uSafeLeft`), eliminating any need for dark/light
/// patches or veils behind text.
class FlowTextVeil extends StatelessWidget {
  const FlowTextVeil({
    super.key,
    required this.child,
    this.padX = 28.0,
    this.padY = 16.0,
    this.strength = 0.96,
    this.enabled = true,
    this.shrinkWrap = true,
    this.alignment = AlignmentDirectional.centerStart,
  });

  final Widget child;
  final double padX;
  final double padY;
  final double strength;
  final bool enabled;
  final bool shrinkWrap;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) => child;
}

/// Flow Signature active track row highlight: thin 2.5px spectral left accent
/// bar + subtle 4.5% ink tint (6px radius) replacing legacy grey Material pills.
class FlowTrackRowHighlight extends StatelessWidget {
  const FlowTrackRowHighlight({
    super.key,
    required this.active,
    required this.hovered,
    required this.child,
    this.radius = 6.0,
    this.showBottomHairline = false,
  });

  final bool active;
  final bool hovered;
  final Widget child;
  final double radius;
  final bool showBottomHairline;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final bg = active
        ? ink.withValues(alpha: isDark ? 0.048 : 0.052)
        : (hovered ? ink.withValues(alpha: 0.036) : Colors.transparent);

    return Container(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(radius),
        border: showBottomHairline && !active
            ? Border(
                bottom: BorderSide(
                  color: ink.withValues(alpha: isDark ? 0.075 : 0.09),
                  width: 1,
                ),
              )
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          child,
          if (active)
            Positioned(
              left: 0,
              top: 8,
              bottom: 8,
              width: 2.5,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: ink,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Subtle top-right Cryo or Thermal halftone dot-matrix corner accent for modal
/// dialogs («Друзья и подписки», «Обратная связь»).
class FlowHalftoneCornerAccent extends StatelessWidget {
  const FlowHalftoneCornerAccent({
    super.key,
    this.cryo = false,
    this.width = 210,
    this.height = 130,
  });

  final bool cryo;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return IgnorePointer(
      child: SizedBox(
        width: width,
        height: height,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _HalftoneCornerPainter(cryo: cryo, isLight: isLight),
          ),
        ),
      ),
    );
  }
}

class _HalftoneCornerPainter extends CustomPainter {
  const _HalftoneCornerPainter({required this.cryo, required this.isLight});

  final bool cryo;
  final bool isLight;

  @override
  void paint(Canvas canvas, Size size) {
    const step = 6.4;
    final paint = Paint()..style = PaintingStyle.fill;
    for (double y = 3.2; y < size.height; y += step) {
      for (double x = 3.2; x < size.width; x += step) {
        final u = x / size.width;
        final v = y / size.height;
        final dx = (u - 0.88) / 0.46;
        final dy = (v - 0.14) / 0.56;
        final edgeFade = ((u - 0.08) / 0.34).clamp(0.0, 1.0) *
            (1.0 - ((v - 0.52) / 0.48).clamp(0.0, 1.0));
        final f = math.exp(-(dx * dx + dy * dy) * 1.85) * edgeFade;
        if (f < 0.05) continue;
        final half = (0.55 + f * 2.05).clamp(0.5, 2.55);
        final col = cryo
            ? (f > 0.72
                ? (isLight ? const Color(0xFF009CE8) : const Color(0xFFC8ECFF))
                : (f > 0.40
                    ? const Color(0xFF1898FF)
                    : const Color(0xFF1044C8)))
            : (f > 0.72
                ? const Color(0xFFFF4818)
                : (f > 0.48
                    ? const Color(0xFFFFBA10)
                    : (f > 0.28
                        ? const Color(0xFF3DE888)
                        : const Color(0xFF0E72FF))));
        paint.color = col.withValues(alpha: (f * (isLight ? 0.55 : 0.78)).clamp(0.0, 1.0));
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset(x, y),
              width: half * 2,
              height: half * 2,
            ),
            const Radius.circular(1.1),
          ),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _HalftoneCornerPainter oldDelegate) =>
      oldDelegate.cryo != cryo || oldDelegate.isLight != isLight;
}

/// Live animated halftone thermal plasma headphones for «Слушать вместе».
class FlowPlasmaHeadphones extends StatefulWidget {
  const FlowPlasmaHeadphones({
    super.key,
    this.width = 196,
    this.height = 128,
  });

  final double width;
  final double height;

  @override
  State<FlowPlasmaHeadphones> createState() => _FlowPlasmaHeadphonesState();
}

class _FlowPlasmaHeadphonesState extends State<FlowPlasmaHeadphones>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final ValueNotifier<double> _phase = ValueNotifier<double>(0.0);
  Ticker? _ticker;
  Duration? _last;
  double _reducedAccum = 0.0;
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;

  late final Listenable _motionListenable = Listenable.merge([
    animQuality,
    animPausePolicy,
    AmbientPulse.instance.pausedListenable,
    WinPlatformService.instance.hiddenToTray,
    WinPlatformService.instance.windowMinimized,
    WinPlatformService.instance.windowFocused,
  ]);

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  bool get _isLifecyclePaused {
    final st = _lifecycleState;
    if (st == AppLifecycleState.paused ||
        st == AppLifecycleState.hidden ||
        st == AppLifecycleState.detached) {
      return true;
    }
    if (!_isDesktopNative && st == AppLifecycleState.inactive) {
      return animPausePolicy.value == AnimPausePolicy.unfocused;
    }
    return false;
  }

  bool get _shouldTick {
    if (!mounted || _ticker == null || AmbientPulse.isWidgetTest) return false;
    if (animQuality.value == AnimationQuality.off) return false;
    if (MediaQuery.disableAnimationsOf(context)) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    if (_isLifecyclePaused) return false;
    if (AmbientPulse.instance.isPaused) return false;
    if (_isDesktopNative && !WinPlatformService.instance.shouldRunAmbientMotion) {
      return false;
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    _lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _motionListenable.addListener(_syncTicker);
    if (!AmbientPulse.isWidgetTest) {
      _ticker = createTicker(_onTick);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    _syncTicker();
  }

  void _syncTicker() {
    if (!mounted || _ticker == null) return;
    if (_shouldTick) {
      if (!_ticker!.isActive) {
        _last = null;
        _reducedAccum = 0.0;
        _ticker!.start();
      }
    } else if (_ticker!.isActive) {
      _ticker!.stop();
      _last = null;
      _reducedAccum = 0.0;
    }
  }

  void _onTick(Duration elapsed) {
    if (!_shouldTick) {
      _syncTicker();
      return;
    }
    final prev = _last;
    _last = elapsed;
    if (prev == null) return;
    final rawDt = ((elapsed - prev).inMicroseconds / 1e6).clamp(0.001, 0.05);
    double dt = rawDt;
    if (animQuality.value == AnimationQuality.reduced) {
      _reducedAccum += rawDt;
      if (_reducedAccum < 0.036) return;
      dt = _reducedAccum.clamp(0.001, 0.05);
      _reducedAccum = 0.0;
    }
    _phase.value = (_phase.value + dt * 1.35) % 628.3185;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _motionListenable.removeListener(_syncTicker);
    _ticker?.dispose();
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return SizedBox(
      width: widget.width,
      height: widget.height,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _PlasmaHeadphonesPainter(
            phase: _phase,
            isLight: isLight,
          ),
        ),
      ),
    );
  }
}

class _PlasmaHeadphonesPainter extends CustomPainter {
  _PlasmaHeadphonesPainter({
    required this.phase,
    required this.isLight,
  }) : super(repaint: phase);

  final ValueNotifier<double> phase;
  final bool isLight;

  static double _smoothstep(double e0, double e1, double x) {
    final t = ((x - e0) / (e1 - e0)).clamp(0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
  }

  static double _sdRoundBox(
    double px,
    double py,
    double bx,
    double by,
    double r,
  ) {
    final qx = px.abs() - bx + r;
    final qy = py.abs() - by + r;
    final mx = math.max(qx, 0.0);
    final my = math.max(qy, 0.0);
    return math.sqrt(mx * mx + my * my) + math.min(math.max(qx, qy), 0.0) - r;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = phase.value;
    final sx = size.width / 260.0;
    final sy = size.height / 168.0;
    final scale = math.min(sx, sy);
    final cx = size.width * 0.5;
    final cy = size.height * 0.55;
    final step = (4.7 * scale).clamp(3.6, 5.2);
    final fill = Paint()..style = PaintingStyle.fill;

    for (double y = step * 0.5; y < size.height; y += step) {
      for (double x = step * 0.5; x < size.width; x += step) {
        final px = (x - cx) / scale;
        final py = (y - cy) / scale;
        final ax = px.abs();

        // Arched headband
        final dArch = (math.sqrt(px * px + (py + 2.0) * (py + 2.0)) - 47.0).abs();
        final archMask = _smoothstep(14.0, -4.0, py);
        final band = math.exp(-math.pow(dArch / 6.2, 2)) * archMask * 0.88;

        // Earcups with breathing thermal core
        final dCup = _sdRoundBox(ax - 47.0, py - 21.0, 13.5, 22.5, 11.5);
        final cupCore = _smoothstep(9.0, -5.0, dCup);
        final pulse = 1.0 + 0.07 * math.sin(t * 1.8);
        final dCenter = math.sqrt(
          math.pow((ax - 47.0) / (14.0 * pulse), 2) +
              math.pow((py - 21.0) / (21.0 * pulse), 2),
        );
        final cupHot = math.exp(-dCenter * dCenter * 1.45) * 1.06;

        // Inner cushion accent
        final dPad = _sdRoundBox(ax - 35.5, py - 21.0, 4.5, 16.5, 4.0);
        final pad = _smoothstep(5.5, -2.0, dPad) * 0.65;

        // Living radiating acoustic waves on outer sides
        final waveSide = _smoothstep(58.0, 72.0, ax) *
            _smoothstep(46.0, 16.0, (py - 21.0).abs());
        final rWave = math.sqrt(
          math.pow(ax - 47.0, 2) + math.pow((py - 21.0) * 0.86, 2),
        );
        final wShift1 = 27.0 + ((t * 11.0) % 22.0);
        final wShift2 = 27.0 + (((t * 11.0) + 11.0) % 22.0);
        final fade1 = 1.0 - ((wShift1 - 27.0) / 22.0);
        final fade2 = 1.0 - ((wShift2 - 27.0) / 22.0);
        final w1 = math.exp(-math.pow((rWave - wShift1) / 3.8, 2)) * 0.62 * fade1;
        final w2 = math.exp(-math.pow((rWave - wShift2) / 3.8, 2)) * 0.62 * fade2;
        final waves = (w1 + w2) * waveSide;

        final ripple = 0.94 + 0.08 * math.sin(px * 0.09 - py * 0.07 + t * 1.6);
        final f = (math.max(
                  math.max(band, cupCore * 0.86),
                  math.max(math.max(cupHot, pad), waves),
                ) *
                ripple)
            .clamp(0.0, 1.0);
        if (f < 0.065) continue;

        final n = _smoothstep(0.065, 0.86, f);
        final half = (0.24 + 0.68 * math.pow(n, 0.74)) * (step * 0.5);
        final rad = half * (1.0 - 0.55 * _smoothstep(0.25, 0.70, f));
        final col = _FlowSurfacePainter._heatmapColor(
          (f * 1.06).clamp(0.0, 1.0),
          isLight,
          0.0,
        );
        fill.color = col.withValues(
          alpha: (_smoothstep(0.06, 0.28, f) * (isLight ? 0.84 : 0.98))
              .clamp(0.0, 1.0),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset(x, y),
              width: half * 2,
              height: half * 2,
            ),
            Radius.circular(rad),
          ),
          fill,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _PlasmaHeadphonesPainter oldDelegate) =>
      oldDelegate.isLight != isLight || oldDelegate.phase != phase;
}
