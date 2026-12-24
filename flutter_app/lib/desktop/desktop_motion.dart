import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../ambient_pulse.dart' show AmbientPulse;
import '../anim_settings.dart'
    show AnimationQuality, animQuality, isAnimationsOff, isReducedMotion;
import '../app_gradient.dart'
    show appGradient, isNeutralGradientColor, resolveGradientBackdropPalette;
import '../art.dart' show SoftBlurredCover;
import '../main.dart' show peekAmbientCoverGlow, resolveAmbientCoverGlow;
import 'desktop_theme_tokens.dart' show DesktopTokens;

/// Keep mouse dragging local to shelves so text selection elsewhere still works.
class DesktopCarousel extends StatelessWidget {
  const DesktopCarousel({super.key, required this.height, required this.child});

  final double height;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final behavior = ScrollConfiguration.of(context);
    return SizedBox(
      height: height,
      child: ScrollConfiguration(
        behavior: behavior.copyWith(
          dragDevices: {
            ...behavior.dragDevices,
            PointerDeviceKind.mouse,
            PointerDeviceKind.trackpad,
          },
        ),
        child: child,
      ),
    );
  }
}

/// Zero-`saveLayer` cascade entrance: pairs GPU [FadeTransition] and pixel-exact
/// [Transform] during entrance, keeping a permanent widget chain and `>= 0.04`
/// minimum opacity so items are always hit-testable and never deactivate inner
/// [InkWell] recognizers on completion (`0%` idle GPU once controller stops).
class DesktopCascadeItem extends StatefulWidget {
  const DesktopCascadeItem({
    super.key,
    required this.index,
    required this.child,
    this.slideOffset = 14.0,
    this.direction = 1,
    this.duration = const Duration(milliseconds: 260),
  });

  final int index;
  final Widget child;
  final double slideOffset;
  final int direction;
  final Duration duration;

  @override
  State<DesktopCascadeItem> createState() => _DesktopCascadeItemState();
}

class _DesktopCascadeItemState extends State<DesktopCascadeItem>
    with SingleTickerProviderStateMixin {
  static const Curve _curve = Cubic(0.16, 1.0, 0.3, 1.0);
  static final Stopwatch _bootClock = Stopwatch()..start();

  late final AnimationController _ctrl;
  late final CurvedAnimation _progress;
  late final CurvedAnimation _opacityCurve;
  late final Animation<double> _opacity;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    final delayMs = widget.index.clamp(0, 7) * 14;
    final baseMs = math.min(widget.duration.inMilliseconds, 180);
    final totalDuration = Duration(milliseconds: baseMs + delayMs);
    final totalMs = totalDuration.inMilliseconds;
    final beginFrac = totalMs > 0 ? (delayMs / totalMs).clamp(0.0, 1.0) : 0.0;
    _ctrl = AnimationController(
      vsync: this,
      duration: totalDuration,
    );
    _progress = CurvedAnimation(
      parent: _ctrl,
      curve: Interval(beginFrac, 1.0, curve: _curve),
    );
    _opacityCurve = CurvedAnimation(
      parent: _ctrl,
      curve: Interval(beginFrac, 1.0, curve: Curves.easeOutCubic),
    );
    _opacity = Tween<double>(begin: 0.78, end: 1.0).animate(_opacityCurve);
    animQuality.addListener(_onAnimQualityChanged);
  }

  void _onAnimQualityChanged() {
    if (!mounted) return;
    if (isReducedMotion && !_ctrl.isCompleted) {
      _ctrl.value = 1.0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final coldBoot = _bootClock.elapsedMilliseconds < 2200;
    final skip = coldBoot ||
        !TickerMode.valuesOf(context).enabled ||
        MediaQuery.disableAnimationsOf(context) ||
        isReducedMotion ||
        DesktopViewTransition.isRapidSwitch;
    if (!_started) {
      _started = true;
      if (skip) {
        _ctrl.value = 1.0;
      } else {
        _ctrl.forward();
      }
      return;
    }
    if (skip && !_ctrl.isCompleted) {
      _ctrl.value = 1.0;
    } else if (!skip && !_ctrl.isCompleted && !_ctrl.isAnimating) {
      _ctrl.forward();
    }
  }

  @override
  void dispose() {
    animQuality.removeListener(_onAnimQualityChanged);
    _progress.dispose();
    _opacityCurve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _opacity,
      child: AnimatedBuilder(
        animation: _progress,
        builder: (context, child) {
          final t = _progress.value;
          final matrix = (1.0 - t).abs() < 0.0005
              ? Matrix4.identity()
              : (Matrix4.identity()
                ..translateByDouble(
                  0.0,
                  widget.slideOffset * widget.direction * (1.0 - t),
                  0.0,
                  1.0,
                )
                ..scaleByDouble(
                  0.988 + 0.012 * t,
                  0.988 + 0.012 * t,
                  1.0,
                  1.0,
                ));
          return Transform(
            alignment: Alignment.center,
            transform: matrix,
            child: child,
          );
        },
        child: widget.child,
      ),
    );
  }
}

/// Fast zero-ghost single-child directional view transition (`115ms`, no stacked
/// transparent outgoing screens during rapid clicks, `0%` idle GPU).
class DesktopViewTransition extends StatefulWidget {
  const DesktopViewTransition({
    super.key,
    required this.viewKey,
    required this.child,
    this.orderIndex = 0,
    this.duration = const Duration(milliseconds: 115),
  });

  static final Stopwatch _switchClock = Stopwatch()..start();
  static int _lastSwitchMs = -10000;
  static bool _rapidBurst = false;

  /// `true` briefly while the user is rapidly clicking across sidebar tabs so
  /// child [DesktopCascadeItem] widgets skip stagger delays and avoid double-fade
  /// dark flashes.
  static bool get isRapidSwitch =>
      _rapidBurst && (_switchClock.elapsedMilliseconds - _lastSwitchMs) < 360;

  @visibleForTesting
  static void resetRapidSwitchState() {
    _lastSwitchMs = -10000;
    _rapidBurst = false;
  }

  final Object viewKey;
  final Widget child;
  final int orderIndex;
  final Duration duration;

  @override
  State<DesktopViewTransition> createState() => _DesktopViewTransitionState();
}

class _DesktopViewTransitionState extends State<DesktopViewTransition>
    with SingleTickerProviderStateMixin {
  static const Curve _slideCurveType = Cubic(0.16, 1.0, 0.3, 1.0);

  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 115),
    value: 1.0,
  );
  late final CurvedAnimation _opacityCurve = CurvedAnimation(
    parent: _ctrl,
    curve: Curves.easeOutCubic,
  );
  late final CurvedAnimation _slideCurve = CurvedAnimation(
    parent: _ctrl,
    curve: _slideCurveType,
  );
  late Animation<double> _opacity =
      Tween<double>(begin: 0.78, end: 1.0).animate(_opacityCurve);
  int _dir = 1;
  double _slideDistance = 6.0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_ctrl.isCompleted &&
        (isAnimationsOff ||
            MediaQuery.disableAnimationsOf(context) ||
            !TickerMode.valuesOf(context).enabled)) {
      _ctrl.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant DesktopViewTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.viewKey != oldWidget.viewKey) {
      final nowMs = DesktopViewTransition._switchClock.elapsedMilliseconds;
      final isRapid = (nowMs - DesktopViewTransition._lastSwitchMs) < 320;
      DesktopViewTransition._lastSwitchMs = nowMs;
      DesktopViewTransition._rapidBurst = isRapid;
      _dir = widget.orderIndex >= oldWidget.orderIndex ? 1 : -1;
      final skip = isAnimationsOff ||
          MediaQuery.disableAnimationsOf(context) ||
          !TickerMode.valuesOf(context).enabled;
      if (skip) {
        _ctrl.value = 1.0;
      } else {
        _slideDistance = isRapid ? 3.0 : 6.0;
        _opacity = Tween<double>(
          begin: isRapid ? 0.88 : 0.78,
          end: 1.0,
        ).animate(_opacityCurve);
        final targetMs = isReducedMotion
            ? 65
            : isRapid
                ? 70
                : math.min(widget.duration.inMilliseconds, 115).clamp(40, 115);
        _ctrl.duration = Duration(milliseconds: targetMs);
        _ctrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _opacityCurve.dispose();
    _slideCurve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  Key _resolveKey() => widget.viewKey is Key
      ? widget.viewKey as Key
      : ValueKey<Object>(widget.viewKey);

  @override
  Widget build(BuildContext context) {
    final resolvedKey = _resolveKey();
    final keyed = KeyedSubtree(
      key: resolvedKey,
      child: RepaintBoundary(
        child: Material(
          type: MaterialType.transparency,
          child: widget.child,
        ),
      ),
    );
    return FadeTransition(
      opacity: _opacity,
      child: AnimatedBuilder(
        animation: _slideCurve,
        builder: (context, ch) {
          final t = _slideCurve.value;
          final matrix = isReducedMotion || (1.0 - t).abs() < 0.0005
              ? Matrix4.identity()
              : (Matrix4.identity()
                ..translateByDouble(
                  0.0,
                  _slideDistance * _dir * (1.0 - t),
                  0.0,
                  1.0,
                ));
          return Transform(transform: matrix, child: ch);
        },
        child: keyed,
      ),
    );
  }
}

/// Fast zero-ghost single-child horizontal slide + fade for tabbed desktop
/// sub-views (`135ms`, clipped, respects reduced/off motion, `0%` idle GPU).
class DesktopHorizontalTabTransition extends StatefulWidget {
  const DesktopHorizontalTabTransition({
    super.key,
    required this.tabIndex,
    required this.child,
    this.duration = const Duration(milliseconds: 135),
    this.slidePx = 12.0,
  });

  final int tabIndex;
  final Widget child;
  final Duration duration;
  final double slidePx;

  @override
  State<DesktopHorizontalTabTransition> createState() =>
      _DesktopHorizontalTabTransitionState();
}

class _DesktopHorizontalTabTransitionState
    extends State<DesktopHorizontalTabTransition>
    with SingleTickerProviderStateMixin {
  static const Curve _slideCurveType = Cubic(0.16, 1.0, 0.3, 1.0);

  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 135),
    value: 1.0,
  );
  late final CurvedAnimation _opacityCurve = CurvedAnimation(
    parent: _ctrl,
    curve: Curves.easeOutCubic,
  );
  late final CurvedAnimation _slideCurve = CurvedAnimation(
    parent: _ctrl,
    curve: _slideCurveType,
  );
  late final Animation<double> _opacity =
      Tween<double>(begin: 0.04, end: 1.0).animate(_opacityCurve);
  int _dir = 1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_ctrl.isCompleted &&
        (isAnimationsOff ||
            MediaQuery.disableAnimationsOf(context) ||
            !TickerMode.valuesOf(context).enabled)) {
      _ctrl.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant DesktopHorizontalTabTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.tabIndex != oldWidget.tabIndex) {
      _dir = widget.tabIndex >= oldWidget.tabIndex ? 1 : -1;
      final skip = isAnimationsOff ||
          MediaQuery.disableAnimationsOf(context) ||
          !TickerMode.valuesOf(context).enabled;
      if (skip) {
        _ctrl.value = 1.0;
      } else {
        final targetMs = isReducedMotion
            ? 75
            : math.min(widget.duration.inMilliseconds, 135).clamp(40, 135);
        _ctrl.duration = Duration(milliseconds: targetMs);
        _ctrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _opacityCurve.dispose();
    _slideCurve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final keyed = KeyedSubtree(
      key: ValueKey<int>(widget.tabIndex),
      child: RepaintBoundary(child: widget.child),
    );
    return FadeTransition(
      opacity: _opacity,
      child: AnimatedBuilder(
        animation: _slideCurve,
        builder: (context, ch) {
          final t = _slideCurve.value;
          final dx = isReducedMotion
              ? 0.0
              : math.min(widget.slidePx, 12.0) * _dir * (1.0 - t);
          final sliding = dx.abs() >= 0.01;
          return ClipRect(
            clipBehavior: sliding ? Clip.hardEdge : Clip.none,
            child: Transform(
              transform: !sliding
                  ? Matrix4.identity()
                  : (Matrix4.identity()..translateByDouble(dx, 0.0, 0.0, 1.0)),
              child: ch,
            ),
          );
        },
        child: keyed,
      ),
    );
  }
}

