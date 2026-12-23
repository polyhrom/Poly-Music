import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;

import 'ambient_pulse.dart' show AmbientPulse;
import 'anim_settings.dart'
    show AnimPausePolicy, AnimationQuality, animPausePolicy, animQuality;
import 'desktop/win_platform_service.dart' show WinPlatformService;
import 'i18n.dart';

class _RhythmPolarShaderCache {
  _RhythmPolarShaderCache._();

  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram?>? _loading;

  static ui.FragmentProgram? get program => _program;

  static Future<ui.FragmentProgram?> ensureLoaded() {
    if (_program != null) return Future.value(_program);
    if (AmbientPulse.isWidgetTest) return Future.value(null);
    return _loading ??=
        ui.FragmentProgram.fromAsset('shaders/rhythm_polar.frag')
            .then<ui.FragmentProgram?>((p) {
      _program = p;
      return p;
    }).catchError((_) => null);
  }
}

/// Reorders a 7-day rolling window (`[today-6 .. today]`, or `[from .. from+6]`)
/// into canonical weekday order `[Mon(0), Tue(1), Wed(2), Thu(3), Fri(4), Sat(5), Sun(6)]`
/// expected by [ProfileWeeklyRhythm] and `ProfileStats.weekHours`.
List<double> rollingWeekToMonToSun(
  List<double> rollingDays, {
  DateTime? from,
  DateTime? today,
}) {
  final out = List<double>.filled(7, 0.0);
  if (rollingDays.length != 7) return out;
  final anchor = today ?? DateTime.now();
  final base = from ?? DateTime(anchor.year, anchor.month, anchor.day).subtract(const Duration(days: 6));
  for (var i = 0; i < 7; i++) {
    final wd = DateTime(base.year, base.month, base.day + i).weekday; // 1=Mon..7=Sun
    out[wd - 1] = rollingDays[i];
  }
  return out;
}

/// Liquid Thermal Polar Heatmap «Ритм недели» shared between Desktop and Mobile
/// Profile views. Renders directly on pure `#000000` / `#F4F3EE` canvas with
/// continuous fluid undulation, crisp dashed polar grid, intro sweep animation,
/// and interactive hover/tap per-day inspection.
class ProfileWeeklyRhythm extends StatefulWidget {
  const ProfileWeeklyRhythm({
    super.key,
    required this.days,
    required this.playsCount,
    this.peakDayPart,
    this.topArtistName,
    this.onTapWeek,
    this.onTapArtist,
    this.rows = 7,
    this.matrixHeight = 72,
    this.radarOnly = false,
  });

  /// 7-day listening hours (Mon..Sun).
  final List<double> days;
  final int playsCount;
  final String? peakDayPart;
  final String? topArtistName;
  final VoidCallback? onTapWeek;
  final VoidCallback? onTapArtist;

  /// Legacy parameters kept for API compatibility.
  final int rows;
  final double matrixHeight;

  /// When true, renders only the interactive polar radar without header/summary.
  final bool radarOnly;

  static String formatCompactHours(double hours) {
    final totalMin = (hours * 60).round();
    if (totalMin < 1) return appLang.value == 'en' ? '0m' : '0м';
    final h = totalMin ~/ 60;
    final m = totalMin % 60;
    if (appLang.value == 'en') {
      if (h == 0) return '${m}m';
      if (m == 0) return '${h}h';
      return '${h}h ${m}m';
    }
    if (h == 0) return '$mм';
    if (m == 0) return '$hч';
    return '$hч $mм';
  }

  @override
  State<ProfileWeeklyRhythm> createState() => _ProfileWeeklyRhythmState();
}

