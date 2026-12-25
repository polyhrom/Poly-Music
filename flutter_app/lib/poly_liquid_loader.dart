// Poly Music — Unified Chromatic Metaball Gooey Loader
// GPU GLSL shader (`shaders/liquid_loader.frag`) with crisp software CustomPainter
// fallback for widget tests and determinate progress support (`value != null`).
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;

import 'ambient_pulse.dart' show AmbientPulse;

class _LiquidLoaderShaderCache {
  _LiquidLoaderShaderCache._();

  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram?>? _loading;

  static ui.FragmentProgram? get program => _program;

  static Future<ui.FragmentProgram?> ensureLoaded() {
    if (_program != null) return Future.value(_program);
    if (AmbientPulse.isWidgetTest) return Future.value(null);
    return _loading ??=
        ui.FragmentProgram.fromAsset('shaders/liquid_loader.frag')
            .then<ui.FragmentProgram?>((p) {
      _program = p;
      return p;
    }).catchError((_) => null);
  }
}

/// Drop-in replacement for [CircularProgressIndicator] across Poly Music.
/// - When [value] is `null`, renders the 6-droplet chromatic metaball gooey loader.
/// - When [value] is provided (0.0..1.0), renders a crisp matching chromatic arc.
class PolyLiquidLoader extends StatefulWidget {
  const PolyLiquidLoader({
    super.key,
    this.size,
    this.value,
    this.color,
    this.strokeWidth = 2.4,
    this.backgroundColor,
    this.semanticsLabel,
  });

  /// Logical square dimension; defaults to matching layout constraints or `34.0`.
  final double? size;

  /// Optional determinate progress `0.0..1.0`. Null = indeterminate metaball animation.
  final double? value;

  /// Optional core tint override (e.g. inside solid buttons). Null = auto Dark/Light.
  final Color? color;

  /// Stroke width used only in determinate (`value != null`) mode.
  final double strokeWidth;

  /// Optional track background color in determinate mode.
  final Color? backgroundColor;

  final String? semanticsLabel;

  @override
  State<PolyLiquidLoader> createState() => _PolyLiquidLoaderState();
}

class _PolyLiquidLoaderState extends State<PolyLiquidLoader>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  double _timeSec = 0.0;
  Duration? _lastElapsed;
  ui.FragmentShader? _shader;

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
    _initShader(_LiquidLoaderShaderCache.program);
    if (_shader == null && !AmbientPulse.isWidgetTest) {
      _LiquidLoaderShaderCache.ensureLoaded().then((p) {
        if (mounted && p != null && _shader == null) {
          setState(() => _initShader(p));
        }
      });
    }
    _ticker = createTicker(_onTick);
    if (widget.value == null && !AmbientPulse.isWidgetTest) {
      _ticker.start();
    }
  }

  @override
  void didUpdateWidget(covariant PolyLiquidLoader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value == null && !_ticker.isActive && !AmbientPulse.isWidgetTest) {
      _lastElapsed = null;
      _ticker.start();
    } else if (widget.value != null && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    final prev = _lastElapsed;
    _lastElapsed = elapsed;
    if (prev == null) return;
    final dt = ((elapsed - prev).inMicroseconds / 1e6).clamp(0.0, 0.05);
    setState(() {
      _timeSec = (_timeSec + dt) % 4000.0;
    });
  }

  @override
  void dispose() {
    _ticker.dispose();
    final s = _shader;
    _shader = null;
    if (s != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => s.dispose());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final body = LayoutBuilder(
      builder: (context, constraints) {
        final maxSide = math.min(
          constraints.hasBoundedWidth ? constraints.maxWidth : 34.0,
          constraints.hasBoundedHeight ? constraints.maxHeight : 34.0,
        );
        final dim = widget.size ?? (maxSide.isFinite && maxSide > 0 ? maxSide : 34.0);
        // Pad canvas slightly so outer chromatic halo never clips at tight 16-22px sizes.
        return SizedBox.square(
          dimension: dim,
          child: RepaintBoundary(
            child: CustomPaint(
              size: Size.square(dim),
              painter: widget.value != null
                  ? _DeterminateChromaticPainter(
                      value: widget.value!.clamp(0.0, 1.0),
                      isDark: isDark,
                      color: widget.color,
                      backgroundColor: widget.backgroundColor,
                      strokeWidth: widget.strokeWidth,
                    )
                  : _MetaballLoaderPainter(
                      shader: _shader,
                      timeSec: _timeSec,
                      isDark: isDark,
                      tint: widget.color,
                    ),
            ),
          ),
        );
      },
    );

    if (widget.semanticsLabel != null) {
      return Semantics(label: widget.semanticsLabel, child: body);
    }
    return body;
  }
}

