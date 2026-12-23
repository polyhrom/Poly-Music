// Mobile Onboarding Curtain -> 3D Raymarched Transparent Liquid Bubble for AuthPage.
//
// - Phase 1: Full-screen frosted Flow curtain with electric-cyan/cobalt swipe beacon
//            and «Свайпни вверх, чтобы начать» pill.
// - Phase 2: Swiping up (or tapping the chevron) implodes the curtain into a living
//            3D raymarched transparent liquid bubble refracting the Flow Matrix / Paper
//            halftone plasma behind it, with the user's real Poly logo floating inside,
//            paired with Crystal Glass Chime SFX and choreographed mobile haptics.
// - Phase 3: Clean high-contrast header above and two minimal buttons below.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:just_audio/just_audio.dart' show AudioPlayer;

import 'ambient_pulse.dart' show AmbientPulse;
import 'avatar.dart' show PolyStarburstMark;
import 'i18n.dart';

class _AuthDropShaderCache {
  _AuthDropShaderCache._();

  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram?>? _loading;

  static ui.FragmentProgram? get program => _program;

  static Future<ui.FragmentProgram?> ensureLoaded() {
    if (_program != null) return Future.value(_program);
    if (AmbientPulse.isWidgetTest) return Future.value(null);
    return _loading ??=
        ui.FragmentProgram.fromAsset('shaders/auth_liquid_drop.frag')
            .then<ui.FragmentProgram?>((p) {
      _program = p;
      return p;
    }).catchError((_) => null);
  }
}

class AuthSwipeIntro extends StatefulWidget {
  const AuthSwipeIntro({
    super.key,
    required this.onChooseSignIn,
    required this.onChooseSignUp,
  });

  final VoidCallback onChooseSignIn;
  final VoidCallback onChooseSignUp;

  @override
  State<AuthSwipeIntro> createState() => _AuthSwipeIntroState();
}