/// Tactile press scale and optional hover lift using finite GPU transforms
/// (`0%` idle cost; keeps a permanent [Transform] + keyed child subtree so
/// multi-frame clicks never deactivate inner [InkWell] gesture recognizers).
class DesktopTapScale extends StatefulWidget {
  const DesktopTapScale({
    super.key,
    required this.child,
    this.pressedScale = 0.95,
    this.hoverScale = 1.0,
    this.hoverLiftY = 0.0,
    this.enabled = true,
  });

  final Widget child;
  final double pressedScale;
  final double hoverScale;
  final double hoverLiftY;
  final bool enabled;

  @override
  State<DesktopTapScale> createState() => _DesktopTapScaleState();
}

class _DesktopTapScaleState extends State<DesktopTapScale>
    with SingleTickerProviderStateMixin {
  final GlobalKey _childKey = GlobalKey();
  bool _hovered = false;
  bool _pressed = false;
  Offset? _downPos;
  double _fromScale = 1.0;
  double _toScale = 1.0;
  double _fromLiftY = 0.0;
  double _toLiftY = 0.0;

  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 140),
    value: 1.0,
  );

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _animateTo({required bool reduced, required bool off}) {
    final nextScale = _pressed
        ? widget.pressedScale
        : (!reduced && _hovered ? widget.hoverScale : 1.0);
    final nextLiftY = (!reduced && _hovered && !_pressed)
        ? widget.hoverLiftY
        : 0.0;
    if ((nextScale - _toScale).abs() < 0.0005 &&
        (nextLiftY - _toLiftY).abs() < 0.05) {
      return;
    }
    final t = Curves.easeOutCubic.transform(_ctrl.value);
    _fromScale = ui.lerpDouble(_fromScale, _toScale, t) ?? _toScale;
    _fromLiftY = ui.lerpDouble(_fromLiftY, _toLiftY, t) ?? _toLiftY;
    _toScale = nextScale;
    _toLiftY = nextLiftY;
    if (off) {
      _fromScale = _toScale;
      _fromLiftY = _toLiftY;
      _ctrl.value = 1.0;
      return;
    }
    _ctrl.duration = Duration(
      milliseconds: reduced ? 90 : (_pressed ? 95 : 145),
    );
    _ctrl.forward(from: 0.0);
  }

  @override
  Widget build(BuildContext context) {
    final keyedChild = KeyedSubtree(key: _childKey, child: widget.child);
    return ValueListenableBuilder<AnimationQuality>(
      valueListenable: animQuality,
      builder: (context, q, _) {
        final off = !widget.enabled ||
            q == AnimationQuality.off ||
            MediaQuery.disableAnimationsOf(context);
        if (off) {
          return keyedChild;
        }
        final reduced = q == AnimationQuality.reduced;
        final needsHoverRegion =
            !reduced && (widget.hoverScale != 1.0 || widget.hoverLiftY != 0.0);

        final transformed = AnimatedBuilder(
          animation: _ctrl,
          builder: (_, child) {
            final t = Curves.easeOutCubic.transform(_ctrl.value);
            final scale = ui.lerpDouble(_fromScale, _toScale, t) ?? 1.0;
            final liftY = ui.lerpDouble(_fromLiftY, _toLiftY, t) ?? 0.0;
            final Matrix4 matrix;
            if ((scale - 1.0).abs() < 0.0005 && liftY.abs() < 0.05) {
              matrix = Matrix4.identity();
            } else {
              matrix = Matrix4.identity()
                ..translateByDouble(0.0, liftY, 0.0, 1.0)
                ..scaleByDouble(scale, scale, 1.0, 1.0);
            }
            return Transform(
              transform: matrix,
              alignment: Alignment.center,
              child: child,
            );
          },
          child: keyedChild,
        );

        final listener = Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (e) {
            _downPos = e.position;
            if (_pressed) return;
            _pressed = true;
            _animateTo(reduced: reduced, off: off);
          },
          onPointerMove: (e) {
            if (!_pressed) return;
            final origin = _downPos;
            if (origin != null && (e.position - origin).distance > 8.0) {
              _pressed = false;
              _downPos = null;
              _animateTo(reduced: reduced, off: off);
            }
          },
          onPointerUp: (_) {
            _downPos = null;
            if (!_pressed) return;
            _pressed = false;
            _animateTo(reduced: reduced, off: off);
          },
          onPointerCancel: (_) {
            _downPos = null;
            if (!_pressed) return;
            _pressed = false;
            _animateTo(reduced: reduced, off: off);
          },
          child: transformed,
        );

        if (!needsHoverRegion) {
          return listener;
        }
        return MouseRegion(
          opaque: false,
          onEnter: (_) {
            if (_hovered || DesktopSmoothScrollWrapper.isScrolling) return;
            _hovered = true;
            _animateTo(reduced: reduced, off: off);
          },
          onExit: (_) {
            if (!_hovered && !_pressed) return;
            _hovered = false;
            _pressed = false;
            _downPos = null;
            _animateTo(reduced: reduced, off: off);
          },
          child: listener,
        );
      },
    );
  }
}

/// Liquid spring-driven active capsule indicator behind left sidebar nav pills.
class DesktopNavGlider extends StatefulWidget {
  const DesktopNavGlider({
    super.key,
    required this.activeKey,
    required this.child,
    this.color,
    this.borderRadius = 999.0,
  });

  final GlobalKey? activeKey;
  final Widget child;
  final Color? color;
  final double borderRadius;

  @override
  State<DesktopNavGlider> createState() => _DesktopNavGliderState();
}