class _MetaballLoaderPainter extends CustomPainter {
  const _MetaballLoaderPainter({
    required this.shader,
    required this.timeSec,
    required this.isDark,
    required this.tint,
  });

  final ui.FragmentShader? shader;
  final double timeSec;
  final bool isDark;
  final Color? tint;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final s = shader;
    if (s != null) {
      s
        ..setFloat(0, size.width)
        ..setFloat(1, size.height)
        ..setFloat(2, timeSec)
        ..setFloat(3, isDark ? 0.0 : 1.0);
      if (tint != null) {
        s
          ..setFloat(4, tint!.r)
          ..setFloat(5, tint!.g)
          ..setFloat(6, tint!.b);
      } else {
        s
          ..setFloat(4, -1.0)
          ..setFloat(5, 0.0)
          ..setFloat(6, 0.0);
      }
      canvas.drawRect(Offset.zero & size, Paint()..shader = s);
      return;
    }

    // Crisp software fallback (headless tests / no shader support)
    final dim = math.min(size.width, size.height);
    final cx = size.width / 2.0;
    final cy = size.height / 2.0;
    final orbitR = dim * 0.295;
    final cycle = (timeSec / 4.0) * math.pi * 2.0;
    final rawFuse = 0.5 - 0.5 * math.cos(cycle);
    final fuse = rawFuse * rawFuse * (3.0 - 2.0 * rawFuse);
    final spread = 1.0 - fuse * 0.50;
    final baseSpin = 1.727876 + timeSec * 1.45;

    const radii = [0.114, 0.092, 0.077, 0.064, 0.053, 0.043];
    const slots = [0.0, 1.08, 2.04, 2.94, 3.76, 4.50];

    final coreColor =
        tint ?? (isDark ? const Color(0xFFF6F6F8) : const Color(0xFF090A0E));
    final rimPaint = Paint()
      ..color = const Color(0xFF1A8CFF).withValues(alpha: 0.78)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, (dim * 0.032).clamp(0.8, 2.6));
    final corePaint = Paint()..color = coreColor;

    for (var i = 0; i < 6; i++) {
      final catchup = math.sin(cycle - i * 0.22) * 0.14 * (i / 5.0);
      final ang = baseSpin - slots[i] * spread + catchup;
      final center = Offset(cx + math.cos(ang) * orbitR, cy + math.sin(ang) * orbitR);
      final r = dim * radii[i] * (1.0 + 0.08 * fuse);
      canvas.drawCircle(center, r * 1.12, rimPaint);
    }
    for (var i = 0; i < 6; i++) {
      final catchup = math.sin(cycle - i * 0.22) * 0.14 * (i / 5.0);
      final ang = baseSpin - slots[i] * spread + catchup;
      final center = Offset(cx + math.cos(ang) * orbitR, cy + math.sin(ang) * orbitR);
      final r = dim * radii[i] * (1.0 + 0.08 * fuse);
      canvas.drawCircle(center, r, corePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _MetaballLoaderPainter oldDelegate) =>
      oldDelegate.timeSec != timeSec ||
      oldDelegate.isDark != isDark ||
      oldDelegate.tint != tint ||
      oldDelegate.shader != shader;
}

class _DeterminateChromaticPainter extends CustomPainter {
  const _DeterminateChromaticPainter({
    required this.value,
    required this.isDark,
    required this.color,
    required this.backgroundColor,
    required this.strokeWidth,
  });

  final double value;
  final bool isDark;
  final Color? color;
  final Color? backgroundColor;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final dim = math.min(size.width, size.height);
    if (dim <= 0) return;
    final sw = strokeWidth.clamp(1.6, math.max(1.6, dim * 0.18)).toDouble();
    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: dim - sw,
      height: dim - sw,
    );
    final ink = color ?? (isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214));
    final track = backgroundColor ?? ink.withValues(alpha: isDark ? 0.14 : 0.12);

    canvas.drawArc(
      rect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..color = track
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw,
    );
    if (value <= 0.001) return;
    final sweep = value * math.pi * 2;
    // Subtle chromatic cyan halo under the active arc
    canvas.drawArc(
      rect,
      -math.pi / 2,
      sweep,
      false,
      Paint()
        ..color = const Color(0xFF28B8FF).withValues(alpha: 0.48)
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw + 1.6
        ..strokeCap = StrokeCap.round
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.2),
    );
    canvas.drawArc(
      rect,
      -math.pi / 2,
      sweep,
      false,
      Paint()
        ..color = ink
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _DeterminateChromaticPainter oldDelegate) =>
      oldDelegate.value != value ||
      oldDelegate.isDark != isDark ||
      oldDelegate.color != color ||
      oldDelegate.backgroundColor != backgroundColor ||
      oldDelegate.strokeWidth != strokeWidth;
}
