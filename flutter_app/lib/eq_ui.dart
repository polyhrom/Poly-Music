import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart'
    show AndroidEqualizer, AndroidEqualizerBand, AndroidEqualizerParameters;

import 'art.dart' show artImage;
import 'audio.dart' show PolyAudioHandler, trackEqKey;
import 'confirm_dialog.dart' show showPolyConfirmDialog;
import 'flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'i18n.dart' show tr;
import 'poly_minimal_icons.dart' show PolyIconKind;
import 'poly_settings_controls.dart'
    show PolyDropdownOption, PolySettingsDropdown;
import 'settings_page.dart' show tick;
import 'src/rust/api/core.dart' show Track;

/// Reference frequencies for preset interpolation (matches Web desktop 7-band curve).
const eqPresetFreqs = <double>[
  60.0,
  150.0,
  400.0,
  1000.0,
  2400.0,
  6000.0,
  15000.0,
];

/// Metadata and frequency curve for a single equalizer preset card.
class EqPresetSpec {
  const EqPresetSpec({
    required this.label,
    required this.subtitle,
    required this.icon,
    required this.gains,
  });

  final String label;
  final String subtitle;
  final IconData icon;
  final List<double> gains;
}

/// Six balanced presets arranged in a clean 3×2 grid.
const kEqPresetSpecs = <EqPresetSpec>[
  EqPresetSpec(
    label: 'Без эффектов',
    subtitle: 'Ровный звук',
    icon: Icons.horizontal_rule_rounded,
    gains: [0, 0, 0, 0, 0, 0, 0],
  ),
  EqPresetSpec(
    label: 'Бас',
    subtitle: 'Глубокий низ',
    icon: Icons.speaker_rounded,
    gains: [6, 5, 3, 0, -2, -3, -4],
  ),
  EqPresetSpec(
    label: 'Вокал',
    subtitle: 'Чистый голос',
    icon: Icons.mic_rounded,
    gains: [-2, 0, 3, 5, 4, 1, -1],
  ),
  EqPresetSpec(
    label: 'Высокие',
    subtitle: 'Воздух и детали',
    icon: Icons.auto_awesome_rounded,
    gains: [-3, -2, 0, 2, 4, 6, 7],
  ),
  EqPresetSpec(
    label: 'Рок',
    subtitle: 'Драйв и гитары',
    icon: Icons.bolt_rounded,
    gains: [5, 3, -1, -2, 1, 4, 5],
  ),
  EqPresetSpec(
    label: 'Электроника',
    subtitle: 'Панч и объём',
    icon: Icons.graphic_eq_rounded,
    gains: [4, 2, -2, -3, 2, 3, 4],
  ),
];

/// Log-frequency interpolation from a 7-band preset curve to any hardware band [hz].
double interpolateEqPresetGain(List<double> curve, double hz) {
  if (curve.isEmpty) return 0.0;
  if (curve.length == 1 || !hz.isFinite || hz <= eqPresetFreqs.first) {
    return curve.first;
  }
  if (hz >= eqPresetFreqs.last) return curve.last;
  final maxIdx = curve.length - 1;
  for (var i = 0; i < eqPresetFreqs.length - 1; i++) {
    final a = eqPresetFreqs[i];
    final b = eqPresetFreqs[i + 1];
    if (hz <= b) {
      final k = (math.log(hz) - math.log(a)) / (math.log(b) - math.log(a));
      final g0 = curve[i.clamp(0, maxIdx)];
      final g1 = curve[(i + 1).clamp(0, maxIdx)];
      return g0 + (g1 - g0) * k;
    }
  }
  return curve.last;
}

/// Evaluates [curve] onto [centerFreqs] respecting [minDb]..[maxDb].
List<double> samplePresetForFreqs(
  List<double> curve,
  List<double> centerFreqs,
  double minDb,
  double maxDb,
) =>
    [
      for (final hz in centerFreqs)
        interpolateEqPresetGain(curve, hz).clamp(minDb, maxDb),
    ];

/// Evaluates [curve] onto [bands] respecting [minDb]..[maxDb].
List<double> samplePresetForBands(
  List<double> curve,
  List<AndroidEqualizerBand> bands,
  double minDb,
  double maxDb,
) =>
    samplePresetForFreqs(
      curve,
      [for (final b in bands) b.centerFrequency],
      minDb,
      maxDb,
    );

/// Returns the matching preset label if [gains] matches one of [kEqPresetSpecs].
String? matchEqPresetLabelForFreqs(
  List<double> gains,
  List<double> centerFreqs,
  double minDb,
  double maxDb,
) {
  if (centerFreqs.isEmpty || gains.length < centerFreqs.length) return null;
  for (final spec in kEqPresetSpecs) {
    var ok = true;
    for (var i = 0; i < centerFreqs.length; i++) {
      final target = interpolateEqPresetGain(
        spec.gains,
        centerFreqs[i],
      ).clamp(minDb, maxDb);
      if ((gains[i] - target).abs() > 0.35) {
        ok = false;
        break;
      }
    }
    if (ok) return spec.label;
  }
  return null;
}