class _AuthSwipeIntroState extends State<AuthSwipeIntro>
    with TickerProviderStateMixin {
  late final AnimationController _implodeCtrl;
  late final Ticker _ambientTicker;
  ui.FragmentProgram? _program;
  double _timeSec = 0.0;
  double _impulse = 0.0;
  Duration? _lastTick;

  // Lightweight one-shot players for Crystal Glass Chime SFX (skip in tests)
  AudioPlayer? _dropSfx;
  AudioPlayer? _tapSfx;
  final List<Timer> _hapticTimers = <Timer>[];

  // Interactive pre-release vertical drag (0.0 .. 1.0)
  double _dragFrac = 0.0;
  bool _dragging = false;
  bool _thresholdTicked = false;
  bool _revealed = false;

  @override
  void initState() {
    super.initState();
    _implodeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1020),
    );
    _program = _AuthDropShaderCache.program;
    if (_program == null && !AmbientPulse.isWidgetTest) {
      _AuthDropShaderCache.ensureLoaded().then((p) {
        if (mounted && p != null) setState(() => _program = p);
      });
    }
    if (!AmbientPulse.isWidgetTest) {
      _initSfx();
    }
    _ambientTicker = createTicker((elapsed) {
      final prev = _lastTick;
      _lastTick = elapsed;
      if (prev == null || !mounted) return;
      final dt = ((elapsed - prev).inMicroseconds / 1e6).clamp(0.0, 0.05);
      setState(() {
        _timeSec += dt;
        if (_impulse > 0.001) {
          _impulse = math.max(0.0, _impulse * math.exp(-dt * 2.4));
        } else {
          _impulse = 0.0;
        }
      });
    });
    if (!AmbientPulse.isWidgetTest) {
      _ambientTicker.start();
    }
  }

  Future<void> _initSfx() async {
    AudioPlayer? drop;
    AudioPlayer? tap;
    try {
      drop = AudioPlayer();
      await drop.setAsset('assets/sfx/intro_crystal_drop.wav');
      await drop.setVolume(0.85);
      if (!mounted) {
        await drop.dispose();
        drop = null;
        return;
      }
      _dropSfx = drop;
      drop = null;

      tap = AudioPlayer();
      await tap.setAsset('assets/sfx/intro_crystal_tap.wav');
      await tap.setVolume(0.78);
      if (!mounted) {
        await tap.dispose();
        tap = null;
        return;
      }
      _tapSfx = tap;
      tap = null;
    } catch (_) {
      // Never block onboarding UI if audio output is unavailable.
      unawaited(drop?.dispose());
      unawaited(tap?.dispose());
    }
  }

  Future<void> _playOneShot(AudioPlayer? p) async {
    if (p == null || !mounted) return;
    try {
      await p.seek(Duration.zero);
      if (!mounted) return;
      unawaited(p.play());
    } catch (_) {}
  }

  void _scheduleHaptic(int delayMs, VoidCallback action) {
    if (AmbientPulse.isWidgetTest) return;
    _hapticTimers.add(Timer(Duration(milliseconds: delayMs), () {
      if (mounted) action();
    }));
  }

  @override
  void dispose() {
    for (final t in _hapticTimers) {
      t.cancel();
    }
    _hapticTimers.clear();
    _ambientTicker.dispose();
    _implodeCtrl.dispose();
    unawaited(_dropSfx?.dispose());
    unawaited(_tapSfx?.dispose());
    super.dispose();
  }

  void _triggerReveal() {
    if (_revealed) return;
    // Choreographed tactile vibration synced 1:1 with Crystal Glass Chime SFX:
    // 0ms: silky pull release (lightImpact)
    // 220ms: gathering tension (selectionClick)
    // 420ms: crystal chord impact as droplet locks (mediumImpact)
    // 620ms: delicate rebound shimmer (selectionClick)
    HapticFeedback.lightImpact();
    _scheduleHaptic(220, HapticFeedback.selectionClick);
    _scheduleHaptic(420, HapticFeedback.mediumImpact);
    _scheduleHaptic(620, HapticFeedback.selectionClick);
    unawaited(_playOneShot(_dropSfx));

    setState(() {
      _revealed = true;
      _dragging = false;
      _impulse = 1.0;
    });
    _implodeCtrl.forward().then((_) {
      if (mounted) {
        setState(() => _impulse = math.max(_impulse, 0.65));
      }
    });
  }

  void _pokeBubble() {
    if (!_revealed) return;
    HapticFeedback.lightImpact();
    unawaited(_playOneShot(_tapSfx));
    setState(() => _impulse = 0.95);
  }

  void _onDragStart(DragStartDetails _) {
    if (_revealed) return;
    _thresholdTicked = false;
    HapticFeedback.selectionClick();
    setState(() => _dragging = true);
  }

  void _onDragUpdate(DragUpdateDetails d, double screenH) {
    if (_revealed) return;
    final delta = -d.delta.dy / math.max(250.0, screenH * 0.42);
    final next = (_dragFrac + delta).clamp(0.0, 1.0);
    if (next != _dragFrac) {
      if (!_thresholdTicked && next >= 0.22) {
        _thresholdTicked = true;
        HapticFeedback.lightImpact();
      } else if (_thresholdTicked && next < 0.16) {
        _thresholdTicked = false;
      }
      setState(() => _dragFrac = next);
      _implodeCtrl.value = (next * 0.22).clamp(0.0, 0.22);
    }
  }

  void _onDragEnd(DragEndDetails d) {
    if (_revealed) return;
    final vy = d.primaryVelocity ?? 0.0;
    if (_dragFrac >= 0.22 || vy < -380.0) {
      _triggerReveal();
    } else {
      HapticFeedback.selectionClick();
      setState(() {
        _dragging = false;
        _dragFrac = 0.0;
      });
      _implodeCtrl.animateBack(
        0.0,
        duration: const Duration(milliseconds: 340),
        curve: Curves.easeOutBack,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isEn = appLang.value == 'en';
    final compactH = size.height < 690;
    final bgBase = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    final titleSize = compactH ? 25.5 : 30.0;

    return Scaffold(
      backgroundColor: bgBase,
      body: AnimatedBuilder(
        animation: _implodeCtrl,
        builder: (context, _) {
          final rawT = _implodeCtrl.value;
          final implodeT = Curves.easeInOutCubicEmphasized.transform(rawT);
          final uiReveal = ((rawT - 0.34) / 0.54).clamp(0.0, 1.0);
          final uiCurve = Curves.easeOutCubic.transform(uiReveal);
          final curtainHintAlpha =
              (1.0 - (rawT / 0.14) - _dragFrac * 1.45).clamp(0.0, 1.0);
          final blueGlow = (1.0 - (rawT / 0.20)).clamp(0.0, 1.0);

          final diag =
              math.sqrt(size.width * size.width + size.height * size.height);
          final startRadius = diag * 0.90;
          final baseEndRadius =
              (math.min(size.width * 0.27, size.height * 0.145))
                  .clamp(76.0, 112.0);
          final settleBounce = rawT > 0.76
              ? math.sin(((rawT - 0.76) / 0.24) * math.pi) * -5.0
              : 0.0;
          final endRadius = baseEndRadius + settleBounce;

          final radius =
              startRadius * math.pow(endRadius / startRadius, implodeT);

          final startCy = size.height * 0.54 - _dragFrac * 36.0;
          final endCy = size.height * 0.54;
          final cy = ui.lerpDouble(startCy, endCy, implodeT)!;
          final cx = size.width * 0.50;

          final bob = math.sin(_timeSec * 2.9) * 3.2;
          final logoReveal = Curves.easeOutBack
              .transform(((rawT - 0.44) / 0.44).clamp(0.0, 1.0));
          final floatDx = math.sin(_timeSec * 1.15) * 4.5 +
              math.cos(_timeSec * 2.1) * 1.6;
          final floatDy = math.cos(_timeSec * 0.92) * 5.2 -
              math.sin(_timeSec * 6.0) * _impulse * 5.5;
          final floatTiltZ = math.sin(_timeSec * 0.78) * 0.085 +
              math.sin(_timeSec * 5.4) * _impulse * 0.10;
          final floatTiltX = math.cos(_timeSec * 1.05) * 0.16;
          final floatTiltY = math.sin(_timeSec * 0.86) * 0.18;
          final logoScale =
              (0.68 + 0.32 * logoReveal) * (1.0 + _impulse * 0.08);
          final logoSize = (baseEndRadius * 1.04).clamp(66.0, 102.0);

          return Stack(
            fit: StackFit.expand,
            children: [
              // 1. Flow Matrix / Paper Halftone Plasma + 3D Raymarched Transparent Bubble
              GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _revealed ? _pokeBubble : null,
                child: RepaintBoundary(
                  child: CustomPaint(
                    size: size,
                    painter: _PlasmaBubblePainter(
                      program: _program,
                      timeSec: _timeSec,
                      progress: implodeT,
                      drag: _dragFrac,
                      center: Offset(cx, cy),
                      radius: radius,
                      blueGlow: blueGlow,
                      isLight: !isDark,
                      impulse: _impulse,
                    ),
                  ),
                ),
              ),

              // 1b. User's real Poly starburst-eye logo floating inside the 3D bubble
              if (rawT > 0.42)
                Positioned(
                  left: cx - logoSize * 0.5 + floatDx,
                  top: cy - logoSize * 0.5 + floatDy,
                  width: logoSize,
                  height: logoSize,
                  child: IgnorePointer(
                    child: Opacity(
                      opacity: (((rawT - 0.42) / 0.34).clamp(0.0, 1.0)) * 0.88,
                      child: Transform(
                        alignment: Alignment.center,
                        transform: Matrix4.identity()
                          ..setEntry(3, 2, 0.0022)
                          ..rotateX(floatTiltX)
                          ..rotateY(floatTiltY)
                          ..rotateZ(floatTiltZ)
                          ..scaleByDouble(logoScale, logoScale, 1.0, 1.0),
                        child: PolyStarburstMark(
                          size: logoSize,
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.90)
                              : const Color(0xFF101012).withValues(alpha: 0.86),
                        ),
                      ),
                    ),
                  ),
                ),

              // 2. Top clean high-contrast header sitting strictly on pure #000000 / #F4F3EE
              Positioned(
                top: math.max(
                  compactH ? 24.0 : 38.0,
                  pad.top + (compactH ? 16.0 : 24.0),
                ),
                left: 26,
                right: 26,
                child: IgnorePointer(
                  child: Opacity(
                    opacity: uiCurve,
                    child: Transform.translate(
                      offset: Offset(0, (1.0 - uiCurve) * 16.0),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            isEn ? 'WELCOME TO' : 'ДОБРО ПОЖАЛОВАТЬ В',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontFamily: 'Onest',
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 2.2,
                              color: ink.withValues(alpha: 0.58),
                            ),
                          ),
                          SizedBox(height: compactH ? 7 : 10),
                          Text(
                            isEn
                                ? 'Poly, where music\nmeets your flow'
                                : 'Poly, где музыка\nвстречает ритм',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontFamily: 'Onest',
                              fontSize: titleSize,
                              fontWeight: FontWeight.w700,
                              height: 1.14,
                              letterSpacing: -0.8,
                              color: ink,
                            ),
                          ),
                          SizedBox(height: compactH ? 8 : 11),
                          Text(
                            isEn
                                ? 'Your tracks, personal wave, and friends —\nall flowing seamlessly in one place.'
                                : 'Твои треки, персональная волна и друзья —\nвсё в одном живом потоке.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontFamily: 'Onest',
                              fontSize: compactH ? 12.2 : 13.2,
                              fontWeight: FontWeight.w400,
                              height: 1.42,
                              color: ink.withValues(alpha: 0.70),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // 3. Bottom two minimal Flow Surface buttons (no extra caption below)
              Positioned(
                left: 22,
                right: 22,
                bottom: math.max(compactH ? 22.0 : 32.0, pad.bottom + 22.0),
                child: IgnorePointer(
                  ignoring: uiCurve < 0.45,
                  child: Opacity(
                    opacity: uiCurve,
                    child: Transform.translate(
                      offset: Offset(0, (1.0 - uiCurve) * 28.0),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            height: compactH ? 48 : 54,
                            child: FilledButton(
                              key: const ValueKey('auth_intro_sign_in_btn'),
                              onPressed: () {
                                HapticFeedback.selectionClick();
                                widget.onChooseSignIn();
                              },
                              style: FilledButton.styleFrom(
                                backgroundColor: isDark
                                    ? Colors.white
                                    : const Color(0xFF101012),
                                foregroundColor: isDark
                                    ? const Color(0xFF000000)
                                    : Colors.white,
                                shape: const StadiumBorder(),
                                elevation: 0,
                                textStyle: const TextStyle(
                                  fontFamily: 'Onest',
                                  fontSize: 15.2,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.2,
                                ),
                              ),
                              child: Text(tr('Войти')),
                            ),
                          ),
                          SizedBox(height: compactH ? 8 : 10),
                          SizedBox(
                            height: compactH ? 48 : 54,
                            child: FilledButton(
                              key: const ValueKey('auth_intro_sign_up_btn'),
                              onPressed: () {
                                HapticFeedback.selectionClick();
                                widget.onChooseSignUp();
                              },
                              style: FilledButton.styleFrom(
                                backgroundColor: ink.withValues(
                                    alpha: isDark ? 0.08 : 0.055),
                                foregroundColor: ink,
                                shape: StadiumBorder(
                                  side: BorderSide(
                                    color: ink.withValues(alpha: 0.15),
                                    width: 1,
                                  ),
                                ),
                                elevation: 0,
                                textStyle: const TextStyle(
                                  fontFamily: 'Onest',
                                  fontSize: 15.2,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: -0.2,
                                ),
                              ),
                              child: Text(tr('Создать аккаунт')),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // 4. Phase 1 Full-screen Swipe Gesture Layer + Bottom Chevron Pill
              if (!_revealed)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onVerticalDragStart: _onDragStart,
                    onVerticalDragUpdate: (d) => _onDragUpdate(d, size.height),
                    onVerticalDragEnd: _onDragEnd,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Positioned(
                          left: 24,
                          right: 24,
                          bottom: math.max(28.0, pad.bottom + 22.0) +
                              _dragFrac * 44.0,
                          child: Opacity(
                            opacity: curtainHintAlpha,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                GestureDetector(
                                  key: const ValueKey('auth_swipe_intro_cta'),
                                  onTap: _triggerReveal,
                                  child: Transform.translate(
                                    offset: Offset(0, _dragging ? -4.0 : bob),
                                    child: Container(
                                      width: 42,
                                      height: 42,
                                      decoration: BoxDecoration(
                                        color: isDark
                                            ? Colors.white
                                            : const Color(0xFF101012),
                                        shape: BoxShape.circle,
                                        boxShadow: [
                                          BoxShadow(
                                            color: const Color(0xFF00C4FF)
                                                .withValues(
                                                    alpha:
                                                        isDark ? 0.62 : 0.30),
                                            blurRadius: 28,
                                            spreadRadius: 2,
                                          ),
                                        ],
                                      ),
                                      child: Icon(
                                        Icons.keyboard_double_arrow_up_rounded,
                                        size: 21,
                                        color: isDark
                                            ? const Color(0xFF050608)
                                            : Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  tr('Свайпни вверх, чтобы начать'),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontFamily: 'Onest',
                                    fontSize: 12.2,
                                    fontWeight: FontWeight.w500,
                                    letterSpacing: 0.05,
                                    color: ink.withValues(alpha: 0.88),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// Renders the GPU GLSL Flow Matrix halftone plasma + 3D transparent liquid bubble.
class _PlasmaBubblePainter extends CustomPainter {
  const _PlasmaBubblePainter({
    required this.program,
    required this.timeSec,
    required this.progress,
    required this.drag,
    required this.center,
    required this.radius,
    required this.blueGlow,
    required this.isLight,
    required this.impulse,
  });

  final ui.FragmentProgram? program;
  final double timeSec;
  final double progress;
  final double drag;
  final Offset center;
  final double radius;
  final double blueGlow;
  final bool isLight;
  final double impulse;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || radius <= 0.5) return;

    if (program != null) {
      final shader = program!.fragmentShader();
      shader
        ..setFloat(0, size.width)
        ..setFloat(1, size.height)
        ..setFloat(2, timeSec)
        ..setFloat(3, progress)
        ..setFloat(4, drag)
        ..setFloat(5, center.dx)
        ..setFloat(6, center.dy)
        ..setFloat(7, radius)
        ..setFloat(8, blueGlow)
        ..setFloat(9, isLight ? 1.0 : 0.0)
        ..setFloat(10, impulse);
      canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
      return;
    }

    // Software fallback (headless widget tests)
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..color = isLight ? const Color(0xFFF4F3EE) : const Color(0xFF000000),
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = ui.Gradient.radial(
          center - Offset(radius * 0.25, radius * 0.25),
          radius * 1.15,
          const [
            Color(0xFF00C4FF),
            Color(0xFF0E3CE0),
            Color(0xFF080D2E),
          ],
          const [0.0, 0.55, 1.0],
        ),
    );
  }

  @override
  bool shouldRepaint(covariant _PlasmaBubblePainter oldDelegate) =>
      oldDelegate.timeSec != timeSec ||
      oldDelegate.progress != progress ||
      oldDelegate.drag != drag ||
      oldDelegate.center != center ||
      oldDelegate.radius != radius ||
      oldDelegate.isLight != isLight ||
      oldDelegate.impulse != impulse ||
      oldDelegate.program != program;
}