class _DesktopNavGliderState extends State<DesktopNavGlider>
    with SingleTickerProviderStateMixin {
  static final SpringDescription _spring = SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 680.0,
    ratio: 1.0,
  );

  final GlobalKey _stackKey = GlobalKey();
  final ValueNotifier<int> _pillVersion = ValueNotifier<int>(0);
  late final AnimationController _ctrl = AnimationController.unbounded(
    vsync: this,
    value: 1.0,
  );
  late final Listenable _repaint = Listenable.merge([_ctrl, _pillVersion]);

  Rect? _fromRect;
  Rect? _toRect;
  bool _hasInit = false;
  bool _measureScheduled = false;

  @override
  void initState() {
    super.initState();
    _ctrl.addStatusListener(_onCtrlStatus);
    _scheduleMeasure(instant: true);
  }

  void _onCtrlStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      _ctrl.stop();
      _ctrl.value = 1.0;
      if (_toRect != null) {
        _fromRect = _toRect;
      }
      _pillVersion.value++;
    }
  }

  @override
  void didUpdateWidget(covariant DesktopNavGlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeKey != widget.activeKey ||
        !_hasInit ||
        _toRect == null) {
      if (mounted && _hasInit && _toRect != null) {
        _measureTarget(instant: false);
      }
      _scheduleMeasure(instant: false);
    }
  }

  @override
  void dispose() {
    _ctrl.removeStatusListener(_onCtrlStatus);
    _pillVersion.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  void _scheduleMeasure({required bool instant}) {
    if (_measureScheduled) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted) return;
      _measureTarget(instant: instant);
    });
  }

  Rect? _currentAnimatedRect() {
    final from = _fromRect;
    final to = _toRect;
    if (from == null || to == null) return to;
    return Rect.lerp(from, to, _ctrl.value.clamp(-0.35, 1.35));
  }

  void _measureTarget({required bool instant}) {
    final stackObj = _stackKey.currentContext?.findRenderObject();
    final targetObj = widget.activeKey?.currentContext?.findRenderObject();
    if (stackObj is! RenderBox ||
        targetObj is! RenderBox ||
        !stackObj.attached ||
        !targetObj.attached ||
        !stackObj.hasSize ||
        !targetObj.hasSize) {
      if (_toRect != null) {
        _fromRect = null;
        _toRect = null;
        _pillVersion.value++;
      }
      return;
    }

    final offset = targetObj.localToGlobal(Offset.zero, ancestor: stackObj);
    final next = offset & targetObj.size;
    final prev = _toRect;
    if (prev != null &&
        (prev.left - next.left).abs() < 0.5 &&
        (prev.top - next.top).abs() < 0.5 &&
        (prev.width - next.width).abs() < 0.5 &&
        (prev.height - next.height).abs() < 0.5) {
      return;
    }

    final disableAnim = MediaQuery.disableAnimationsOf(context) ||
        isAnimationsOff ||
        !TickerMode.valuesOf(context).enabled;
    if (instant || !_hasInit || disableAnim || prev == null) {
      _hasInit = true;
      _ctrl.stop();
      _ctrl.value = 1.0;
      _fromRect = next;
      _toRect = next;
      _pillVersion.value++;
      return;
    }

    final current = _currentAnimatedRect() ?? prev;
    _fromRect = current;
    _toRect = next;
    _pillVersion.value++;
    if (isReducedMotion) {
      _ctrl.value = 0.0;
      _ctrl.animateTo(
        1.0,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
      );
    } else {
      _ctrl.animateWith(
        SpringSimulation(
          _spring,
          0.0,
          1.0,
          0.0,
          tolerance: const Tolerance(distance: 0.002, velocity: 0.01),
        ),
      );
    }
  }

  Rect? _readLiveTargetRect() {
    final stackObj = _stackKey.currentContext?.findRenderObject();
    final targetObj = widget.activeKey?.currentContext?.findRenderObject();
    if (stackObj is! RenderBox ||
        targetObj is! RenderBox ||
        !stackObj.attached ||
        !targetObj.attached ||
        !stackObj.hasSize ||
        !targetObj.hasSize) {
      return null;
    }
    final offset = targetObj.localToGlobal(Offset.zero, ancestor: stackObj);
    return offset & targetObj.size;
  }

  @override
  Widget build(BuildContext context) {
    final pillColor = widget.color ?? Theme.of(context).colorScheme.primary;
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        _scheduleMeasure(instant: true);
        return false;
      },
      child: SizeChangedLayoutNotifier(
        child: Stack(
          key: _stackKey,
          children: [
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _NavGliderPillPainter(
                      repaintListenable: _repaint,
                      ctrl: _ctrl,
                      fromRectOf: () => _fromRect,
                      toRectOf: () => _toRect,
                      liveTargetRectOf: _readLiveTargetRect,
                      color: pillColor,
                      borderRadius: widget.borderRadius,
                    ),
                  ),
                ),
              ),
            ),
            widget.child,
          ],
        ),
      ),
    );
  }
}

class _NavGliderPillPainter extends CustomPainter {
  _NavGliderPillPainter({
    required Listenable repaintListenable,
    required this.ctrl,
    required this.fromRectOf,
    required this.toRectOf,
    required this.liveTargetRectOf,
    required this.color,
    required this.borderRadius,
  }) : super(repaint: repaintListenable);

  final AnimationController ctrl;
  final Rect? Function() fromRectOf;
  final Rect? Function() toRectOf;
  final Rect? Function() liveTargetRectOf;
  final Color color;
  final double borderRadius;
  final Paint _paint = Paint();

  @override
  void paint(Canvas canvas, Size size) {
    final liveTo = liveTargetRectOf();
    final from = fromRectOf();
    final to = liveTo ?? toRectOf();
    if (to == null || to.isEmpty) return;

    final Rect rect;
    if (!ctrl.isAnimating || from == null) {
      // Zero-frame-lag tracking during left sidebar drag-resize or layout shifts.
      rect = to;
    } else {
      final t = ctrl.value.clamp(-0.35, 1.35);
      final top = ui.lerpDouble(from.top, to.top, t) ?? to.top;
      final height = ui.lerpDouble(from.height, to.height, t) ?? to.height;
      // Track live horizontal bounds on Frame 0 so resizing mid-glide never clips.
      final left = to.left.clamp(0.0, size.width);
      final maxW = math.max(0.0, size.width - left);
      final width = to.width.clamp(0.0, maxW);
      rect = Rect.fromLTWH(left, top, width, height);
    }
    if (rect.isEmpty) return;

    final dy = from != null ? (to.top - from.top).abs() : 0.0;
    final speed = ctrl.isAnimating ? ctrl.velocity.abs() * dy : 0.0;
    final stretch = (!isReducedMotion && ctrl.isAnimating)
        ? (speed * 0.00018).clamp(0.0, 0.12)
        : 0.0;

    final drawRect = stretch > 0.0005
        ? Rect.fromCenter(
            center: rect.center,
            width: rect.width * (1.0 - stretch * 0.25),
            height: rect.height * (1.0 + stretch),
          )
        : rect;

    _paint.color = color;
    canvas.drawRRect(
      RRect.fromRectAndRadius(drawRect, Radius.circular(borderRadius)),
      _paint,
    );
  }

  @override
  bool shouldRepaint(covariant _NavGliderPillPainter oldDelegate) =>
      oldDelegate.ctrl != ctrl ||
      oldDelegate.color != color ||
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.fromRectOf() != fromRectOf() ||
      oldDelegate.toRectOf() != toRectOf() ||
      oldDelegate.liveTargetRectOf() != liveTargetRectOf();
}

/// Horizontal liquid spring segmented switch matching `.seg` / `#sidetabs` + `#side-seg-glider`.
class DesktopSegGlider extends StatefulWidget {
  const DesktopSegGlider({
    super.key,
    required this.selectedIndex,
    required this.count,
    required this.child,
    this.pillColor,
    this.backgroundColor,
    this.height = 40.0,
    this.padding = 3.0,
  });

  final int selectedIndex;
  final int count;
  final Widget child;
  final Color? pillColor;
  final Color? backgroundColor;
  final double height;
  final double padding;

  @override
  State<DesktopSegGlider> createState() => _DesktopSegGliderState();
}

class _DesktopSegGliderState extends State<DesktopSegGlider>
    with SingleTickerProviderStateMixin {
  static const SpringDescription _spring = SpringDescription(
    mass: 1.0,
    stiffness: 480.0,
    damping: 36.0,
  );

  late final AnimationController _pos = AnimationController.unbounded(
    vsync: this,
    value: widget.selectedIndex.toDouble(),
  );

  @override
  void initState() {
    super.initState();
    _pos.addStatusListener(_onPosStatus);
  }

  void _onPosStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      _pos.stop();
      _pos.value = widget.selectedIndex.toDouble();
    }
  }

  @override
  void didUpdateWidget(covariant DesktopSegGlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex) {
      if (MediaQuery.disableAnimationsOf(context) ||
          isAnimationsOff ||
          !TickerMode.valuesOf(context).enabled) {
        _pos.stop();
        _pos.value = widget.selectedIndex.toDouble();
      } else if (isReducedMotion) {
        _pos.animateTo(
          widget.selectedIndex.toDouble(),
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOutCubic,
        );
      } else {
        _pos.animateWith(
          SpringSimulation(
            _spring,
            _pos.value,
            widget.selectedIndex.toDouble(),
            _pos.velocity,
            tolerance: const Tolerance(distance: 0.002, velocity: 0.01),
          ),
        );
      }
    }
  }

  @override
  void dispose() {
    _pos.removeStatusListener(_onPosStatus);
    _pos.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = widget.backgroundColor ?? cs.surfaceContainerHigh;
    final pill = widget.pillColor ?? cs.primary;
    final pad = widget.padding;
    final n = math.max(1, widget.count);

    return Container(
      height: widget.height,
      padding: EdgeInsets.all(pad),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _SegGliderPillPainter(
                    pos: _pos,
                    count: n,
                    color: pill,
                  ),
                ),
              ),
            ),
          ),
          widget.child,
        ],
      ),
    );
  }
}

class _SegGliderPillPainter extends CustomPainter {
  _SegGliderPillPainter({
    required this.pos,
    required this.count,
    required this.color,
  }) : super(repaint: pos);