/// Returns the matching preset label if [gains] matches one of [kEqPresetSpecs].
String? matchEqPresetLabel(
  List<double> gains,
  List<AndroidEqualizerBand> bands,
  double minDb,
  double maxDb,
) =>
    matchEqPresetLabelForFreqs(
      gains,
      [for (final b in bands) b.centerFrequency],
      minDb,
      maxDb,
    );

/// Default band center frequencies when the audio player deck hasn't activated yet.
List<double> defaultEqBandFreqs() {
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS)) {
    return const <double>[100.0, 1000.0, 8000.0];
  }
  return const <double>[60.0, 230.0, 910.0, 3600.0, 14000.0];
}

String formatEqFreqLabel(double centerFrequencyHz) {
  if (centerFrequencyHz >= 1000) {
    final khz = centerFrequencyHz / 1000.0;
    final numStr = (khz - khz.round()).abs() < 0.08
        ? khz.round().toString()
        : khz.toStringAsFixed(1);
    return '$numStr ${tr('кГц')}';
  }
  return '${centerFrequencyHz.round()} ${tr('Гц')}';
}

String formatEqDbLabel(double gain) {
  if (gain.abs() < 0.05) return '0.0';
  return gain > 0 ? '+${gain.toStringAsFixed(1)}' : gain.toStringAsFixed(1);
}

enum EqScopeMode { universal, track }

bool _listClose(List<double> a, List<double> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if ((a[i] - b[i]).abs() > 0.005) return false;
  }
  return true;
}

/// Subtle backdrop scale grid (`+12`, `0`, `-12`) and smooth translucent curve
/// passing directly through the center of every vertical fader thumb.
class _EqStudioBackdropPainter extends CustomPainter {
  const _EqStudioBackdropPainter({
    required this.gains,
    required this.minDb,
    required this.maxDb,
    required this.padV,
    required this.accentColor,
    required this.gridColor,
  });

  final List<double> gains;
  final double minDb;
  final double maxDb;
  final double padV;
  final Color accentColor;
  final Color gridColor;

  void _drawDashedHLine(Canvas canvas, double y, double width, Paint paint) {
    const dash = 4.0;
    const gap = 4.0;
    for (double x = 0; x < width; x += dash + gap) {
      canvas.drawLine(
        Offset(x, y),
        Offset(math.min(x + dash, width), y),
        paint,
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (gains.isEmpty || size.width <= 4 || size.height <= padV * 2 + 4) return;
    final range = (maxDb - minDb).abs() < 0.1 ? 24.0 : (maxDb - minDb);
    final usableH = size.height - padV * 2;

    double yForDb(double db) {
      final clamped = db.clamp(minDb, maxDb);
      final frac = (clamped - minDb) / range;
      return padV + (1.0 - frac) * usableH;
    }

    final zeroY = yForDb(0.0);

    // Dashed horizontal scale lines at +maxDb, 0 dB, and -minDb.
    final outerGrid = Paint()
      ..color = gridColor
      ..strokeWidth = 1.0;
    final zeroGrid = Paint()
      ..color = accentColor.withValues(alpha: 0.30)
      ..strokeWidth = 1.05;
    _drawDashedHLine(canvas, padV, size.width, outerGrid);
    _drawDashedHLine(canvas, zeroY, size.width, zeroGrid);
    _drawDashedHLine(canvas, size.height - padV, size.width, outerGrid);

    // Compute exact dead-center coordinates of every fader thumb.
    final n = gains.length;
    final colW = size.width / n;
    final pts = <Offset>[
      for (var i = 0; i < n; i++)
        Offset((i + 0.5) * colW, yForDb(gains[i])),
    ];

    final path = Path()..moveTo(pts.first.dx, pts.first.dy);
    if (pts.length == 1) {
      path.lineTo(size.width, pts.first.dy);
    } else {
      for (var i = 0; i < pts.length - 1; i++) {
        final p1 = pts[i];
        final p2 = pts[i + 1];
        final midX = (p1.dx + p2.dx) * 0.5;
        path.cubicTo(midX, p1.dy, midX, p2.dy, p2.dx, p2.dy);
      }
    }

    final fillPath = Path.from(path)
      ..lineTo(pts.last.dx, zeroY)
      ..lineTo(pts.first.dx, zeroY)
      ..close();

    final fillShader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        accentColor.withValues(alpha: 0.22),
        accentColor.withValues(alpha: 0.05),
        accentColor.withValues(alpha: 0.16),
      ],
      stops: const [0.0, 0.5, 1.0],
    ).createShader(Rect.fromLTWH(0, padV, size.width, usableH));

    canvas.drawPath(fillPath, Paint()..shader = fillShader);

    canvas.drawPath(
      path,
      Paint()
        ..color = accentColor.withValues(alpha: 0.44)
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _EqStudioBackdropPainter oldDelegate) =>
      oldDelegate.accentColor != accentColor ||
      oldDelegate.gridColor != gridColor ||
      oldDelegate.minDb != minDb ||
      oldDelegate.maxDb != maxDb ||
      !_listClose(oldDelegate.gains, gains);
}

/// Custom vertical bi-directional studio fader: fills upward from 0 dB when
/// positive and downward from 0 dB when negative, with glowing white thumb.
class _BiDirectionalEqFader extends StatelessWidget {
  const _BiDirectionalEqFader({
    required this.value,
    required this.minDb,
    required this.maxDb,
    required this.padV,
    required this.label,
    required this.onChanged,
  });

