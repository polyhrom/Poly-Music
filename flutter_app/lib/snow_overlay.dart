import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'ambient_pulse.dart';
import 'anim_settings.dart';
import 'desktop/win_platform_service.dart';

/// Featherlight, atmospheric New Year snowfall overlay rendered in a dedicated
/// [RepaintBoundary] with [IgnorePointer] so it never intercepts input events.
///
/// Renders 3 parallax depth layers (far crisp dots, mid gentle flakes, near
/// soft-glow flakes with occasional 6-arm snow crystals). Stops its [Ticker]
/// completely (0% CPU/GPU) when disabled, when [AnimationQuality.off], or when
/// paused/backgrounded. Never starts a ticking loop in widget tests.
class SnowOverlay extends StatefulWidget {
  const SnowOverlay({super.key});

  @override
  State<SnowOverlay> createState() => _SnowOverlayState();
}

class _SnowOverlayState extends State<SnowOverlay>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final Ticker _ticker;
  final ValueNotifier<int> _frameTick = ValueNotifier<int>(0);
  final _SnowField _field = _SnowField();

  Duration? _lastElapsed;
  double _reducedAccum = 0.0;
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;

  bool get _isWidgetTest =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  late final Listenable _settingsListenable = Listenable.merge([
    snowEnabled,
    animQuality,
    animPausePolicy,
    AmbientPulse.instance.pausedListenable,
    WinPlatformService.instance.hiddenToTray,
    WinPlatformService.instance.windowMinimized,
    WinPlatformService.instance.windowFocused,
  ]);

  @override
  void initState() {
    super.initState();
    _lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _ticker = createTicker(_onTick);
    _settingsListenable.addListener(_onStateChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncTicker();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void dispose() {
    _settingsListenable.removeListener(_onStateChanged);
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _frameTick.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    _syncTicker();
  }

  bool get _isVisible =>
      snowEnabled.value && animQuality.value != AnimationQuality.off;

  bool get _isLifecyclePaused {
    final st = _lifecycleState;
    if (st == AppLifecycleState.paused ||
        st == AppLifecycleState.hidden ||
        st == AppLifecycleState.detached) {
      return true;
    }
    // On desktop, WinPlatformService.shouldRunAmbientMotion is authoritative
    // for focus/minimize/tray; ignoring transient Windows `inactive` events
    // prevents snow from getting stuck static after cold launch.
    if (!_isDesktopNative && st == AppLifecycleState.inactive) {
      return animPausePolicy.value == AnimPausePolicy.unfocused;
    }
    return false;
  }

  bool get _shouldTick {
    if (!mounted || _isWidgetTest || !_isVisible) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    if (_isLifecyclePaused) return false;
    if (AmbientPulse.instance.isPaused) return false;
    if (_isDesktopNative && !WinPlatformService.instance.shouldRunAmbientMotion) {
      return false;
    }
    return true;
  }

  void _onStateChanged() {
    _syncTicker();
    if (mounted) {
      setState(() {});
    }
  }

  void _syncTicker() {
    if (_shouldTick) {
      if (!_ticker.isActive) {
        _lastElapsed = null;
        _reducedAccum = 0.0;
        _ticker.start();
      }
    } else {
      if (_ticker.isActive) {
        _ticker.stop();
      }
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
    if (prev == null) return;

    final rawDt = (elapsed - prev).inMicroseconds / 1000000.0;
    final dt = rawDt.clamp(0.0, 0.05);
    if (dt <= 0.0) return;

    if (animQuality.value == AnimationQuality.reduced) {
      _reducedAccum += dt;
      if (_reducedAccum < 0.038) return;
      final step = _reducedAccum.clamp(0.0, 0.05);
      _reducedAccum = 0.0;
      _field.step(step);
    } else {
      _field.step(dt);
    }
    _frameTick.value = (_frameTick.value + 1) & 0x3fffffff;
  }

  @override
  Widget build(BuildContext context) {
    if (!_isVisible) {
      return const SizedBox.shrink();
    }
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduced = animQuality.value == AnimationQuality.reduced;
    return IgnorePointer(
      ignoring: true,
      child: RepaintBoundary(
        child: ClipRect(
          child: CustomPaint(
            painter: _SnowPainter(
              field: _field,
              repaint: _frameTick,
              isDark: isDark,
              reduced: reduced,
            ),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }
}

class _SnowFlake {
  _SnowFlake({
    required this.x,
    required this.y,
    required this.layer,
    required this.radius,
    required this.opacity,
    required this.fallSpeed,
    required this.driftSpeed,
    required this.swayAmp,
    required this.swayFreq,
    required this.swayPhase,
    required this.isCrystal,
    required this.rot,
    required this.rotSpeed,
    required this.coolTint,
  });

  double x;
  double y;
  final int layer; // 0 = far, 1 = mid, 2 = near
  final double radius;
  final double opacity;
  final double fallSpeed;
  final double driftSpeed;
  final double swayAmp;
  final double swayFreq;
  double swayPhase;
  final bool isCrystal;
  double rot;
  final double rotSpeed;
  final bool coolTint;
}

class _SnowField {
  final math.Random _rng = math.Random(20261231);
  final List<_SnowFlake> flakes = <_SnowFlake>[];

  Size _size = Size.zero;
  double _time = 0.0;

  static int targetCountFor(double width, {required bool reduced}) {
    final wide = width >= 900.0;
    if (reduced) return wide ? 20 : 14;
    return wide ? 52 : 34;
  }

  void ensureInitialized(Size size, {required bool reduced}) {
    if (size.width <= 0 || size.height <= 0) return;
    final prevSize = _size;
    _size = size;
    final target = targetCountFor(size.width, reduced: reduced);

    if (flakes.isEmpty) {
      for (var i = 0; i < target; i++) {
        flakes.add(_spawnFlake(size, initial: true, index: i, total: target));
      }
      return;
    }

    if (prevSize.width > 0 &&
        prevSize.height > 0 &&
        ((prevSize.width - size.width).abs() > 1.0 ||
            (prevSize.height - size.height).abs() > 1.0)) {
      final sx = size.width / prevSize.width;
      final sy = size.height / prevSize.height;
      for (final f in flakes) {
        f.x = (f.x * sx).clamp(-16.0, size.width + 16.0);
        f.y = (f.y * sy).clamp(-16.0, size.height + 16.0);
      }
    }

    if (flakes.length > target) {
      // Sample evenly across all depth layers so reduced mode preserves
      // balanced far/mid/near parallax instead of truncating to layer 0 only.
      final prevLen = flakes.length;
      final kept = <_SnowFlake>[
        for (var i = 0; i < target; i++) flakes[(i * prevLen) ~/ target],
      ];
      flakes
        ..clear()
        ..addAll(kept);
    } else if (flakes.length < target) {
      final counts = <int>[0, 0, 0];
      for (final f in flakes) {
        counts[f.layer.clamp(0, 2)]++;
      }
      final wantFar = (target * 0.46).round();
      final wantMid = (target * 0.37).round();
      final wantNear = math.max(0, target - wantFar - wantMid);
      final targets = <int>[wantFar, wantMid, wantNear];
      for (var layer = 0; layer < 3 && flakes.length < target; layer++) {
        while (counts[layer] < targets[layer] && flakes.length < target) {
          flakes.add(_spawnFlakeForLayer(size, initial: true, layer: layer));
          counts[layer]++;
        }
      }
      while (flakes.length < target) {
        flakes.add(
          _spawnFlake(size, initial: true, index: flakes.length, total: target),
        );
      }
      flakes.sort((a, b) => a.layer.compareTo(b.layer));
    }
  }

  _SnowFlake _spawnFlake(
    Size size, {
    required bool initial,
    required int index,
    required int total,
  }) {
    final ratio = total > 0 ? index / total : _rng.nextDouble();
    final int layer;
    if (ratio < 0.46) {
      layer = 0; // Far
    } else if (ratio < 0.83) {
      layer = 1; // Mid
    } else {
      layer = 2; // Near
    }
    return _spawnFlakeForLayer(size, initial: initial, layer: layer);
  }

  _SnowFlake _spawnFlakeForLayer(
    Size size, {
    required bool initial,
    required int layer,
  }) {

    final double radius;
    final double opacity;
    final double fallSpeed;
    final double driftSpeed;
    final double swayAmp;
    final double swayFreq;
    bool isCrystal = false;

    switch (layer) {
      case 0:
        radius = 1.1 + _rng.nextDouble() * 0.7; // 1.1 - 1.8px
        opacity = 0.18 + _rng.nextDouble() * 0.14; // 0.18 - 0.32
        fallSpeed = 14.0 + _rng.nextDouble() * 10.0;
        driftSpeed = -2.0 + _rng.nextDouble() * 5.0;
        swayAmp = 4.0 + _rng.nextDouble() * 5.0;
        swayFreq = 0.55 + _rng.nextDouble() * 0.35;
      case 1:
        radius = 2.0 + _rng.nextDouble() * 1.4; // 2.0 - 3.4px
        opacity = 0.32 + _rng.nextDouble() * 0.20; // 0.32 - 0.52
        fallSpeed = 25.0 + _rng.nextDouble() * 18.0;
        driftSpeed = 1.5 + _rng.nextDouble() * 6.5;
        swayAmp = 10.0 + _rng.nextDouble() * 10.0;
        swayFreq = 0.70 + _rng.nextDouble() * 0.45;
      default:
        radius = 3.6 + _rng.nextDouble() * 1.4; // 3.6 - 5.0px
        opacity = 0.40 + _rng.nextDouble() * 0.22; // 0.40 - 0.62
        fallSpeed = 40.0 + _rng.nextDouble() * 22.0;
        driftSpeed = 3.5 + _rng.nextDouble() * 8.5;
        swayAmp = 15.0 + _rng.nextDouble() * 12.0;
        swayFreq = 0.80 + _rng.nextDouble() * 0.50;
        isCrystal = _rng.nextDouble() < 0.18;
    }

    final x = _rng.nextDouble() * size.width;
    final y = initial
        ? _rng.nextDouble() * size.height
        : -(radius * 2.5 + _rng.nextDouble() * 18.0);

    return _SnowFlake(
      x: x,
      y: y,
      layer: layer,
      radius: radius,
      opacity: opacity,
      fallSpeed: fallSpeed,
      driftSpeed: driftSpeed,
      swayAmp: swayAmp,
      swayFreq: swayFreq,
      swayPhase: _rng.nextDouble() * math.pi * 2.0,
      isCrystal: isCrystal,
      rot: _rng.nextDouble() * math.pi,
      rotSpeed: (_rng.nextBool() ? 1.0 : -1.0) * (0.28 + _rng.nextDouble() * 0.45),
      coolTint: _rng.nextDouble() < 0.42,
    );
  }

  void step(double dt) {
    if (_size.width <= 0 || _size.height <= 0 || flakes.isEmpty) return;
    _time += dt;
    final w = _size.width;
    final h = _size.height;
    final breeze = math.sin(_time * 0.22) * 5.0;

    for (final f in flakes) {
      final margin = f.radius * 2.4 + 12.0;
      f.y += f.fallSpeed * dt;
      final swayVel =
          math.cos(_time * f.swayFreq + f.swayPhase) * f.swayAmp * f.swayFreq;
      f.x += (f.driftSpeed + breeze * (0.35 + f.layer * 0.3) + swayVel * 0.38) *
          dt;

      if (f.isCrystal) {
        f.rot += f.rotSpeed * dt;
      }

      if (f.y > h + margin) {
        f.y = -margin - _rng.nextDouble() * 12.0;
        f.x = _rng.nextDouble() * w;
        f.swayPhase = _rng.nextDouble() * math.pi * 2.0;
      }
      if (f.x < -margin) {
        f.x = w + margin;
      } else if (f.x > w + margin) {
        f.x = -margin;
      }
    }
  }
}

class _SnowPainter extends CustomPainter {
  _SnowPainter({
    required this.field,
    required Listenable repaint,
    required this.isDark,
    required this.reduced,
  }) : super(repaint: repaint);

  final _SnowField field;
  final bool isDark;
  final bool reduced;

  final Paint _fillPaint = Paint()..isAntiAlias = true;
  final Paint _strokePaint = Paint()
    ..isAntiAlias = true
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  static const Color _darkPure = Color(0xFFFFFFFF);
  static const Color _darkIce = Color(0xFFDFF4FF);
  static const Color _lightSoft = Color(0xFF9BC5E8);
  static const Color _lightIce = Color(0xFF7CB2DE);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    field.ensureInitialized(size, reduced: reduced);

    for (final f in field.flakes) {
      final baseColor = isDark
          ? (f.coolTint ? _darkIce : _darkPure)
          : (f.coolTint ? _lightIce : _lightSoft);
      final alpha = isDark ? f.opacity : (f.opacity * 1.18).clamp(0.0, 0.72);
      final center = Offset(f.x, f.y);

      if (f.layer == 0) {
        _fillPaint.color = baseColor.withValues(alpha: alpha);
        canvas.drawCircle(center, f.radius, _fillPaint);
      } else if (f.layer == 1) {
        _fillPaint.color = baseColor.withValues(alpha: alpha * 0.28);
        canvas.drawCircle(center, f.radius * 1.42, _fillPaint);
        _fillPaint.color = baseColor.withValues(alpha: alpha);
        canvas.drawCircle(center, f.radius * 0.88, _fillPaint);
      } else if (f.isCrystal) {
        _drawCrystal(canvas, center, f.radius * 1.12, f.rot, baseColor, alpha);
      } else {
        // Near soft-glow flake: velvety 3-ring halo without expensive blur filters
        _fillPaint.color = baseColor.withValues(alpha: alpha * 0.16);
        canvas.drawCircle(center, f.radius * 1.65, _fillPaint);
        _fillPaint.color = baseColor.withValues(alpha: alpha * 0.42);
        canvas.drawCircle(center, f.radius * 1.15, _fillPaint);
        _fillPaint.color = baseColor.withValues(alpha: alpha * 0.92);
        canvas.drawCircle(center, f.radius * 0.72, _fillPaint);
      }
    }
  }

  void _drawCrystal(
    Canvas canvas,
    Offset center,
    double r,
    double rot,
    Color color,
    double alpha,
  ) {
    _fillPaint.color = color.withValues(alpha: alpha * 0.22);
    canvas.drawCircle(center, r * 1.15, _fillPaint);

    _strokePaint
      ..color = color.withValues(alpha: alpha * 0.95)
      ..strokeWidth = 0.95;

    final branchStart = r * 0.56;
    final branchLen = r * 0.34;
    const branchAngle = 0.62;

    for (var i = 0; i < 6; i++) {
      final a = rot + i * (math.pi / 3.0);
      final ca = math.cos(a);
      final sa = math.sin(a);
      final tip = Offset(center.dx + ca * r, center.dy + sa * r);
      canvas.drawLine(center, tip, _strokePaint);

      final bx = center.dx + ca * branchStart;
      final by = center.dy + sa * branchStart;
      final bOrigin = Offset(bx, by);
      canvas.drawLine(
        bOrigin,
        Offset(
          bx + math.cos(a + branchAngle) * branchLen,
          by + math.sin(a + branchAngle) * branchLen,
        ),
        _strokePaint,
      );
      canvas.drawLine(
        bOrigin,
        Offset(
          bx + math.cos(a - branchAngle) * branchLen,
          by + math.sin(a - branchAngle) * branchLen,
        ),
        _strokePaint,
      );
    }

    _fillPaint.color = color.withValues(alpha: alpha);
    canvas.drawCircle(center, 1.15, _fillPaint);
  }

  @override
  bool shouldRepaint(covariant _SnowPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.reduced != reduced;
}