  final AnimationController pos;
  final int count;
  final Color color;
  final Paint _paint = Paint();

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || count <= 0) return;
    final segW = size.width / count;
    final segH = size.height;
    final v = pos.value.clamp(0.0, (count - 1).toDouble());
    final stretch = (!isReducedMotion && pos.isAnimating)
        ? (pos.velocity.abs() * 0.015).clamp(0.0, 0.14)
        : 0.0;
    final baseRect = Rect.fromLTWH(v * segW, 0.0, segW, segH);
    final drawRect = stretch > 0.0005
        ? Rect.fromCenter(
            center: baseRect.center,
            width: baseRect.width * (1.0 + stretch),
            height: baseRect.height * (1.0 - stretch * 0.22),
          )
        : baseRect;
    _paint.color = color;
    canvas.drawRRect(
      RRect.fromRectAndRadius(drawRect, Radius.circular(segH * 0.5)),
      _paint,
    );
  }

  @override
  bool shouldRepaint(covariant _SegGliderPillPainter oldDelegate) =>
      oldDelegate.pos != pos ||
      oldDelegate.count != count ||
      oldDelegate.color != color;
}

/// Subtle micro-scale/fill pulse on active sidebar or action icons.
class DesktopLiveIcon extends StatefulWidget {
  const DesktopLiveIcon({
    super.key,
    required this.icon,
    required this.active,
    this.activeIcon,
    this.size = 22,
    this.color,
    this.activeColor,
  });

  final IconData icon;
  final IconData? activeIcon;
  final bool active;
  final double size;
  final Color? color;
  final Color? activeColor;

  @override
  State<DesktopLiveIcon> createState() => _DesktopLiveIconState();
}

class _DesktopLiveIconState extends State<DesktopLiveIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
  );
  late final Animation<double> _scale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(begin: 1.0, end: 1.15)
          .chain(CurveTween(curve: const Cubic(0.22, 1.0, 0.36, 1.0))),
      weight: 45,
    ),
    TweenSequenceItem(
      tween: Tween(begin: 1.15, end: 1.0).chain(CurveTween(curve: Curves.easeOutCubic)),
      weight: 55,
    ),
  ]).animate(_ctrl);

  @override
  void initState() {
    super.initState();
    _ctrl.addStatusListener(_onCtrlStatus);
  }

  void _onCtrlStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      _ctrl.stop();
      _ctrl.value = 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant DesktopLiveIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active || MediaQuery.disableAnimationsOf(context)) {
      if (_ctrl.isAnimating || _ctrl.value != 0.0) {
        _ctrl.stop();
        _ctrl.value = 0.0;
      }
      return;
    }
    if (!oldWidget.active && widget.active) {
      _ctrl.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _ctrl.removeStatusListener(_onCtrlStatus);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final resolvedColor = widget.active
        ? (widget.activeColor ?? cs.onPrimary)
        : (widget.color ?? cs.onSurfaceVariant);
    return ScaleTransition(
      scale: _scale,
      child: Icon(
        widget.active ? (widget.activeIcon ?? widget.icon) : widget.icon,
        size: widget.size,
        color: resolvedColor,
      ),
    );
  }
}

/// Rich browser-style vivid ambient tone for «Яркий градиент (как в браузере)»:
/// preserves lush hue saturation and luminance while still capping blinding whites.
Color vividAmbientTone(
  Color raw, {
  double maxLightness = 0.54,
  double minLightness = 0.34,
}) {
  final opaque = raw.withValues(alpha: 1.0);
  final hsv = HSVColor.fromColor(opaque);
  final hsl = HSLColor.fromColor(opaque);
  if (isNeutralGradientColor(opaque)) {
    final l = hsl.lightness;
    if (l <= 0.14) {
      return HSLColor.fromAHSL(1.0, 0.0, 0.0, 0.10).toColor();
    }
    if (l >= 0.80) {
      return HSLColor.fromAHSL(1.0, 0.0, 0.0, maxLightness).toColor();
    }
    return HSLColor.fromAHSL(
      1.0,
      0.0,
      0.0,
      l.clamp(minLightness, maxLightness),
    ).toColor();
  }
  final chroma = (hsv.saturation * hsv.value).clamp(0.0, 1.0);
  return HSLColor.fromAHSL(
    1.0,
    hsv.hue,
    (chroma * 0.90).clamp(0.28, 0.92),
    hsl.lightness.clamp(minLightness, maxLightness),
  ).toColor();
}

/// Clamps extracted cover/theme colors into deep, eye-safe cinema tones so
/// track changes never flash blinding white or neon hues across large panels.
Color smoothAmbientTone(
  Color raw, {
  double maxLightness = 0.24,
  double minLightness = 0.15,
}) {
  final opaque = raw.withValues(alpha: 1.0);
  final hsv = HSVColor.fromColor(opaque);
  final hsl = HSLColor.fromColor(opaque);
  if (isNeutralGradientColor(opaque)) {
    final l = hsl.lightness;
    if (l <= 0.14) {
      return HSLColor.fromAHSL(1.0, 0.0, 0.0, 0.06).toColor();
    }
    if (l >= 0.80) {
      return HSLColor.fromAHSL(1.0, 0.0, 0.0, math.min(0.42, maxLightness + 0.14)).toColor();
    }
    return HSLColor.fromAHSL(
      1.0,
      0.0,
      0.0,
      l.clamp(0.22, 0.48),
    ).toColor();
  }
  final chroma = (hsv.saturation * hsv.value).clamp(0.0, 1.0);
  return HSLColor.fromAHSL(
    1.0,
    hsv.hue,
    (chroma * 0.46).clamp(0.0, 0.46),
    hsl.lightness.clamp(minLightness, maxLightness),
  ).toColor();
}

/// Interpolates smoothly toward [targetColor] over [duration] (throttled
/// during transitions) and stops completely at `0%` GPU usage once settled.
class DesktopSmoothColorTransition extends StatefulWidget {
  const DesktopSmoothColorTransition({
    super.key,
    required this.targetColor,
    required this.builder,
    this.duration = const Duration(milliseconds: 1400),
    this.curve = Curves.easeInOutCubic,
    this.minFrameIntervalMicros = 66000,
  });

  final Color targetColor;
  final Widget Function(BuildContext context, Color color) builder;
  final Duration duration;
  final Curve curve;
  final int minFrameIntervalMicros;

  @override
  State<DesktopSmoothColorTransition> createState() =>
      _DesktopSmoothColorTransitionState();
}

class _DesktopSmoothColorTransitionState
    extends State<DesktopSmoothColorTransition> {
  late Color _fromColor = widget.targetColor;
  late Color _toColor = widget.targetColor;
  late Color _displayColor = widget.targetColor;
  double _progress = 1.0;

  Color _evaluated() {
    final t = widget.curve.transform(_progress.clamp(0.0, 1.0));
    return Color.lerp(_fromColor, _toColor, t) ?? _toColor;
  }

  void _onPulse() {
    if (!mounted) {
      AmbientPulse.instance.unsubscribe(_onPulse);
      return;
    }
    final durSec = math.max(0.1, widget.duration.inMilliseconds / 1000.0);
    _progress = (_progress + AmbientPulse.instance.lastDtSec / durSec).clamp(0.0, 1.0);
    final next = _progress >= 1.0 ? _toColor : _evaluated();
    if (_progress >= 1.0) {
      _fromColor = _toColor;
      AmbientPulse.instance.unsubscribe(_onPulse);
    }
    if (next != _displayColor) {
      setState(() => _displayColor = next);
    }
  }

  @override
  void didUpdateWidget(covariant DesktopSmoothColorTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.targetColor != _toColor) {
      _fromColor = _displayColor;
      _toColor = widget.targetColor;
      if (AmbientPulse.isWidgetTest ||
          widget.duration == Duration.zero ||
          MediaQuery.disableAnimationsOf(context) ||
          !TickerMode.valuesOf(context).enabled) {
        AmbientPulse.instance.unsubscribe(_onPulse);
        _progress = 1.0;
        _fromColor = _toColor;
        _displayColor = _toColor;
        return;
      }
      _progress = 0.0;
      AmbientPulse.instance.subscribe(_onPulse, highRate: false);
    }
  }

  @override
  void dispose() {
    AmbientPulse.instance.unsubscribe(_onPulse);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _displayColor);
}

/// Full-shell ambient gradient: completely flat solid theme when `mode == 'off'`
/// (or when animations are turned off), and smooth radial glow for `color`,
/// `pinned`, and `track` themes without heavy offscreen blurs.
class DesktopShellBackdrop extends StatefulWidget {
  const DesktopShellBackdrop({
    super.key,
    required this.artworkUrl,
    required this.child,
  });

  final String? artworkUrl;
  final Widget child;

  @override
  State<DesktopShellBackdrop> createState() => _DesktopShellBackdropState();
}

class _DesktopShellBackdropState extends State<DesktopShellBackdrop> {
  String? _activeUrl;
  Color? _extracted;

  @override
  void initState() {
    super.initState();
    appGradient.addListener(_onGradientChanged);
    _syncTrackSampling();
  }