  final double value;
  final double minDb;
  final double maxDb;
  final double padV;
  final String label;
  final ValueChanged<double> onChanged;

  void _handleLocalDy(double dy, double height) {
    final usableH = math.max(1.0, height - padV * 2);
    final rel = ((dy - padV) / usableH).clamp(0.0, 1.0);
    var db = minDb + (1.0 - rel) * (maxDb - minDb);
    db = (db * 2.0).round() / 2.0; // 0.5 dB precision
    if (db.abs() < 0.30) db = 0.0; // subtle magnetic snap to 0 dB
    final next = db.clamp(minDb, maxDb);
    if ((next - value).abs() < 1e-6) return;
    onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final range = (maxDb - minDb).abs() < 0.1 ? 24.0 : (maxDb - minDb);
    final frac = ((value.clamp(minDb, maxDb) - minDb) / range).clamp(0.0, 1.0);
    final zeroFrac = ((0.0 - minDb) / range).clamp(0.0, 1.0);

    return Semantics(
      label: label,
      value: '${formatEqDbLabel(value)} dB',
      slider: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final h = constraints.maxHeight;
          final usableH = math.max(1.0, h - padV * 2);
          final thumbY = padV + (1.0 - frac) * usableH;
          final zeroY = padV + (1.0 - zeroFrac) * usableH;
          final fillTop = math.min(thumbY, zeroY);
          final fillHeight = (thumbY - zeroY).abs();

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _handleLocalDy(d.localPosition.dy, h),
            onVerticalDragStart: (d) => _handleLocalDy(d.localPosition.dy, h),
            onVerticalDragUpdate: (d) => _handleLocalDy(d.localPosition.dy, h),
            onDoubleTap: () {
              tick();
              if (value.abs() < 1e-6) return;
              onChanged(0.0);
            },
            child: SizedBox(
              width: double.infinity,
              height: h,
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.center,
                children: [
                  // Base vertical track
                  Positioned(
                    top: padV,
                    bottom: padV,
                    child: Container(
                      width: 3.5,
                      decoration: BoxDecoration(
                        color: ink.withValues(alpha: isDark ? 0.13 : 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                  // Subtle 0 dB center notch
                  Positioned(
                    top: zeroY - 0.5,
                    child: Container(
                      width: 12,
                      height: 1,
                      color: ink.withValues(alpha: 0.22),
                    ),
                  ),
                  // Bi-directional monochrome active bar (from 0 dB to thumb)
                  if (fillHeight > 0.5)
                    Positioned(
                      top: fillTop,
                      height: fillHeight,
                      child: Container(
                        width: 3.5,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          color: ink,
                        ),
                      ),
                    ),
                  // Crisp pure monochrome thumb
                  Positioned(
                    top: thumbY - 7.5,
                    child: Container(
                      width: 15,
                      height: 15,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: ink,
                        boxShadow: [
                          BoxShadow(
                            color: ink.withValues(alpha: isDark ? 0.30 : 0.22),
                            blurRadius: 10,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Clean 3×2 monochrome equalizer preset grid in Flow Surface style.
class EqPresetCardGrid extends StatelessWidget {
  const EqPresetCardGrid({
    super.key,
    required this.activePreset,
    required this.onSelect,
    this.compact = false,
  });

  final String? activePreset;
  final ValueChanged<EqPresetSpec> onSelect;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final rows = <List<EqPresetSpec>>[
      kEqPresetSpecs.sublist(0, 3),
      kEqPresetSpecs.sublist(3, 6),
    ];

    Widget buildCard(EqPresetSpec spec) {
      final selected = activePreset == spec.label;
      return Expanded(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () => onSelect(spec),
            borderRadius: BorderRadius.circular(10),
            hoverColor: ink.withValues(alpha: 0.05),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              padding: EdgeInsets.fromLTRB(
                compact ? 10 : 12,
                compact ? 9 : 11,
                compact ? 10 : 12,
                compact ? 9 : 11,
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                color: selected
                    ? ink.withValues(alpha: isDark ? 0.085 : 0.075)
                    : ink.withValues(alpha: isDark ? 0.028 : 0.025),
                border: Border.all(
                  width: 1.0,
                  color: selected
                      ? ink.withValues(alpha: isDark ? 0.78 : 0.72)
                      : ink.withValues(alpha: isDark ? 0.085 : 0.10),
                ),
              ),
              child: Stack(
                children: [
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: EdgeInsets.only(right: selected ? 10 : 0),
                        child: Text(
                          tr(spec.label),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: compact ? 12 : 12.6,
                            fontWeight: FontWeight.w700,
                            color: selected
                                ? ink
                                : ink.withValues(alpha: isDark ? 0.84 : 0.86),
                            height: 1.2,
                          ),
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        tr(spec.subtitle),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 10.4 : 10.8,
                          color: ink.withValues(alpha: isDark ? 0.42 : 0.50),
                          height: 1.2,
                        ),
                      ),
                    ],
                  ),
                  if (selected)
                    Positioned(
                      top: 2,
                      right: 0,
                      child: Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: ink,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var r = 0; r < rows.length; r++) ...[
          if (r > 0) const SizedBox(height: 8),
          Row(
            children: [
              for (var c = 0; c < rows[r].length; c++) ...[
                if (c > 0) const SizedBox(width: 8),
                buildCard(rows[r][c]),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

/// Complete equalizer UI supporting Universal and Per-Track presets with
/// minimal preset cards and a studio bi-directional fader console.
class PolyEqualizerPanel extends StatefulWidget {
  const PolyEqualizerPanel({
    super.key,
    required this.handler,
    required this.eq,
    required this.params,
    this.compact = false,
    this.onClose,
    this.showHeader = true,
  });

  final PolyAudioHandler? handler;
  final AndroidEqualizer? eq;
  final AndroidEqualizerParameters? params;
  final bool compact;
  final VoidCallback? onClose;
  final bool showHeader;

  @override
  State<PolyEqualizerPanel> createState() => _PolyEqualizerPanelState();
}

class _PolyEqualizerPanelState extends State<PolyEqualizerPanel> {
  late EqScopeMode _mode;
  AndroidEqualizerParameters? _liveParams;
  List<double> _localGains = <double>[];
  String? _lastTrackKey;
  StreamSubscription<dynamic>? _mediaSub;
  Timer? _dragCommitTimer;
  List<double>? _pendingDragGains;
  DateTime _lastDragCommitAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _commitDepth = 0;

  AndroidEqualizerParameters? get _params => _liveParams ?? widget.params;

  List<double> get _bandFreqs {
    final p = _params;
    if (p != null && p.bands.isNotEmpty) {
      return [for (final b in p.bands) b.centerFrequency];
    }
    return defaultEqBandFreqs();
  }

  double get _minDb => _params?.minDecibels ?? -12.0;
  double get _maxDb => _params?.maxDecibels ?? 12.0;

  Track? get _currentTrack {
    try {
      return widget.handler?.current;
    } catch (_) {
      return null;
    }
  }

  bool _hasTrackOverride(Track? t) {
    if (t == null) return false;
    try {
      return widget.handler?.hasTrackEq(t) ?? false;
    } catch (_) {
      return false;
    }
  }

  List<double> _readModeGains(EqScopeMode mode, Track? track) {
    final freqs = _bandFreqs;
    final count = freqs.length;
    if (count == 0) return const <double>[];
    final h = widget.handler;
    if (h != null) {
      try {
        if (mode == EqScopeMode.track && track != null) {
          final custom = h.trackEqGains(track, count);
          if (custom != null) return List<double>.of(custom);
        }
        return List<double>.of(h.universalEqGains(count));
      } catch (_) {}
    }
    final bands = _params?.bands;
    if (bands != null && bands.length == count) {
      return [for (final b in bands) b.gain];
    }
    return List<double>.filled(count, 0.0);
  }

  @override
  void initState() {
    super.initState();
    _liveParams = widget.params;
    final cur = _currentTrack;
    _lastTrackKey = cur != null ? trackEqKey(cur) : null;
    _mode = _hasTrackOverride(cur) ? EqScopeMode.track : EqScopeMode.universal;
    _localGains = _readModeGains(_mode, cur);

    if (_liveParams == null && widget.eq != null) {
      unawaited(
        widget.eq!.parameters.then((resolved) {
          if (!mounted) return;
          setState(() {
            _liveParams = resolved;
            _localGains = _readModeGains(_mode, _currentTrack);
          });
        }).catchError((_) {}),
      );
    }

    final h = widget.handler;
    if (h != null) {
      try {
        h.eqVersion.addListener(_onExternalEqChange);
      } catch (_) {}
      try {
        _mediaSub = h.mediaItem.listen((_) => _onTrackChanged());
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _dragCommitTimer?.cancel();
    _dragCommitTimer = null;
    final pending = _pendingDragGains;
    _pendingDragGains = null;
    if (pending != null) {
      unawaited(_pushGainsToHandler(pending));
    }
    try {
      widget.handler?.eqVersion.removeListener(_onExternalEqChange);
    } catch (_) {}
    _mediaSub?.cancel();
    super.dispose();
  }

  void _onTrackChanged() {
    if (!mounted) return;
    final cur = _currentTrack;
    final key = cur != null ? trackEqKey(cur) : null;
    if (key == _lastTrackKey) return;
    _lastTrackKey = key;
    _dragCommitTimer?.cancel();
    _dragCommitTimer = null;
    _pendingDragGains = null;
    setState(() {
      if (cur == null) {
        _mode = EqScopeMode.universal;
      } else if (_hasTrackOverride(cur)) {
        _mode = EqScopeMode.track;
      }
      _localGains = _readModeGains(_mode, cur);
    });
  }

  void _onExternalEqChange() {
    if (!mounted || _commitDepth > 0 || _pendingDragGains != null) return;
    final cur = _currentTrack;
    setState(() {
      _localGains = _readModeGains(_mode, cur);
    });
  }

  void _selectMode(EqScopeMode next) {
    if (_mode == next) return;
    tick();
    _dragCommitTimer?.cancel();
    _dragCommitTimer = null;
    _pendingDragGains = null;
    final cur = _currentTrack;
    setState(() {
      _mode = next;
      _localGains = _readModeGains(next, cur);
    });
  }

  Future<void> _pushGainsToHandler(List<double> clamped) async {
    _lastDragCommitAt = DateTime.now();
    _commitDepth++;
    try {
      final h = widget.handler;
      final cur = _currentTrack;
      if (_mode == EqScopeMode.track && cur != null && h != null) {
        await h.setTrackEqGains(cur, clamped);
        return;
      }
      if (h != null) {
        await h.setUniversalEqGains(clamped);
        return;
      }
      final params = _params;
      if (params != null && params.bands.isNotEmpty) {
        await widget.eq?.setEnabled(clamped.any((g) => g.abs() > 0.05)).catchError((_) {});
        for (var i = 0; i < params.bands.length && i < clamped.length; i++) {
          try {
            await params.bands[i].setGain(clamped[i]);
          } catch (_) {}
        }
      }
    } catch (_) {
      // Hardware/platform EQ sessions can fail transiently when audio focus drops.
    } finally {
      _commitDepth = math.max(0, _commitDepth - 1);
    }
  }

  void _scheduleDragCommit(List<double> nextGains) {
    final freqs = _bandFreqs;
    if (freqs.isEmpty) return;
    final minDb = _minDb;
    final maxDb = _maxDb;
    final clamped = [
      for (final g in nextGains) g.clamp(minDb, maxDb),
    ];
    if (mounted) {
      setState(() => _localGains = clamped);
    }

    final now = DateTime.now();
    final elapsedMs = now.difference(_lastDragCommitAt).inMilliseconds;
    if (_dragCommitTimer == null && elapsedMs >= 35) {
      _pendingDragGains = null;
      unawaited(_pushGainsToHandler(clamped));
      return;
    }
    _pendingDragGains = clamped;
    _dragCommitTimer ??= Timer(
      Duration(milliseconds: math.max(10, 35 - elapsedMs)),
      () {
        _dragCommitTimer = null;
        final toPush = _pendingDragGains;
        _pendingDragGains = null;
        if (toPush != null) {
          unawaited(_pushGainsToHandler(toPush));
        }
      },
    );
  }

  Future<void> _commitGains(List<double> nextGains) async {
    final freqs = _bandFreqs;
    if (freqs.isEmpty) return;
    _dragCommitTimer?.cancel();
    _dragCommitTimer = null;
    _pendingDragGains = null;
    final minDb = _minDb;
    final maxDb = _maxDb;
    final clamped = [
      for (final g in nextGains) g.clamp(minDb, maxDb),
    ];
    if (mounted) {
      setState(() => _localGains = clamped);
    }
    await _pushGainsToHandler(clamped);
  }

  Future<void> _applyPreset(EqPresetSpec spec) async {
    final freqs = _bandFreqs;
    if (freqs.isEmpty) return;
    if (_mode == EqScopeMode.track && _currentTrack == null) return;
    tick();
    final sampled = samplePresetForFreqs(
      spec.gains,
      freqs,
      _minDb,
      _maxDb,
    );
    await _commitGains(sampled);
  }

  Future<void> _clearTrackOverride() async {
    final h = widget.handler;
    final cur = _currentTrack;
    if (h == null || cur == null) return;
    tick();
    await h.clearTrackEq(cur);
    if (mounted) {
      setState(() {
        _localGains = _readModeGains(_mode, cur);
      });
    }
  }

  Future<void> _resetCurrentScope() async {
    final freqs = _bandFreqs;
    if (freqs.isEmpty) return;
    final cur = _currentTrack;

    if (_mode == EqScopeMode.track) {
      if (cur == null) return;
      if (_hasTrackOverride(cur)) {
        await _clearTrackOverride();
      } else {
        await _commitGains(List<double>.filled(freqs.length, 0.0));
      }
      return;
    }

    final hasAny = _localGains.any((g) => g.abs() > 0.05);
    if (hasAny) {
      if (!await showPolyConfirmDialog(
        context,
        title: tr('Сбросить эквалайзер?'),
        message: tr('Все полосы эквалайзера вернутся к 0 дБ.'),
        isDanger: false,
      )) {
        return;
      }
      if (!mounted) return;
    }
    tick();
    await _commitGains(List<double>.filled(freqs.length, 0.0));
  }

  Widget _buildScopeSwitcher(ColorScheme cs, Track? cur, bool curHasCustom) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);

    Widget tab({
      required EqScopeMode value,
      required String label,
      bool showDot = false,
    }) {
      final selected = _mode == value;
      final fg = selected ? ink : ink.withValues(alpha: isDark ? 0.46 : 0.52);
      return InkWell(
        onTap: () => _selectMode(value),
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.transparent,
        hoverColor: Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: AnimatedDefaultTextStyle(
                      duration: const Duration(milliseconds: 160),
                      curve: Curves.easeOutCubic,
                      style: DefaultTextStyle.of(context).style.copyWith(
                            fontSize: 13.5,
                            fontWeight:
                                selected ? FontWeight.w600 : FontWeight.w500,
                            letterSpacing: -0.15,
                            color: fg,
                          ),
                      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  if (showDot) ...[
                    const SizedBox(width: 6),
                    Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        color: ink,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 9),
              AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                height: 2.0,
                width: selected ? 28.0 : 0.0,
                decoration: BoxDecoration(
                  color: ink,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: hairline, width: 1)),
      ),
      child: Row(
        children: [
          Flexible(
            child: tab(value: EqScopeMode.universal, label: tr('Для всех треков')),
          ),
          const SizedBox(width: 16),
          Flexible(
            child: tab(
              value: EqScopeMode.track,
              label: tr('Для этого трека'),
              showDot: curHasCustom,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildContextStrip(ColorScheme cs, Track? cur, bool curHasCustom) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.50 : 0.56);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);

    if (_mode == EqScopeMode.track) {
      if (cur == null) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: ink.withValues(alpha: 0.03),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: hairline),
          ),
          child: Row(
            children: [
              Icon(Icons.info_outline_rounded, size: 16, color: inkSoft),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  tr('Включите трек, чтобы сохранить для него свой пресет эквалайзера'),
                  style: TextStyle(fontSize: 12.2, color: inkSoft, height: 1.35),
                ),
              ),
            ],
          ),
        );
      }

      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: curHasCustom ? 0.055 : 0.03),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: curHasCustom ? ink.withValues(alpha: 0.22) : hairline,
          ),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                width: 34,
                height: 34,
                child: (cur.artwork != null && cur.artwork!.isNotEmpty)
                    ? artImage(cur.artwork!, size: 34)
                    : ColoredBox(
                        color: ink.withValues(alpha: 0.08),
                        child: Icon(
                          Icons.music_note_rounded,
                          size: 16,
                          color: inkSoft,
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    cur.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.8,
                      fontWeight: FontWeight.w700,
                      color: ink,
                    ),
                  ),
                  Text(
                    cur.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.4, color: inkSoft),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: curHasCustom
                    ? ink.withValues(alpha: 0.10)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: hairline),
              ),
              child: Text(
                curHasCustom ? tr('Свой пресет') : tr('Общий звук'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: curHasCustom ? ink : inkSoft,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (cur != null && curHasCustom) {
      return Container(
        padding: const EdgeInsets.fromLTRB(12, 7, 8, 7),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: hairline),
        ),
        child: Row(
          children: [
            Icon(Icons.tune_rounded, size: 15, color: inkSoft),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                tr('У текущего трека активен свой пресет'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: ink.withValues(alpha: 0.84),
                ),
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: ink,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              onPressed: _clearTrackOverride,
              child: Text(
                tr('Отключить'),
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      );
    }

    return const SizedBox.shrink();
  }

  Widget _buildStudioConsole(
    ColorScheme cs,
    List<double> freqs,
    List<double> effectiveGains,
    double minDb,
    double maxDb,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.46 : 0.54);
    final inkMute = ink.withValues(alpha: isDark ? 0.34 : 0.42);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.10);
    final scaleWidth = widget.compact ? 26.0 : 30.0;
    final stageHeight = widget.compact ? 144.0 : 158.0;
    const padV = 11.0;
    final maxLabel = '+${maxDb.round()}';
    final minLabel = '${minDb.round()}';

    return Container(
      padding: EdgeInsets.fromLTRB(
        widget.compact ? 10 : 12,
        14,
        widget.compact ? 10 : 14,
        14,
      ),
      decoration: BoxDecoration(
        color: ink.withValues(alpha: isDark ? 0.022 : 0.02),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: hairline, width: 1),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              SizedBox(width: scaleWidth),
              Expanded(
                child: Row(
                  children: [
                    for (var i = 0; i < freqs.length; i++)
                      Expanded(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: effectiveGains[i].abs() > 0.05
                                  ? ink.withValues(alpha: isDark ? 0.13 : 0.10)
                                  : ink.withValues(alpha: isDark ? 0.055 : 0.045),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              formatEqDbLabel(effectiveGains[i]),
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: widget.compact ? 10.5 : 11,
                                fontWeight: FontWeight.w600,
                                color: effectiveGains[i].abs() > 0.05
                                    ? ink
                                    : inkSoft,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: stageHeight,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: scaleWidth,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Text(
                            maxLabel,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: inkMute,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Text(
                            '0',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: ink.withValues(alpha: 0.80),
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Text(
                            minLabel,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: inkMute,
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
                Expanded(
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: CustomPaint(
                          painter: _EqStudioBackdropPainter(
                            gains: effectiveGains,
                            minDb: minDb,
                            maxDb: maxDb,
                            padV: padV,
                            accentColor: ink,
                            gridColor: hairline,
                          ),
                        ),
                      ),
                      Positioned.fill(
                        child: Row(
                          children: [
                            for (var i = 0; i < freqs.length; i++)
                              Expanded(
                                child: _BiDirectionalEqFader(
                                  value: effectiveGains[i],
                                  minDb: minDb,
                                  maxDb: maxDb,
                                  padV: padV,
                                  label: formatEqFreqLabel(freqs[i]),
                                  onChanged: (v) {
                                    final next =
                                        List<double>.of(effectiveGains);
                                    next[i] = v;
                                    _scheduleDragCommit(next);
                                  },
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              SizedBox(width: scaleWidth),
              Expanded(
                child: Row(
                  children: [
                    for (var i = 0; i < freqs.length; i++)
                      Expanded(
                        child: Text(
                          formatEqFreqLabel(freqs[i]),
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: widget.compact ? 10.5 : 11,
                            fontWeight: FontWeight.w500,
                            color: inkSoft,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.50 : 0.56);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final freqs = _bandFreqs;
    final minDb = _minDb;
    final maxDb = _maxDb;
    final cur = _currentTrack;
    final curHasCustom = _hasTrackOverride(cur);
    final controlsDisabled = _mode == EqScopeMode.track && cur == null;

    final effectiveGains = List<double>.generate(
      freqs.length,
      (i) => (i < _localGains.length ? _localGains[i] : 0.0)
          .clamp(minDb, maxDb),
      growable: false,
    );

    final matchedPreset = !controlsDisabled
        ? matchEqPresetLabelForFreqs(
            effectiveGains,
            freqs,
            minDb,
            maxDb,
          )
        : null;

    final plasmaTarget = FlowPlasmaTarget(
      centerX: 0.86,
      centerY: 0.07,
      spread: 0.54,
      intensity: _mode == EqScopeMode.track ? 0.64 : 0.72,
      paletteMix: _mode == EqScopeMode.track ? 1.0 : 0.0,
      safeLeftPx: 270,
      minSafeLeft: 0.54,
      maxSafeLeft: 0.68,
    );

    final body = SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        widget.compact ? 18 : 26,
        widget.showHeader ? 22 : 12,
        widget.compact ? 18 : 26,
        22,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.showHeader) ...[
            LayoutBuilder(
              builder: (context, hc) {
                final narrowHeader = widget.compact || hc.maxWidth < 380;
                final presetDropdown = (freqs.isNotEmpty && !controlsDisabled)
                    ? PolySettingsDropdown<String>(
                        value: matchedPreset ?? '__custom__',
                        minMenuWidth: 190,
                        options: [
                          if (matchedPreset == null)
                            PolyDropdownOption<String>(
                              value: '__custom__',
                              label: tr('Ручная'),
                              subtitle: tr('Своя кривая'),
                              iconKind: PolyIconKind.eq,
                            ),
                          for (final spec in kEqPresetSpecs)
                            PolyDropdownOption<String>(
                              value: spec.label,
                              label: tr(spec.label),
                              subtitle: tr(spec.subtitle),
                              iconKind: PolyIconKind.eq,
                            ),
                        ],
                        onChanged: (val) {
                          for (final spec in kEqPresetSpecs) {
                            if (spec.label == val) {
                              unawaited(_applyPreset(spec));
                              break;
                            }
                          }
                        },
                      )
                    : null;

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                tr('Эквалайзер'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: widget.compact ? 20 : 22,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.55,
                                  height: 1.15,
                                  color: ink,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                matchedPreset != null
                                    ? tr(matchedPreset)
                                    : tr('Ручная настройка'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: inkSoft,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (!narrowHeader && presetDropdown != null) ...[
                          const SizedBox(width: 8),
                          Flexible(
                            flex: 0,
                            child: presetDropdown,
                          ),
                        ],
                        if (widget.onClose != null) ...[
                          const SizedBox(width: 8),
                          Material(
                            color: subtleBg,
                            shape: const CircleBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: widget.onClose,
                              child: SizedBox(
                                width: 30,
                                height: 30,
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 15,
                                  color: inkSoft,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (narrowHeader && presetDropdown != null) ...[
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: presetDropdown,
                      ),
                    ],
                  ],
                );
              },
            ),
            const SizedBox(height: 16),
          ],
          if (freqs.isEmpty) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 28),
              child: Text(
                tr('Эквалайзер сейчас недоступен.'),
                textAlign: TextAlign.center,
                style: TextStyle(color: inkSoft),
              ),
            ),
            if (widget.onClose != null)
              Align(
                alignment: Alignment.centerRight,
                child: Material(
                  color: ink,
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: widget.onClose,
                    borderRadius: BorderRadius.circular(999),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 10,
                      ),
                      child: Text(
                        tr('Закрыть'),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: priFg,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ] else ...[
            _buildScopeSwitcher(cs, cur, curHasCustom),
            if (_mode == EqScopeMode.track || curHasCustom) ...[
              const SizedBox(height: 12),
              _buildContextStrip(cs, cur, curHasCustom),
            ],
            const SizedBox(height: 16),
            Opacity(
              opacity: controlsDisabled ? 0.45 : 1.0,
              child: IgnorePointer(
                ignoring: controlsDisabled,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    EqPresetCardGrid(
                      activePreset: matchedPreset,
                      compact: widget.compact,
                      onSelect: (spec) => unawaited(_applyPreset(spec)),
                    ),
                    const SizedBox(height: 16),
                    _buildStudioConsole(
                      cs,
                      freqs,
                      effectiveGains,
                      minDb,
                      maxDb,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Material(
                  color: subtleBg,
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: controlsDisabled ? null : _resetCurrentScope,
                    borderRadius: BorderRadius.circular(999),
                    hoverColor: ink.withValues(alpha: 0.10),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 15,
                        vertical: 9,
                      ),
                      child: Text(
                        _mode == EqScopeMode.track && curHasCustom
                            ? tr('Убрать для трека')
                            : tr('Сбросить'),
                        style: TextStyle(
                          fontSize: 12.6,
                          fontWeight: FontWeight.w600,
                          color: controlsDisabled
                              ? ink.withValues(alpha: 0.30)
                              : ink.withValues(alpha: 0.86),
                        ),
                      ),
                    ),
                  ),
                ),
                const Spacer(),
                if (widget.onClose != null)
                  Container(
                    decoration: BoxDecoration(
                      color: ink,
                      borderRadius: BorderRadius.circular(999),
                      boxShadow: [
                        BoxShadow(
                          color: ink.withValues(alpha: isDark ? 0.10 : 0.12),
                          blurRadius: 12,
                        ),
                      ],
                    ),
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(999),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: widget.onClose,
                        borderRadius: BorderRadius.circular(999),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 22,
                            vertical: 10,
                          ),
                          child: Text(
                            tr('Готово'),
                            style: TextStyle(
                              fontSize: 13.2,
                              fontWeight: FontWeight.w600,
                              color: priFg,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );

    if (!widget.showHeader) {
      return body;
    }

    return ColoredBox(
      color: bg,
      child: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: FlowSurfaceCanvas(
                mode: FlowSurfaceMode.halftoneWave,
                isLight: !isDark,
                plasmaTarget: plasmaTarget,
              ),
            ),
          ),
          body,
        ],
      ),
    );
  }
}