class _ProfileWeeklyRhythmState extends State<ProfileWeeklyRhythm>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final Ticker _ticker;
  ui.FragmentShader? _shader;
  double _elapsedSec = 0.0;
  Duration? _lastTick;
  double _reducedAccum = 0.0;
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;
  int _hoveredIdx = -1;
  final List<double> _hoverSwell = List<double>.filled(7, 0.0);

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
    if (!mounted || AmbientPulse.isWidgetTest) return false;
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

  void _initShader(ui.FragmentProgram? p) {
    if (p == null || _shader != null) return;
    try {
      _shader = p.fragmentShader();
    } catch (_) {
      _shader = null;
    }
  }

  void _snapHoverSwell() {
    for (var i = 0; i < 7; i++) {
      _hoverSwell[i] = _hoveredIdx == i ? 1.0 : 0.0;
    }
  }

  @override
  void initState() {
    super.initState();
    _lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _initShader(_RhythmPolarShaderCache.program);
    if (_shader == null && !AmbientPulse.isWidgetTest) {
      _RhythmPolarShaderCache.ensureLoaded().then((p) {
        if (mounted && p != null && _shader == null) {
          setState(() => _initShader(p));
        }
      });
    }
    if (AmbientPulse.isWidgetTest || animQuality.value == AnimationQuality.off) {
      _elapsedSec = 5.0;
    }
    _ticker = createTicker(_onTick);
    _motionListenable.addListener(_onMotionPolicyChanged);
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

  void _onMotionPolicyChanged() {
    _syncTicker();
    if (mounted && animQuality.value == AnimationQuality.off) {
      setState(() {
        _elapsedSec = math.max(_elapsedSec, 5.0);
        _snapHoverSwell();
      });
    }
  }

  void _syncTicker() {
    if (!mounted) return;
    if (_shouldTick) {
      if (!_ticker.isActive) {
        _lastTick = null;
        _reducedAccum = 0.0;
        _ticker.start();
      }
    } else {
      if (_ticker.isActive) {
        _ticker.stop();
      }
      _lastTick = null;
      _reducedAccum = 0.0;
    }
  }

  void _onTick(Duration elapsed) {
    if (!_shouldTick) {
      _syncTicker();
      return;
    }
    final prev = _lastTick;
    _lastTick = elapsed;
    if (prev == null) return;
    final rawDt = ((elapsed - prev).inMicroseconds / 1e6).clamp(0.0, 0.05);
    double dt = rawDt;
    if (animQuality.value == AnimationQuality.reduced) {
      _reducedAccum += rawDt;
      if (_reducedAccum < 0.04) return;
      dt = _reducedAccum.clamp(0.0, 0.05);
      _reducedAccum = 0.0;
    }
    for (var i = 0; i < 7; i++) {
      final target = _hoveredIdx == i ? 1.0 : 0.0;
      _hoverSwell[i] += (target - _hoverSwell[i]) * (1.0 - math.exp(-11.0 * dt));
    }
    if (mounted) {
      setState(() {
        _elapsedSec += dt;
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _motionListenable.removeListener(_onMotionPolicyChanged);
    _ticker.dispose();
    final s = _shader;
    _shader = null;
    if (s != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => s.dispose());
    }
    super.dispose();
  }

  void _setHoveredIdx(int next) {
    if (next == _hoveredIdx) return;
    setState(() {
      _hoveredIdx = next;
      if (!_ticker.isActive) {
        _snapHoverSwell();
      }
    });
  }

  void _updateHover(Offset localPos, Size size) {
    final cx = size.width / 2.0;
    final cy = size.height / 2.0;
    final minSide = math.min(size.width, size.height);
    final rMax = minSide * (minSide < 236 ? 0.34 : 0.355);
    final r0 = rMax * 0.37;
    final dx = localPos.dx - cx;
    final dy = localPos.dy - cy;
    final dist = math.sqrt(dx * dx + dy * dy);
    int next = -1;
    if (dist >= r0 * 0.85 && dist <= rMax + 34.0) {
      var ang = math.atan2(dy, dx) + math.pi / 2.0;
      if (ang < 0) ang += math.pi * 2.0;
      next = (ang / (math.pi * 2.0 / 7.0)).floor() % 7;
    }
    _setHoveredIdx(next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.58 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.42);
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);

    final safeDays = widget.days.length == 7
        ? widget.days
        : const [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];

    final hasPeakPart = widget.peakDayPart != null &&
        widget.peakDayPart!.isNotEmpty &&
        widget.peakDayPart != '—';
    final hasTopArtist = widget.topArtistName != null &&
        widget.topArtistName!.isNotEmpty &&
        widget.topArtistName != '—';

    Widget headerTrailing = Text(
      widget.onTapWeek != null
          ? '${tr('МОЯ НЕДЕЛЯ')} ›'
          : tr('ЗА 7 ДНЕЙ'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 10,
        fontWeight: FontWeight.w600,
        letterSpacing: 1.2,
        color: ink3,
      ),
    );
    if (widget.onTapWeek != null) {
      headerTrailing = MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTapWeek,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: headerTrailing,
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.radarOnly) ...[
          Row(
            children: [
              Text(
                tr('Ритм недели'),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                  color: ink,
                ),
              ),
              const Spacer(),
              Flexible(child: headerTrailing),
            ],
          ),
          const SizedBox(height: 6),
        ],
        LayoutBuilder(
          builder: (context, constraints) {
            final maxW = constraints.maxWidth.isFinite
                ? constraints.maxWidth
                : 320.0;
            final isWide = !widget.radarOnly && maxW >= 380.0;
            final chartW = widget.radarOnly
                ? maxW.clamp(186.0, 236.0)
                : (isWide ? (maxW * 0.44).clamp(192.0, 224.0) : maxW);
            final chartH = widget.radarOnly
                ? chartW
                : (isWide ? chartW : (maxW * 0.72).clamp(206.0, 246.0));
            final size = Size(chartW, chartH);

            final wheel = MouseRegion(
              cursor: widget.onTapWeek != null
                  ? SystemMouseCursors.click
                  : SystemMouseCursors.basic,
              onHover: (e) => _updateHover(e.localPosition, size),
              onExit: (_) => _setHoveredIdx(-1),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) {
                  final prev = _hoveredIdx;
                  _updateHover(d.localPosition, size);
                  // Tap center or double-tap same sector opens My Week
                  final dx = d.localPosition.dx - size.width / 2;
                  final dy = d.localPosition.dy - size.height / 2;
                  final minSide = math.min(size.width, size.height);
                  final r0 =
                      minSide * (minSide < 236 ? 0.34 : 0.355) * 0.37;
                  if (math.sqrt(dx * dx + dy * dy) <= r0 ||
                      (prev == _hoveredIdx && _hoveredIdx == -1)) {
                    widget.onTapWeek?.call();
                  }
                },
                child: SizedBox(
                  width: chartW,
                  height: chartH,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      size: size,
                      painter: _LiquidPolarRhythmPainter(
                        shader: _shader,
                        days: safeDays,
                        playsCount: widget.playsCount,
                        elapsedSec: (animQuality.value == AnimationQuality.off ||
                                MediaQuery.disableAnimationsOf(context))
                            ? math.max(_elapsedSec, 5.0)
                            : _elapsedSec,
                        hoveredIdx: _hoveredIdx,
                        hoverSwell: List<double>.from(_hoverSwell),
                        isDark: isDark,
                        ink: ink,
                        inkMuted: ink3,
                        bg: bg,
                        isEn: appLang.value == 'en',
                      ),
                    ),
                  ),
                ),
              ),
            );

            if (widget.radarOnly) {
              return Center(child: wheel);
            }
            if (!isWide) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  wheel,
                  if (hasPeakPart || hasTopArtist) ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        if (hasPeakPart)
                          Text.rich(
                            TextSpan(
                              style: TextStyle(fontSize: 11.2, color: ink3),
                              children: [
                                TextSpan(text: '${tr('Пик')} '),
                                TextSpan(
                                  text: widget.peakDayPart,
                                  style: TextStyle(
                                    color: ink2,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        const Spacer(),
                        if (hasTopArtist)
                          Flexible(
                            child: MouseRegion(
                              cursor: widget.onTapArtist != null
                                  ? SystemMouseCursors.click
                                  : SystemMouseCursors.basic,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: widget.onTapArtist,
                                child: Text.rich(
                                  TextSpan(
                                    style: TextStyle(
                                      fontSize: 11.2,
                                      color: ink3,
                                    ),
                                    children: [
                                      TextSpan(text: '${tr('Топ артист')} '),
                                      TextSpan(
                                        text: widget.topArtistName,
                                        style: TextStyle(
                                          color: ink2,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              );
            }

            // Wide / desktop layout: polar wheel snugly on the left +
            // interactive 7-day breakdown & metadata on the right (zero empty void).
            final dayCodes = appLang.value == 'en'
                ? const ['MO', 'TU', 'WE', 'TH', 'FR', 'SA', 'SU']
                : const ['ПН', 'ВТ', 'СР', 'ЧТ', 'ПТ', 'СБ', 'ВС'];
            final maxH = safeDays.fold<double>(0.0, math.max);
            var peakDayIdx = -1;
            if (maxH > 0) {
              peakDayIdx = 0;
              for (var i = 1; i < 7; i++) {
                if (safeDays[i] > safeDays[peakDayIdx]) peakDayIdx = i;
              }
            }
            final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);
            final barTrack = ink.withValues(alpha: isDark ? 0.08 : 0.075);

            return Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                wheel,
                const SizedBox(width: 20),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < 7; i++)
                        MouseRegion(
                          cursor: widget.onTapWeek != null
                              ? SystemMouseCursors.click
                              : SystemMouseCursors.basic,
                          onEnter: (_) => _setHoveredIdx(i),
                          onExit: (_) {
                            if (_hoveredIdx == i) {
                              _setHoveredIdx(-1);
                            }
                          },
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onTapWeek,
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 120),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 3.5,
                              ),
                              decoration: BoxDecoration(
                                color: _hoveredIdx == i
                                    ? ink.withValues(
                                        alpha: isDark ? 0.06 : 0.05,
                                      )
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 24,
                                    child: Text(
                                      dayCodes[i],
                                      style: TextStyle(
                                        fontSize: 10.2,
                                        fontWeight: i == peakDayIdx ||
                                                _hoveredIdx == i
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        letterSpacing: 0.4,
                                        color: i == peakDayIdx ||
                                                _hoveredIdx == i
                                            ? ink
                                            : ink3,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(999),
                                      child: SizedBox(
                                        height: 5,
                                        child: LayoutBuilder(
                                          builder: (_, bc) {
                                            final frac = maxH > 0
                                                ? (safeDays[i] / maxH)
                                                    .clamp(0.0, 1.0)
                                                : 0.0;
                                            final fillW = safeDays[i] > 0.001
                                                ? math.max(
                                                    4.0,
                                                    bc.maxWidth * frac,
                                                  )
                                                : 0.0;
                                            return Stack(
                                              children: [
                                                Positioned.fill(
                                                  child: ColoredBox(
                                                    color: barTrack,
                                                  ),
                                                ),
                                                if (fillW > 0)
                                                  AnimatedContainer(
                                                    duration: const Duration(
                                                      milliseconds: 180,
                                                    ),
                                                    width: fillW,
                                                    decoration: BoxDecoration(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            999,
                                                          ),
                                                      gradient: LinearGradient(
                                                        colors: i ==
                                                                    peakDayIdx ||
                                                                _hoveredIdx == i
                                                            ? const [
                                                                Color(
                                                                  0xFF8C52FF,
                                                                ),
                                                                Color(
                                                                  0xFF3FD8FF,
                                                                ),
                                                                Color(
                                                                  0xFFD8F060,
                                                                ),
                                                              ]
                                                            : [
                                                                ink.withValues(
                                                                  alpha: isDark
                                                                      ? 0.40
                                                                      : 0.36,
                                                                ),
                                                                ink.withValues(
                                                                  alpha: isDark
                                                                      ? 0.62
                                                                      : 0.54,
                                                                ),
                                                              ],
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  SizedBox(
                                    width: 46,
                                    child: Text(
                                      ProfileWeeklyRhythm.formatCompactHours(
                                        safeDays[i],
                                      ),
                                      textAlign: TextAlign.right,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10.8,
                                        fontWeight: i == peakDayIdx ||
                                                _hoveredIdx == i
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: safeDays[i] <= 0.001
                                            ? ink3
                                            : (i == peakDayIdx ||
                                                    _hoveredIdx == i
                                                ? ink
                                                : ink2),
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      if (hasPeakPart || hasTopArtist) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Divider(
                            height: 1,
                            thickness: 1,
                            color: hairline,
                          ),
                        ),
                        Wrap(
                          spacing: 14,
                          runSpacing: 4,
                          children: [
                            if (hasPeakPart)
                              Text.rich(
                                TextSpan(
                                  style: TextStyle(fontSize: 11.2, color: ink3),
                                  children: [
                                    TextSpan(text: '${tr('Пик')} '),
                                    TextSpan(
                                      text: widget.peakDayPart,
                                      style: TextStyle(
                                        color: ink2,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            if (hasTopArtist)
                              MouseRegion(
                                cursor: widget.onTapArtist != null
                                    ? SystemMouseCursors.click
                                    : SystemMouseCursors.basic,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: widget.onTapArtist,
                                  child: Text.rich(
                                    TextSpan(
                                      style: TextStyle(
                                        fontSize: 11.2,
                                        color: ink3,
                                      ),
                                      children: [
                                        TextSpan(text: '${tr('Топ артист')} '),
                                        TextSpan(
                                          text: widget.topArtistName,
                                          style: TextStyle(
                                            color: ink2,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _LiquidPolarRhythmPainter extends CustomPainter {
  const _LiquidPolarRhythmPainter({
    required this.shader,
    required this.days,
    required this.playsCount,
    required this.elapsedSec,
    required this.hoveredIdx,
    required this.hoverSwell,
    required this.isDark,
    required this.ink,
    required this.inkMuted,
    required this.bg,
    required this.isEn,
  });

  final ui.FragmentShader? shader;
  final List<double> days;
  final int playsCount;
  final double elapsedSec;
  final int hoveredIdx;
  final List<double> hoverSwell;
  final bool isDark;
  final Color ink;
  final Color inkMuted;
  final Color bg;
  final bool isEn;

  static double _easeOutCubic(double t) {
    final c = t.clamp(0.0, 1.0);
    return 1.0 - math.pow(1.0 - c, 3).toDouble();
  }

  static double _easeOutExpo(double t) {
    final c = t.clamp(0.0, 1.0);
    return c >= 1.0 ? 1.0 : 1.0 - math.pow(2.0, -10.0 * c).toDouble();
  }

  static double _smoothstep(double e0, double e1, double x) {
    final t = ((x - e0) / (e1 - e0)).clamp(0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || days.length != 7) return;

    final cx = size.width / 2.0;
    final cy = size.height / 2.0;
    final center = Offset(cx, cy);
    final minSide = math.min(size.width, size.height);
    final compactWheel = minSide < 236.0;
    final rMax = minSide * (compactWheel ? 0.34 : 0.355);
    final r0 = rMax * 0.37;
    const startAngle = -math.pi / 2.0;
    const sector = (math.pi * 2.0) / 7.0;

    final maxH = days.fold<double>(0.0, math.max);
    final sumH = days.fold<double>(0.0, (a, b) => a + b);
    var peakIdx = -1;
    if (maxH > 0) {
      peakIdx = 0;
      for (var i = 1; i < 7; i++) {
        if (days[i] > days[peakIdx]) peakIdx = i;
      }
    }

    final sweepAngle = _easeOutCubic(elapsedSec / 1.1) * math.pi * 2.0;
    final countT = _easeOutCubic(elapsedSec / 1.05);

    // Per-sector staggered bloom radii
    final radii = List<double>.generate(7, (i) {
      final localT = _easeOutExpo((elapsedSec - i * 0.065) / 0.85);
      final norm = maxH > 0 ? (days[i] / maxH).clamp(0.0, 1.0) : 0.0;
      // Organic cushion on quiet days so the 360° thermal fluid wraps gracefully
      final minFrac = maxH > 0 ? (days[i] > 0.001 ? 0.28 : 0.16) : 0.20;
      final baseSpan = (rMax - r0) * (minFrac + norm * (0.95 - minFrac));
      final swell = hoverSwell[i] * rMax * 0.055;
      return r0 + (baseSpan + swell) * localT;
    });

    // 1. Liquid Thermal Polar Field (GPU GLSL Shader or crisp fallback)
    final s = shader;
    if (s != null) {
      s
        ..setFloat(0, size.width)
        ..setFloat(1, size.height)
        ..setFloat(2, elapsedSec)
        ..setFloat(3, isDark ? 0.0 : 1.0)
        ..setFloat(4, sweepAngle)
        ..setFloat(5, hoveredIdx.toDouble())
        ..setFloat(6, r0)
        ..setFloat(7, rMax)
        ..setFloat(8, radii[0])
        ..setFloat(9, radii[1])
        ..setFloat(10, radii[2])
        ..setFloat(11, radii[3])
        ..setFloat(12, radii[4])
        ..setFloat(13, radii[5])
        ..setFloat(14, radii[6])
        ..setFloat(15, 0.0);
      canvas.drawRect(Offset.zero & size, Paint()..shader = s);
    } else {
      _paintSoftwareFallback(canvas, center, r0, rMax, radii, sweepAngle);
    }

    // 2. Soft inner center cutout so violet/cyan inner glow hugs r0 softly
    final innerCut = Paint()
      ..shader = ui.Gradient.radial(
        center,
        r0 * 1.02,
        [bg, bg, bg.withValues(alpha: 0.0)],
        const [0.0, 0.86, 1.0],
      );
    canvas.drawCircle(center, r0 * 1.02, innerCut);

    // 3. Crisp Dashed Polar Grid OVER the translucent liquid
    final rings = [
      r0,
      r0 + (rMax - r0) * 0.25,
      r0 + (rMax - r0) * 0.50,
      r0 + (rMax - r0) * 0.75,
    ];
    for (var idx = 0; idx < rings.length; idx++) {
      final rr = rings[idx];
      if (idx == 0) {
        canvas.drawArc(
          Rect.fromCircle(center: center, radius: rr),
          startAngle,
          sweepAngle,
          false,
          Paint()
            ..color = ink.withValues(alpha: isDark ? 0.38 : 0.42)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.05,
        );
      } else {
        if (isDark) {
          _drawDashedArc(
            canvas,
            center,
            rr,
            startAngle,
            sweepAngle,
            2.4,
            3.4,
            Paint()
              ..color = Colors.black.withValues(alpha: 0.42)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.25,
          );
        }
        _drawDashedArc(
          canvas,
          center,
          rr,
          startAngle,
          sweepAngle,
          2.4,
          3.4,
          Paint()
            ..color = ink.withValues(alpha: isDark ? 0.36 : 0.42)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0,
        );
      }
    }

    // Solid outer ring
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: rMax),
      startAngle,
      sweepAngle,
      false,
      Paint()
        ..color = ink.withValues(alpha: isDark ? 0.48 : 0.56)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.15,
    );

    // 7 radial dashed spokes (+ signature 12-o'clock axis tick above R!)
    for (var i = 0; i < 7; i++) {
      if (i * sector > sweepAngle + 0.05) continue;
      final a = startAngle + i * sector;
      final outerLen = i == 0 ? rMax + 9.0 : rMax;
      final p1 = Offset(cx + math.cos(a) * r0, cy + math.sin(a) * r0);
      final p2 = Offset(cx + math.cos(a) * outerLen, cy + math.sin(a) * outerLen);
      if (isDark) {
        _drawDashedLine(
          canvas,
          p1,
          p2,
          3.0,
          3.2,
          Paint()
            ..color = Colors.black.withValues(alpha: 0.44)
            ..strokeWidth = 1.25,
        );
      }
      _drawDashedLine(
        canvas,
        p1,
        p2,
        3.0,
        3.2,
        Paint()
          ..color = ink.withValues(alpha: isDark ? 0.40 : 0.46)
          ..strokeWidth = 1.0,
      );
    }

    // 4. Center metric (total weekly hours + track count, or hovered day detail)
    final dayLabels = isEn
        ? const ['MO', 'TU', 'WE', 'TH', 'FR', 'SA', 'SU']
        : const ['ПН', 'ВТ', 'СР', 'ЧТ', 'ПТ', 'СБ', 'ВС'];

    String centerBig;
    String centerSub;
    if (hoveredIdx >= 0 && hoveredIdx < 7) {
      centerBig = ProfileWeeklyRhythm.formatCompactHours(days[hoveredIdx]);
      final isPeak = hoveredIdx == peakIdx;
      centerSub = isPeak
          ? '${dayLabels[hoveredIdx]} · ${isEn ? 'PEAK' : 'ПИК'}'
          : dayLabels[hoveredIdx];
    } else {
      centerBig = ProfileWeeklyRhythm.formatCompactHours(sumH * countT);
      final pCount = (playsCount * countT).round();
      final playsWord = plural(
        pCount,
        'ТРЕК',
        'ТРЕКА',
        'ТРЕКОВ',
        'PLAY',
        'PLAYS',
      );
      centerSub = '$pCount $playsWord';
    }

    final bigTp = TextPainter(
      text: TextSpan(
        text: centerBig,
        style: TextStyle(
          fontSize: (r0 * 0.42).clamp(13.5, 20.0),
          fontWeight: FontWeight.w700,
          letterSpacing: -0.4,
          color: ink,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
    )..layout();
    bigTp.paint(
      canvas,
      Offset(cx - bigTp.width / 2, cy - bigTp.height / 2 - 6),
    );
    bigTp.dispose();

    final subTp = TextPainter(
      text: TextSpan(
        text: centerSub,
        style: TextStyle(
          fontSize: (r0 * 0.19).clamp(7.5, 9.5),
          fontWeight: FontWeight.w600,
          letterSpacing: 0.7,
          color: inkMuted,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
    )..layout();
    subTp.paint(
      canvas,
      Offset(cx - subTp.width / 2, cy + r0 * 0.28 - subTp.height / 2),
    );
    subTp.dispose();

    // 5. Outer sector labels (exact per-day time + day code)
    final labelR = rMax + (compactWheel ? 19.0 : 23.0);
    for (var i = 0; i < 7; i++) {
      final midA = startAngle + (i + 0.5) * sector;
      final appear = _smoothstep(i * sector - 0.15, i * sector + 0.35, sweepAngle);
      if (appear <= 0.02) continue;

      final lx = cx + math.cos(midA) * labelR;
      final ly = cy + math.sin(midA) * labelR;
      final isPeak = i == peakIdx;
      final isZero = days[i] <= 0.001;
      final isHov = hoveredIdx == i;
      var alpha = appear * (isZero ? 0.38 : (isPeak ? 1.0 : 0.86));
      if (hoveredIdx >= 0 && !isHov) alpha *= 0.42;

      final valTp = TextPainter(
        text: TextSpan(
          text: ProfileWeeklyRhythm.formatCompactHours(days[i] * countT),
          style: TextStyle(
            fontSize: compactWheel ? 9.6 : 10.5,
            fontWeight: isPeak || isHov ? FontWeight.w700 : FontWeight.w600,
            color: ink.withValues(alpha: alpha),
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      valTp.paint(
        canvas,
        Offset(lx - valTp.width / 2, ly - valTp.height / 2 - (compactWheel ? 4.8 : 5.5)),
      );
      valTp.dispose();

      final dayTp = TextPainter(
        text: TextSpan(
          text: dayLabels[i],
          style: TextStyle(
            fontSize: compactWheel ? 8.2 : 9.0,
            fontWeight: isPeak || isHov ? FontWeight.w700 : FontWeight.w500,
            letterSpacing: 0.5,
            color: (isPeak || isHov ? ink : inkMuted).withValues(alpha: alpha),
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      dayTp.paint(
        canvas,
        Offset(lx - dayTp.width / 2, ly - dayTp.height / 2 + (compactWheel ? 5.6 : 6.5)),
      );
      dayTp.dispose();
    }
  }

  void _paintSoftwareFallback(
    Canvas canvas,
    Offset center,
    double r0,
    double rMax,
    List<double> radii,
    double sweepAngle,
  ) {
    final path = Path();
    const steps = 120;
    for (var s = 0; s <= steps; s++) {
      final frac = s / steps;
      final ang = -math.pi / 2 + frac * sweepAngle;
      final idx = ((frac * 7).floor()).clamp(0, 6);
      final r = radii[idx];
      final pt = Offset(center.dx + math.cos(ang) * r, center.dy + math.sin(ang) * r);
      if (s == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    path.close();
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFFB85CFF).withValues(alpha: 0.45)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFFE6F49B).withValues(alpha: 0.85),
    );
  }

  void _drawDashedArc(
    Canvas canvas,
    Offset center,
    double radius,
    double startAngle,
    double sweepAngle,
    double dashLen,
    double gapLen,
    Paint paint,
  ) {
    if (radius <= 0 || sweepAngle <= 0.001) return;
    final stepAngle = (dashLen + gapLen) / radius;
    final dashAngle = dashLen / radius;
    final rect = Rect.fromCircle(center: center, radius: radius);
    var a = 0.0;
    while (a < sweepAngle) {
      final seg = math.min(dashAngle, sweepAngle - a);
      canvas.drawArc(rect, startAngle + a, seg, false, paint);
      a += stepAngle;
    }
  }

  void _drawDashedLine(
    Canvas canvas,
    Offset p1,
    Offset p2,
    double dashLen,
    double gapLen,
    Paint paint,
  ) {
    final total = (p2 - p1).distance;
    if (total <= 0.5) return;
    final dir = (p2 - p1) / total;
    var d = 0.0;
    while (d < total) {
      final end = math.min(d + dashLen, total);
      canvas.drawLine(p1 + dir * d, p1 + dir * end, paint);
      d += dashLen + gapLen;
    }
  }

  @override
  bool shouldRepaint(covariant _LiquidPolarRhythmPainter oldDelegate) =>
      oldDelegate.elapsedSec != elapsedSec ||
      oldDelegate.hoveredIdx != hoveredIdx ||
      oldDelegate.isDark != isDark ||
      oldDelegate.playsCount != playsCount ||
      oldDelegate.shader != shader ||
      oldDelegate.ink != ink ||
      oldDelegate.inkMuted != inkMuted ||
      oldDelegate.bg != bg ||
      oldDelegate.isEn != isEn ||
      !listEquals(oldDelegate.days, days) ||
      !listEquals(oldDelegate.hoverSwell, hoverSwell);
}