  @override
  void didUpdateWidget(covariant DesktopShellBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.artworkUrl != widget.artworkUrl) {
      _syncTrackSampling();
    }
  }

  @override
  void dispose() {
    appGradient.removeListener(_onGradientChanged);
    super.dispose();
  }

  void _onGradientChanged() {
    if (!mounted) return;
    _syncTrackSampling();
  }

  void _syncTrackSampling() {
    final g = appGradient.value;
    if (g.mode != 'track' && g.mode != 'pinned') {
      _activeUrl = null;
      if (_extracted != null) setState(() => _extracted = null);
      return;
    }
    final targetUrl = g.mode == 'track' ? (widget.artworkUrl ?? g.art) : g.art;
    _resolveColor(targetUrl);
  }

  static bool _canSample(String? url) {
    if (url == null || url.isEmpty) return false;
    return url.startsWith('https://') ||
        url.startsWith('http://') ||
        url.startsWith('file://') ||
        url.startsWith('/avatars/');
  }

  void _publishBackdropColor(Color? next) {
    if (DesktopTokens.activeBackdropColor.value == next) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && DesktopTokens.activeBackdropColor.value != next) {
          DesktopTokens.activeBackdropColor.value = next;
        }
      });
      return;
    }
    DesktopTokens.activeBackdropColor.value = next;
  }

  void _resolveColor(String? url) {
    _activeUrl = url;
    if (!_canSample(url) ||
        WidgetsBinding.instance.runtimeType.toString().contains('Test')) {
      if (_extracted != null) setState(() => _extracted = null);
      _publishBackdropColor(null);
      return;
    }
    final cached = peekAmbientCoverGlow(url);
    if (cached != null) {
      if (_extracted != cached) setState(() => _extracted = cached);
      _publishBackdropColor(cached);
      return;
    }
    resolveAmbientCoverGlow(url!).then((c) {
      final mode = appGradient.value.mode;
      if (!mounted ||
          _activeUrl != url ||
          (mode != 'track' && mode != 'pinned')) {
        return;
      }
      if (c != null && c != _extracted) {
        setState(() => _extracted = c);
      }
      if (c != null) _publishBackdropColor(c);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return AnimatedBuilder(
      animation: Listenable.merge([appGradient, animQuality]),
      builder: (context, _) {
        final grad = appGradient.value;
        final quality = animQuality.value;
        final inactive = grad.mode == 'off' ||
            quality == AnimationQuality.off ||
            (grad.mode == 'color' && grad.color == null) ||
            (grad.mode == 'pinned' && !_canSample(grad.art));
        if (inactive) {
          return ColoredBox(
            color: cs.surface.withValues(alpha: 1.0),
            child: widget.child,
          );
        }

        final vivid = grad.vivid;
        final isCoverMode = grad.mode == 'track' || grad.mode == 'pinned';
        final targetUrl =
            grad.mode == 'track' ? (widget.artworkUrl ?? grad.art) : grad.art;
        final isColorMode = grad.mode == 'color';
        final baseGlowColor = isColorMode
            ? (grad.color ?? cs.primaryContainer)
            : (_extracted ?? cs.primaryContainer);
        final pal = resolveGradientBackdropPalette(
          rawColor: baseGlowColor,
          themeSurface: cs.surface,
          vivid: vivid,
          isColorMode: isColorMode,
          fallbackTertiary: cs.tertiary,
        );
        final primaryLobe = isColorMode
            ? pal.primary
            : (vivid
                ? vividAmbientTone(baseGlowColor)
                : smoothAmbientTone(
                    baseGlowColor,
                    maxLightness: 0.24,
                    minLightness: 0.14,
                  ));
        final secondaryLobe = isColorMode
            ? pal.secondary
            : (vivid
                ? vividAmbientTone(
                    Color.lerp(baseGlowColor, cs.tertiary, 0.42) ?? cs.tertiary,
                    maxLightness: 0.50,
                    minLightness: 0.30,
                  )
                : primaryLobe);
        final reduced = quality == AnimationQuality.reduced;
        final inTest =
            WidgetsBinding.instance.runtimeType.toString().contains('Test');
        final showVividCover =
            vivid && isCoverMode && _canSample(targetUrl) && !inTest;
        final surface = pal.surface;

        return Stack(
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              child: IgnorePointer(
                child: ColoredBox(
                  color: surface,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (showVividCover)
                        Positioned.fill(
                          child: SoftBlurredCover(
                            url: targetUrl!,
                            blurSigma: reduced ? 16.0 : 28.0,
                            opacity: 0.62,
                          ),
                        ),
                      DesktopSmoothColorTransition(
                        targetColor: primaryLobe,
                        duration: reduced
                            ? Duration.zero
                            : const Duration(milliseconds: 650),
                        curve: Curves.easeOutCubic,
                        minFrameIntervalMicros: 33000,
                        builder: (context, glow) {
                          return CustomPaint(
                            painter: _SmoothEllipticalGlowPainter(
                              color: glow,
                              alignment: vivid
                                  ? const Alignment(-0.62, -0.32)
                                  : const Alignment(-0.62, -0.68),
                              radiusX: vivid ? 0.90 : 0.94,
                              radiusY: vivid ? 0.96 : 0.86,
                              opacity: vivid
                                  ? (showVividCover ? 0.44 : 0.72)
                                  : 0.40,
                            ),
                            child: const SizedBox.expand(),
                          );
                        },
                      ),
                      if (vivid)
                        DesktopSmoothColorTransition(
                          targetColor: secondaryLobe,
                          duration: reduced
                              ? Duration.zero
                              : const Duration(milliseconds: 700),
                          curve: Curves.easeOutCubic,
                          minFrameIntervalMicros: 33000,
                          builder: (context, glow2) {
                            return CustomPaint(
                              painter: _SmoothEllipticalGlowPainter(
                                color: glow2,
                                alignment: const Alignment(0.68, -0.56),
                                radiusX: 0.72,
                                radiusY: 0.76,
                                opacity: showVividCover ? 0.24 : 0.46,
                              ),
                              child: const SizedBox.expand(),
                            );
                          },
                        ),
                      if (vivid)
                        CustomPaint(
                          painter: _SmoothEllipticalGlowPainter(
                            color: primaryLobe,
                            alignment: const Alignment(0.26, 0.80),
                            radiusX: 0.78,
                            radiusY: 0.64,
                            opacity: showVividCover ? 0.16 : 0.26,
                          ),
                          child: const SizedBox.expand(),
                        ),
                      if (showVividCover)
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: RadialGradient(
                              center: const Alignment(-0.64, -0.44),
                              radius: 1.50,
                              stops: const [0.0, 0.56, 1.0],
                              colors: [
                                surface.withValues(alpha: 0.16),
                                surface.withValues(alpha: 0.40),
                                surface.withValues(alpha: 0.58),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            widget.child,
          ],
        );
      },
    );
  }
}

Shader _buildEllipticalRadialShader({
  required Size size,
  required Alignment alignment,
  required double radiusX,
  required double radiusY,
  required List<Color> colors,
  required List<double> stops,
  bool clampToBounds = false,
}) {
  if (size.isEmpty || radiusX <= 0.0 || radiusY <= 0.0) {
    return ui.Gradient.radial(
      Offset.zero,
      1.0,
      const [Color(0x00FFFFFF), Color(0x00FFFFFF)],
    );
  }
  final cx = (1.0 + alignment.x) * 0.5 * size.width;
  final cy = (1.0 + alignment.y) * 0.5 * size.height;
  var rx = radiusX * size.width;
  var ry = radiusY * size.height;
  if (clampToBounds) {
    final maxRx = math.min(cx, size.width - cx);
    final maxRy = math.min(cy, size.height - cy);
    if (maxRx <= 0.0 || maxRy <= 0.0) {
      return ui.Gradient.radial(
        Offset.zero,
        1.0,
        const [Color(0x00FFFFFF), Color(0x00FFFFFF)],
      );
    }
    rx = math.min(rx, maxRx);
    ry = math.min(ry, maxRy);
  }
  if (rx <= 0.0 || ry <= 0.0 || !rx.isFinite || !ry.isFinite) {
    return ui.Gradient.radial(
      Offset.zero,
      1.0,
      const [Color(0x00FFFFFF), Color(0x00FFFFFF)],
    );
  }
  final baseR = math.max(rx, ry);
  final m = Matrix4.identity()
    ..translateByDouble(cx, cy, 0.0, 1.0)
    ..scaleByDouble(rx / baseR, ry / baseR, 1.0, 1.0);
  return ui.Gradient.radial(
    Offset.zero,
    baseR,
    colors,
    stops,
    ui.TileMode.clamp,
    m.storage,
  );
}

class _DesktopVignetteScope extends InheritedWidget {
  const _DesktopVignetteScope({required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DesktopVignetteScope>() !=
      null;

  @override
  bool updateShouldNotify(covariant _DesktopVignetteScope oldWidget) => false;
}

/// Elliptical radial glow painted with a `Matrix4`-scaled circular shader and
/// a 5-stop cosine-eased alpha falloff reaching exact `0.000` at the outer edge.
class DesktopSmoothEllipticalGlow extends StatelessWidget {
  const DesktopSmoothEllipticalGlow({
    super.key,
    required this.color,
    this.alignment = Alignment.center,
    this.radiusX = 0.65,
    this.radiusY = 0.75,
    this.opacity = 0.35,
    this.clampToBounds,
  });

  final Color color;
  final Alignment alignment;
  final double radiusX;
  final double radiusY;
  final double opacity;
  final bool? clampToBounds;

  @override
  Widget build(BuildContext context) {
    final clamp = clampToBounds ?? _DesktopVignetteScope.of(context);
    return RepaintBoundary(
      child: IgnorePointer(
        child: CustomPaint(
          painter: _SmoothEllipticalGlowPainter(
            color: color,
            alignment: alignment,
            radiusX: radiusX,
            radiusY: radiusY,
            opacity: opacity,
            clampToBounds: clamp,
          ),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

/// Zero-`saveLayer` borderless ambient glow vignette: bounds descendant
/// elliptical glows strictly inside `Offset.zero & size` without allocating
/// a `ShaderMask` or offscreen FBO.
class DesktopSmoothVignette extends StatelessWidget {
  const DesktopSmoothVignette({
    super.key,
    required this.child,
    this.radiusX = 0.48,
    this.radiusY = 0.48,
  });

  final Widget child;
  final double radiusX;
  final double radiusY;

  @override
  Widget build(BuildContext context) {
    return _DesktopVignetteScope(
      child: child,
    );
  }
}

class _SmoothEllipticalGlowPainter extends CustomPainter {
  const _SmoothEllipticalGlowPainter({
    required this.color,
    required this.alignment,
    required this.radiusX,
    required this.radiusY,
    required this.opacity,
    this.clampToBounds = false,
  });

  final Color color;
  final Alignment alignment;
  final double radiusX;
  final double radiusY;
  final double opacity;
  final bool clampToBounds;

  static const List<double> _defaultStops = [0.0, 0.25, 0.52, 0.78, 1.0];
  static const List<double> _defaultAlphaFactors = [1.0, 0.65, 0.28, 0.06, 0.0];

  static final List<((Size, int, Alignment, double, double, double, bool), ui.Shader)>
      _shaderCache = [];

  @override
  void paint(Canvas canvas, Size size) {
    final a = opacity.clamp(0.0, 1.0);
    if (size.isEmpty || a <= 0.0 || radiusX <= 0.0 || radiusY <= 0.0) {
      return;
    }
    final key = (
      size,
      color.toARGB32(),
      alignment,
      radiusX,
      radiusY,
      a,
      clampToBounds,
    );
    ui.Shader? cached;
    for (var i = _shaderCache.length - 1; i >= 0; i--) {
      if (_shaderCache[i].$1 == key) {
        final hit = _shaderCache.removeAt(i);
        _shaderCache.add(hit);
        cached = hit.$2;
        break;
      }
    }
    final shader = cached ??
        _buildEllipticalRadialShader(
          size: size,
          alignment: alignment,
          radiusX: radiusX,
          radiusY: radiusY,
          colors: [
            for (final f in _defaultAlphaFactors)
              color.withValues(alpha: f == 0.0 ? 0.0 : a * f),
          ],
          stops: _defaultStops,
          clampToBounds: clampToBounds,
        );
    if (cached == null) {
      if (_shaderCache.length >= 12) {
        _shaderCache.removeAt(0);
      }
      _shaderCache.add((key, shader));
    }
    canvas.drawRect(
      Offset.zero & size,
      Paint()..shader = shader,
    );
  }

  @override
  bool shouldRepaint(covariant _SmoothEllipticalGlowPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.alignment != alignment ||
      oldDelegate.radiusX != radiusX ||
      oldDelegate.radiusY != radiusY ||
      oldDelegate.opacity != opacity ||
      oldDelegate.clampToBounds != clampToBounds;
}

/// Crisp outline sidebar toggle icon (no heavy solid block fill).
class SidebarToggleIcon extends StatelessWidget {
  const SidebarToggleIcon({
    super.key,
    required this.isLeft,
    required this.isOpen,
    required this.color,
    this.size = 18.0,
  });

  final bool isLeft;
  final bool isOpen;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _SidebarToggleIconPainter(
        isLeft: isLeft,
        isOpen: isOpen,
        color: color,
      ),
    );
  }
}

class _SidebarToggleIconPainter extends CustomPainter {
  const _SidebarToggleIconPainter({
    required this.isLeft,
    required this.isOpen,
    required this.color,
  });

  final bool isLeft;
  final bool isOpen;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = (size.height * 0.78).roundToDouble();
    final top = (size.height - h) * 0.5;
    final rect = Rect.fromLTWH(0.75, top + 0.75, w - 1.5, h - 1.5);
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(3.6));

    final splitX = isLeft
        ? rect.left + rect.width * 0.36
        : rect.left + rect.width * 0.64;

    if (isOpen) {
      final paneRect = isLeft
          ? Rect.fromLTRB(rect.left, rect.top, splitX, rect.bottom)
          : Rect.fromLTRB(splitX, rect.top, rect.right, rect.bottom);
      canvas.save();
      canvas.clipRRect(rrect);
      canvas.drawRect(
        paneRect,
        Paint()..color = color.withValues(alpha: 0.16),
      );
      canvas.restore();
    }

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    canvas.drawRRect(rrect, stroke);
    canvas.drawLine(
      Offset(splitX, rect.top + 0.5),
      Offset(splitX, rect.bottom - 0.5),
      stroke..strokeWidth = 1.4,
    );

    final linePaint = Paint()
      ..color = color.withValues(alpha: isOpen ? 0.90 : 0.62)
      ..strokeWidth = 1.25
      ..strokeCap = StrokeCap.round;

    final barStart = isLeft ? rect.left + 2.6 : splitX + 2.2;
    final barEnd = isLeft ? splitX - 2.2 : rect.right - 2.6;
    if (barEnd > barStart) {
      final cy = rect.center.dy;
      canvas.drawLine(Offset(barStart, cy - 2.0), Offset(barEnd, cy - 2.0), linePaint);
      canvas.drawLine(Offset(barStart, cy + 1.6), Offset(barEnd, cy + 1.6), linePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _SidebarToggleIconPainter oldDelegate) =>
      oldDelegate.isLeft != isLeft ||
      oldDelegate.isOpen != isOpen ||
      oldDelegate.color != color;
}

/// Smoothly expands and collapses a resizable desktop sidebar pane horizontally
/// and mounts bare fixed-width child at rest (`1.0`) or `SizedBox.shrink()` (`0.0`).
class DesktopCollapsibleSidePane extends StatefulWidget {
  const DesktopCollapsibleSidePane({
    super.key,
    required this.open,
    required this.width,
    required this.fromLeft,
    required this.child,
    this.dragging = false,
  });

  final bool open;
  final double width;
  final bool fromLeft;
  final Widget child;
  final bool dragging;

  @override
  State<DesktopCollapsibleSidePane> createState() =>
      _DesktopCollapsibleSidePaneState();
}

class _DesktopCollapsibleSidePaneState extends State<DesktopCollapsibleSidePane>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 210),
    reverseDuration: const Duration(milliseconds: 180),
    value: widget.open ? 1.0 : 0.0,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _ctrl,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  bool _shouldSkipAnimation(BuildContext context) =>
      isAnimationsOff ||
      MediaQuery.disableAnimationsOf(context) ||
      !TickerMode.valuesOf(context).enabled ||
      widget.dragging;

  void _driveToTarget({required bool skip}) {
    final target = widget.open ? 1.0 : 0.0;
    if (skip) {
      _ctrl.stop();
      _ctrl.value = target;
    } else {
      _ctrl.duration = Duration(milliseconds: isReducedMotion ? 110 : 210);
      _ctrl.reverseDuration =
          Duration(milliseconds: isReducedMotion ? 95 : 180);
      if (widget.open) {
        _ctrl.forward();
      } else {
        _ctrl.reverse();
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final target = widget.open ? 1.0 : 0.0;
    final skip = _shouldSkipAnimation(context);
    if (skip) {
      if ((_ctrl.value - target).abs() > 0.001 || _ctrl.isAnimating) {
        _ctrl.stop();
        _ctrl.value = target;
      }
    } else if ((_ctrl.value - target).abs() > 0.001 && !_ctrl.isAnimating) {
      _driveToTarget(skip: false);
    }
  }

  @override
  void didUpdateWidget(covariant DesktopCollapsibleSidePane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.dragging && widget.open && _ctrl.value < 0.999) {
      _ctrl.stop();
      _ctrl.value = 1.0;
      return;
    }
    if (oldWidget.open != widget.open) {
      _driveToTarget(skip: _shouldSkipAnimation(context));
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, child) {
        if (_ctrl.value <= 0.001) {
          return const SizedBox.shrink();
        }
        if (_ctrl.value >= 0.999 || (widget.dragging && widget.open)) {
          return SizedBox(width: widget.width, child: child);
        }
        final t = _curved.value.clamp(0.0, 1.0);
        return ClipRect(
          child: Align(
            alignment:
                widget.fromLeft ? Alignment.centerRight : Alignment.centerLeft,
            widthFactor: t,
            child: FadeTransition(
              opacity: _curved,
              child: SizedBox(width: widget.width, child: child),
            ),
          ),
        );
      },
      child: widget.child,
    );
  }
}

/// Zero-clip GPU painter for desktop scrub progress bars, optional snippet highlight
/// range, and hover thumb circle without offscreen stencil FBO allocations.
class DesktopScrubRailPainter extends CustomPainter {
  DesktopScrubRailPainter({
    required this.progress,
    required this.railHeight,
    required this.trackColor,
    required this.fillColor,
    required this.hasSnippet,
    required this.snippetStart,
    required this.snippetEnd,
    required this.snippetColor,
    required this.minSnippetWidth,
    required this.thumbRadius,
    required this.thumbColor,
    this.thumbShadowColor,
  });

  final double progress;
  final double railHeight;
  final Color trackColor;
  final Color fillColor;
  final bool hasSnippet;
  final double snippetStart;
  final double snippetEnd;
  final Color snippetColor;
  final double minSnippetWidth;
  final double thumbRadius;
  final Color thumbColor;
  final Color? thumbShadowColor;

  final Paint _paint = Paint()..isAntiAlias = true;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final w = size.width;
    final cy = size.height * 0.5;
    final r = railHeight * 0.5;
    final radius = Radius.circular(r);
    final top = cy - r;

    _paint.color = trackColor;
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(0, top, w, railHeight), radius),
      _paint,
    );

    if (hasSnippet && snippetEnd > snippetStart) {
      final rawLeft = w * snippetStart;
      final snW = math.min(w - rawLeft, math.max(minSnippetWidth, w * (snippetEnd - snippetStart)));
      if (snW > 0.5) {
        _paint.color = snippetColor;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(rawLeft.clamp(0.0, w), top, snW, railHeight),
            radius,
          ),
          _paint,
        );
      }
    }

    final p = progress.clamp(0.0, 1.0);
    final fillW = w * p;
    if (fillW > 0.5) {
      _paint.color = fillColor;
      final effectiveW = math.max(fillW, math.min(w, railHeight));
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(0, top, effectiveW, railHeight),
          radius,
        ),
        _paint,
      );
    }

    if (thumbRadius > 0.2) {
      final thumbCenter = Offset(fillW.clamp(0.0, w), cy);
      if (thumbShadowColor != null) {
        _paint.color = thumbShadowColor!;
        canvas.drawCircle(thumbCenter, thumbRadius + 2.0, _paint);
      }
      _paint.color = thumbColor;
      canvas.drawCircle(thumbCenter, thumbRadius, _paint);
    }
  }

  @override
  bool shouldRepaint(covariant DesktopScrubRailPainter old) =>
      old.progress != progress ||
      old.railHeight != railHeight ||
      old.trackColor != trackColor ||
      old.fillColor != fillColor ||
      old.hasSnippet != hasSnippet ||
      old.snippetStart != snippetStart ||
      old.snippetEnd != snippetEnd ||
      old.snippetColor != snippetColor ||
      old.thumbRadius != thumbRadius ||
      old.thumbColor != thumbColor ||
      old.thumbShadowColor != thumbShadowColor;
}

/// Pass-through container kept for source compatibility; panel ambient glows
/// are handled once at the root by [DesktopShellBackdrop] when enabled.
class DesktopMainAmbient extends StatelessWidget {
  const DesktopMainAmbient({
    super.key,
    required this.artworkUrl,
    required this.child,
    this.intensity = 1.0,
    this.opacity = 0.16,
  });

  final String? artworkUrl;
  final Widget child;
  final double intensity;
  final double opacity;

  @override
  Widget build(BuildContext context) => child;
}

/// Converts mouse-wheel detents into frame-rate-independent critically-damped
/// spring `ScrollActivity` motion driven directly on each target [ScrollPosition]
/// at native monitor VSync (60 / 120 / 144 / 180 / 240 Hz) with zero per-frame
/// pointer hit-tests, zero `ScrollStart`/`ScrollEnd` thrashing, and zero hover
/// churn during scrolling.
class DesktopSmoothScrollWrapper extends StatefulWidget {
  const DesktopSmoothScrollWrapper({super.key, required this.child});

  final Widget child;

  /// Allows widget tests to opt into [DesktopSmoothScrollWrapper] smoothing.
  @visibleForTesting
  static bool debugAllowInTests = false;

  /// Broadcasts whether smooth wheel scrolling is currently active (used by
  /// tile cards and ambient painters to suppress hover/repaint churn while
  /// scrolling through dense grids at 120–240 Hz).
  static final ValueNotifier<bool> scrollingListenable =
      ValueNotifier<bool>(false);

  /// `true` while smooth wheel scrolling is actively animating and the user has
  /// not moved the mouse pointer to intentionally hover a card.
  static bool get isScrolling => scrollingListenable.value;

  static int _activeActivitiesCount = 0;

  static void _onActivityStarted() {
    _activeActivitiesCount++;
    if (!scrollingListenable.value) {
      scrollingListenable.value = true;
    }
  }

  static void _onActivityDisposed() {
    if (_activeActivitiesCount > 0) {
      _activeActivitiesCount--;
    }
    if (_activeActivitiesCount == 0 && scrollingListenable.value) {
      scrollingListenable.value = false;
    }
  }

  static void _releaseHoverSuppression() {
    if (scrollingListenable.value) {
      scrollingListenable.value = false;
    }
  }

  /// Kept for source compatibility with custom wheel listeners; the direct
  /// [ScrollActivity] driver never emits synthetic [PointerScrollEvent]s.
  static bool isSyntheticEvent(PointerEvent event) => false;

  @override
  State<DesktopSmoothScrollWrapper> createState() =>
      _DesktopSmoothScrollWrapperState();
}

class _DesktopSmoothScrollWrapperState
    extends State<DesktopSmoothScrollWrapper> {
  static final Expando<_DesktopSmoothWheelScrollActivity> _activeActivities =
      Expando<_DesktopSmoothWheelScrollActivity>('polySmoothWheelActivity');

  bool _disableAnimations = false;
  bool _tickersEnabled = true;
  Offset? _lastHoverPos;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _disableAnimations = MediaQuery.disableAnimationsOf(context);
    _tickersEnabled = TickerMode.valuesOf(context).enabled;
  }

  bool get _isActive {
    if (!mounted || isReducedMotion) return false;
    if (AmbientPulse.isWidgetTest &&
        !DesktopSmoothScrollWrapper.debugAllowInTests) {
      return false;
    }
    return !_disableAnimations && _tickersEnabled;
  }

  static double _resolveDeltaForScrollable(
    Offset rawDelta,
    AxisDirection axisDirection, {
    required bool shiftPressed,
  }) {
    final axis = axisDirectionToAxis(axisDirection);
    final double delta;
    if (axis == Axis.horizontal) {
      if (rawDelta.dx != 0.0) {
        delta = rawDelta.dx;
      } else if (shiftPressed && rawDelta.dy != 0.0) {
        delta = rawDelta.dy;
      } else {
        delta = 0.0;
      }
    } else {
      delta = (!shiftPressed && rawDelta.dy != 0.0) ? rawDelta.dy : 0.0;
    }
    if (delta == 0.0) return 0.0;
    return axisDirectionIsReversed(axisDirection) ? -delta : delta;
  }

  static (ScrollableState, ScrollPosition, double)? _findTargetScrollable(
    BoxHitTestResult childResult,
    Offset scrollDelta, {
    required bool shiftPressed,
  }) {
    // A diagonal Magic Mouse event can contain tiny deltas on both axes.
    // Pick the dominant axis before walking nested shelves and page views.
    if (defaultTargetPlatform == TargetPlatform.macOS && !shiftPressed) {
      scrollDelta = scrollDelta.dx.abs() > scrollDelta.dy.abs()
          ? Offset(scrollDelta.dx, 0)
          : Offset(0, scrollDelta.dy);
    }
    var signalListeners = 0;
    for (final entry in childResult.path) {
      final target = entry.target;
      if (target is RenderPointerListener && target.onPointerSignal != null) {
        // Each Scrollable has one signal listener even when a gap between
        // cards misses the viewport. An extra listener owns its own wheel
        // input (e.g. the volume slider), so leave that event untouched.
        if (++signalListeners > 1) return null;
      }
      if (target is _RenderDesktopScrollableHost) {
        signalListeners = 0;
        final scrollable = target.scrollable;
        if (!scrollable.mounted) continue;
        final pos = scrollable.position;
        if (!pos.hasPixels || !pos.hasContentDimensions) continue;
        if (!pos.physics.shouldAcceptUserOffset(pos)) continue;
        final delta = _resolveDeltaForScrollable(
          scrollDelta,
          scrollable.axisDirection,
          shiftPressed: shiftPressed,
        );
        if (delta == 0.0) continue;
        final existing = _activeActivities[pos];
        final baseTarget = existing != null ? existing.targetPixels : pos.pixels;
        final clampedNext = (baseTarget + delta)
            .clamp(pos.minScrollExtent, pos.maxScrollExtent);
        if ((clampedNext - pos.pixels).abs() > 0.01 ||
            (existing != null &&
                (clampedNext - existing.targetPixels).abs() > 0.01)) {
          return (scrollable, pos, delta);
        }
      }
    }
    return null;
  }

  void _driveScrollable(
    ScrollableState scrollable,
    ScrollPosition pos,
    double delta,
  ) {
    if (!scrollable.mounted || !pos.hasPixels || !pos.hasContentDimensions) {
      return;
    }
    if (defaultTargetPlatform == TargetPlatform.macOS &&
        pos.axis == Axis.horizontal) {
      // Follow precise horizontal input without adding a second spring.
      pos.pointerScroll(delta);
      return;
    }
    final existing = _activeActivities[pos];
    if (existing != null && !existing.isDisposed) {
      if (!DesktopSmoothScrollWrapper.scrollingListenable.value) {
        DesktopSmoothScrollWrapper.scrollingListenable.value = true;
      }
      existing.addDelta(delta);
      return;
    }
    if (pos is ScrollPositionWithSingleContext) {
      if (!DesktopSmoothScrollWrapper.scrollingListenable.value) {
        DesktopSmoothScrollWrapper.scrollingListenable.value = true;
      }
      late final _DesktopSmoothWheelScrollActivity act;
      act = _DesktopSmoothWheelScrollActivity(
        delegate: pos,
        vsync: scrollable.vsync,
        initialTarget: pos.pixels + delta,
        onDisposed: () {
          if (_activeActivities[pos] == act) {
            _activeActivities[pos] = null;
          }
          DesktopSmoothScrollWrapper._onActivityDisposed();
        },
      );
      _activeActivities[pos] = act;
      DesktopSmoothScrollWrapper._onActivityStarted();
      pos.beginActivity(act);
    } else {
      pos.pointerScroll(delta);
    }
  }

  @override
  Widget build(BuildContext context) {
    final parentBehavior = ScrollConfiguration.of(context);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        _lastHoverPos = null;
        DesktopSmoothScrollWrapper._releaseHoverSuppression();
      },
      onPointerHover: (e) {
        final prev = _lastHoverPos;
        _lastHoverPos = e.position;
        if (DesktopSmoothScrollWrapper.isScrolling &&
            prev != null &&
            (e.position - prev).distance > 4.0) {
          DesktopSmoothScrollWrapper._releaseHoverSuppression();
        }
      },
      child: _SmoothScrollProxy(
        canIntercept: () =>
            _isActive &&
            !HardwareKeyboard.instance.isControlPressed &&
            !HardwareKeyboard.instance.isAltPressed &&
            !HardwareKeyboard.instance.isMetaPressed,
        onResolveTarget: (event, childResult) => _findTargetScrollable(
          childResult,
          event.scrollDelta,
          shiftPressed: HardwareKeyboard.instance.isShiftPressed,
        ),
        onDriveTarget: _driveScrollable,
        child: ScrollConfiguration(
          behavior: _DesktopSmoothScrollBehavior(parentBehavior),
          child: widget.child,
        ),
      ),
    );
  }
}

