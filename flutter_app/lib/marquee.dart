// Running text for long titles: fits → plain text; too long → after a pause it
// scrolls left, wraps round with a gap and pauses again. Clipped to its box, so it
// never runs under the buttons next to it.
//
// Smooth: ONE loop per widget (a second one, started when the track changed, used to
// restart the first mid-run — the title jumped), and the text is painted once into
// its own layer and only translated, instead of being laid out at a new fractional
// position every frame.
import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

import 'ambient_pulse.dart' show AmbientPulse;
import 'anim_settings.dart' show isAnimationsOff, isReducedMotion;

class Marquee extends StatefulWidget {
  const Marquee(this.text, {super.key, this.style, this.gap = 48, this.speed = 32});
  final String text;
  final TextStyle? style;
  final double gap;
  /// Pixels per second.
  final double speed;
  @override
  State<Marquee> createState() => _MarqueeState();
}

class _MarqueeState extends State<Marquee> with SingleTickerProviderStateMixin {
  late final AnimationController c = AnimationController(vsync: this)..addListener(_onTick);
  final ValueNotifier<double> _offsetPx = ValueNotifier<double>(0.0);
  Completer<void>? _desktopLeg;
  Completer<void>? _pauseCompleter;
  Timer? _pauseTimer;
  double _currentRun = 0.0;
  bool _looping = false;
  bool _overflows = false;
  bool _hovered = false;

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  bool get _useDesktopPulse =>
      _isDesktopNative && !AmbientPulse.isWidgetTest && isReducedMotion;

  bool get _canScroll => _overflows && (!_isDesktopNative || _hovered);

  void _cancelPause() {
    _pauseTimer?.cancel();
    _pauseTimer = null;
    final p = _pauseCompleter;
    _pauseCompleter = null;
    if (p != null && !p.isCompleted) {
      p.complete();
    }
  }

  void _resetScrollNow() {
    _cancelPause();
    _finishDesktopLeg();
    c.stop();
    c.value = 0;
    if (_offsetPx.value != 0.0) {
      _offsetPx.value = 0.0;
    }
  }

  void _setHovered(bool next) {
    if (_hovered == next) return;
    setState(() => _hovered = next);
    if (!next) {
      _resetScrollNow();
    }
  }

  void _onTick() {
    if (!mounted || !_canScroll || _currentRun <= 0.0) return;
    final next = -c.value * _currentRun;
    if (_offsetPx.value != next) {
      _offsetPx.value = next;
    }
  }

  void _finishDesktopLeg() {
    AmbientPulse.instance.unsubscribe(_onDesktopPulse);
    final leg = _desktopLeg;
    _desktopLeg = null;
    if (leg != null && !leg.isCompleted) {
      leg.complete();
    }
  }

  void _onDesktopPulse() {
    if (!mounted || !_canScroll || _currentRun <= 0.0) {
      _offsetPx.value = 0.0;
      _finishDesktopLeg();
      return;
    }
    final next = _offsetPx.value - widget.speed * AmbientPulse.instance.lastDtSec;
    if (next <= -_currentRun) {
      _offsetPx.value = 0.0;
      _finishDesktopLeg();
    } else {
      _offsetPx.value = next;
    }
  }

  @override
  void dispose() {
    _cancelPause();
    _finishDesktopLeg();
    c.removeListener(_onTick);
    c.dispose();
    _offsetPx.dispose();
    super.dispose();
  }

  Future<void> _loop() async {
    if (_looping || !_canScroll) return;
    _looping = true;
    try {
      while (mounted && _canScroll) {
        _cancelPause();
        final wait = _isDesktopNative
            ? const Duration(milliseconds: 350)
            : const Duration(seconds: 2);
        final p = Completer<void>();
        _pauseCompleter = p;
        _pauseTimer = Timer(wait, () {
          _pauseTimer = null;
          if (!p.isCompleted) p.complete();
        });
        await p.future;
        if (!mounted || !_canScroll) return;
        if (_useDesktopPulse) {
          _finishDesktopLeg();
          final leg = Completer<void>();
          _desktopLeg = leg;
          _offsetPx.value = 0.0;
          AmbientPulse.instance.subscribe(_onDesktopPulse, highRate: true);
          await leg.future;
          if (mounted) _offsetPx.value = 0.0;
        } else {
          await c.forward(from: 0).orCancel.catchError((_) {});
          if (mounted) _offsetPx.value = 0.0;
        }
      }
    } finally {
      _cancelPause();
      _finishDesktopLeg();
      _looping = false;
      if (mounted && _canScroll && !isAnimationsOff) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _canScroll && !_looping) {
            unawaited(_loop());
          }
        });
      }
    }
  }

  @override
  void didUpdateWidget(Marquee old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) {
      _resetScrollNow();
    }
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    return LayoutBuilder(builder: (context, box) {
      final tp = TextPainter(
        text: TextSpan(text: widget.text, style: style),
        maxLines: 1,
        textDirection: TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
      );
      final double tpWidth;
      final double tpHeight;
      try {
        tp.layout();
        tpWidth = tp.width;
        tpHeight = tp.height;
      } finally {
        tp.dispose();
      }
      final textFits = tpWidth <= box.maxWidth;
      final animBlocked = !TickerMode.valuesOf(context).enabled ||
          isAnimationsOff ||
          MediaQuery.disableAnimationsOf(context);
      _overflows = !textFits && !animBlocked;
      if (!_overflows) {
        _cancelPause();
        _finishDesktopLeg();
        c.stop();
        c.value = 0;
        if (_offsetPx.value != 0.0) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_canScroll) _offsetPx.value = 0.0;
          });
        }
        return Text(widget.text, style: style, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis);
      }
      if (_isDesktopNative && !_hovered) {
        _cancelPause();
        _finishDesktopLeg();
        c.stop();
        c.value = 0;
        if (_offsetPx.value != 0.0) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_canScroll) _offsetPx.value = 0.0;
          });
        }
        return MouseRegion(
          opaque: false,
          onEnter: (_) => _setHovered(true),
          onExit: (_) => _setHovered(false),
          child: Text(widget.text, style: style, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
        );
      }
      final run = tpWidth + widget.gap;
      _currentRun = run;
      final d = Duration(milliseconds: (run / widget.speed * 1000).round());
      if (c.duration != d) c.duration = d;
      if (!_looping) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _canScroll && !_looping) {
            unawaited(_loop());
          }
        });
      }
      final line = Text(widget.text, style: style, maxLines: 1, softWrap: false);
      final Widget marquee = RepaintBoundary(
        child: ClipRect(
          child: SizedBox(
            height: tpHeight,
            width: box.maxWidth,
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: 0,
              maxWidth: double.infinity,
              child: ValueListenableBuilder<double>(
                valueListenable: _offsetPx,
                // Painted once; each frame only moves the layer.
                child: Row(mainAxisSize: MainAxisSize.min, children: [line, SizedBox(width: widget.gap), line]),
                builder: (_, dx, child) => Transform.translate(offset: Offset(dx, 0), child: child),
              ),
            ),
          ),
        ),
      );
      if (_isDesktopNative) {
        return MouseRegion(
          opaque: false,
          onEnter: (_) => _setHovered(true),
          onExit: (_) => _setHovered(false),
          child: marquee,
        );
      }
      return marquee;
    });
  }
}