class _DesktopSmoothWheelScrollActivity extends ScrollActivity {
  _DesktopSmoothWheelScrollActivity({
    required ScrollPositionWithSingleContext delegate,
    required TickerProvider vsync,
    required double initialTarget,
    required this.onDisposed,
  })  : _position = delegate,
        _target = initialTarget.clamp(
          delegate.minScrollExtent,
          delegate.maxScrollExtent,
        ),
        super(delegate) {
    _ticker = vsync.createTicker(_onTick)..start();
  }

  /// Critically-damped spring angular frequency (rad/s): C¹-continuous
  /// velocity (zero frame-1 snap or 15–20 Hz sawtooth pulsing), smooth ease-in,
  /// ~95% settled in ~260ms, and analytically frame-rate-independent across
  /// 60 / 120 / 144 / 180 / 240 Hz displays.
  static const double _omega = 18.0;
  static const double _settlePosEpsilon = 0.35;
  static const double _settleVelEpsilon = 12.0;

  final ScrollPositionWithSingleContext _position;
  final VoidCallback onDisposed;
  late final Ticker _ticker;
  double _target;
  double _velocity = 0.0;
  Duration? _lastElapsed;
  bool _disposed = false;

  bool get isDisposed => _disposed;
  double get targetPixels => _target;

  void addDelta(double delta) {
    if (_disposed || delta == 0.0 || !_position.hasPixels) return;
    final minExt = _position.minScrollExtent;
    final maxExt = _position.maxScrollExtent;
    final cur = _position.pixels;
    if ((_velocity > 0.0 && delta < 0.0) || (_velocity < 0.0 && delta > 0.0)) {
      // Snappy direction reversal when user flicks wheel the opposite way.
      _velocity *= 0.15;
      _target = (cur + delta).clamp(minExt, maxExt);
    } else if ((_target - cur) * delta < 0.0) {
      _target = (cur + delta).clamp(minExt, maxExt);
    } else {
      _target = (_target + delta).clamp(minExt, maxExt);
    }
    if (!_ticker.isActive) {
      _lastElapsed = null;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    if (_disposed || !_position.hasPixels || !_position.hasContentDimensions) {
      return;
    }
    final prev = _lastElapsed;
    _lastElapsed = elapsed;
    final dt = prev == null
        ? (elapsed > Duration.zero
            ? (elapsed.inMicroseconds / 1000000.0).clamp(0.002, 0.032)
            : (1.0 / 160.0))
        : ((elapsed - prev).inMicroseconds / 1000000.0).clamp(0.001, 0.05);

    final minExt = _position.minScrollExtent;
    final maxExt = _position.maxScrollExtent;
    _target = _target.clamp(minExt, maxExt);
    final cur = _position.pixels;
    final d = cur - _target;

    if (d.abs() < _settlePosEpsilon && _velocity.abs() < _settleVelEpsilon) {
      if (d.abs() > 0.001) {
        delegate.setPixels(_target);
      }
      if (!_disposed) {
        _velocity = 0.0;
        delegate.goIdle();
      }
      return;
    }

    // Exact analytical critically-damped spring integration:
    // d(t) = (c1 + c2 * t) * exp(-omega * t), c1 = d, c2 = v + omega * d
    final e = math.exp(-_omega * dt);
    final c1 = d;
    final c2 = _velocity + _omega * d;
    final nextD = (c1 + c2 * dt) * e;
    final nextV = (c2 - _omega * (c1 + c2 * dt)) * e;
    final nextPixels = (_target + nextD).clamp(minExt, maxExt);

    _velocity = nextV;
    final overscroll = delegate.setPixels(nextPixels);
    if (_disposed) return;

    if (overscroll.abs() > 0.001 ||
        ((nextPixels - _target).abs() < _settlePosEpsilon &&
            _velocity.abs() < _settleVelEpsilon)) {
      if (overscroll.abs() <= 0.001 &&
          (_position.pixels - _target).abs() > 0.001) {
        delegate.setPixels(_target);
      }
      if (!_disposed) {
        _velocity = 0.0;
        delegate.goIdle();
      }
    }
  }

  @override
  bool get shouldIgnorePointer => false;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => _velocity;

  @override
  void dispose() {
    if (!_disposed) {
      _disposed = true;
      _ticker.stop();
      _ticker.dispose();
      onDisposed();
    }
    super.dispose();
  }
}

class _DesktopSmoothScrollBehavior extends ScrollBehavior {
  const _DesktopSmoothScrollBehavior(this.delegate);

  final ScrollBehavior delegate;

  @override
  Set<PointerDeviceKind> get dragDevices => delegate.dragDevices;

  @override
  MultitouchDragStrategy getMultitouchDragStrategy(BuildContext context) =>
      delegate.getMultitouchDragStrategy(context);

  @override
  Set<LogicalKeyboardKey> get pointerAxisModifiers =>
      delegate.pointerAxisModifiers;

  @override
  TargetPlatform getPlatform(BuildContext context) =>
      delegate.getPlatform(context);

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      delegate.getScrollPhysics(context);

  @override
  ScrollViewKeyboardDismissBehavior getKeyboardDismissBehavior(
    BuildContext context,
  ) =>
      delegate.getKeyboardDismissBehavior(context);

  @override
  GestureVelocityTrackerBuilder velocityTrackerBuilder(BuildContext context) =>
      delegate.velocityTrackerBuilder(context);

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) =>
      delegate.buildScrollbar(context, child, details);

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    final wrapped = delegate.buildOverscrollIndicator(context, child, details);
    if (context is StatefulElement && context.state is ScrollableState) {
      return _DesktopScrollableHost(
        scrollable: context.state as ScrollableState,
        child: wrapped,
      );
    }
    return wrapped;
  }

  @override
  bool shouldNotify(covariant _DesktopSmoothScrollBehavior oldDelegate) =>
      delegate.shouldNotify(oldDelegate.delegate);
}

class _DesktopScrollableHost extends SingleChildRenderObjectWidget {
  const _DesktopScrollableHost({
    required this.scrollable,
    required super.child,
  });

  final ScrollableState scrollable;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderDesktopScrollableHost(scrollable: scrollable);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderDesktopScrollableHost renderObject,
  ) {
    renderObject.scrollable = scrollable;
  }
}

class _RenderDesktopScrollableHost extends RenderProxyBox {
  _RenderDesktopScrollableHost({required this.scrollable});

  ScrollableState scrollable;
}

class _SmoothScrollProxy extends SingleChildRenderObjectWidget {
  const _SmoothScrollProxy({
    required this.canIntercept,
    required this.onResolveTarget,
    required this.onDriveTarget,
    super.child,
  });

  final bool Function() canIntercept;
  final (ScrollableState, ScrollPosition, double)? Function(
    PointerScrollEvent event,
    BoxHitTestResult childResult,
  ) onResolveTarget;
  final void Function(
    ScrollableState scrollable,
    ScrollPosition position,
    double delta,
  ) onDriveTarget;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSmoothScrollProxy(
        canIntercept: canIntercept,
        onResolveTarget: onResolveTarget,
        onDriveTarget: onDriveTarget,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderSmoothScrollProxy renderObject,
  ) {
    renderObject
      ..canIntercept = canIntercept
      ..onResolveTarget = onResolveTarget
      ..onDriveTarget = onDriveTarget;
  }
}

class _RenderSmoothScrollProxy extends RenderProxyBox {
  _RenderSmoothScrollProxy({
    required this.canIntercept,
    required this.onResolveTarget,
    required this.onDriveTarget,
  });

  bool Function() canIntercept;
  (ScrollableState, ScrollPosition, double)? Function(
    PointerScrollEvent event,
    BoxHitTestResult childResult,
  ) onResolveTarget;
  void Function(
    ScrollableState scrollable,
    ScrollPosition position,
    double delta,
  ) onDriveTarget;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!size.contains(position)) return false;
    // Prepend self BEFORE child so our handleEvent claims raw mouse-wheel
    // PointerScrollEvent via PointerSignalResolver ahead of child Scrollables
    // whenever a scrollable target matches under the pointer.
    result.add(BoxHitTestEntry(this, position));
    final hitChild = hitTestChildren(result, position: position);
    return hitChild || hitTestSelf(position);
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (event is! PointerScrollEvent) return;
    if (event.kind != PointerDeviceKind.mouse ||
        event.scrollDelta == Offset.zero ||
        !canIntercept()) {
      return;
    }
    final c = child;
    if (c == null) return;
    final childResult = BoxHitTestResult();
    c.hitTest(childResult, position: event.localPosition);
    final match = onResolveTarget(event, childResult);
    if (match == null) return;
    final (scrollable, pos, delta) = match;
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (resolved) {
        if (resolved is PointerScrollEvent) {
          onDriveTarget(scrollable, pos, delta);
          resolved.respond(allowPlatformDefault: false);
        }
      },
    );
  }
}
