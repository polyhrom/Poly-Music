// Poly Music — Spring-Physics Radial Arc Wheel Source Picker for Search
// Collapsed compact matte pill that symmetrically blooms into a curved radial
// dial with fine arc ticks, mouse-wheel/touch inertia, rubber-band bounds, and
// critically-damped spring settle. Works identically on Desktop & Mobile.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart'
    show HapticFeedback, KeyDownEvent, LogicalKeyboardKey;

import 'i18n.dart';

class SearchSourceOption {
  const SearchSourceOption({
    required this.id,
    required this.label,
    required this.badgeColor,
  });

  final String id;
  final String label;
  final Color badgeColor;
}

class SearchSourceWheelPicker extends StatefulWidget {
  const SearchSourceWheelPicker({
    super.key,
    required this.selectedId,
    required this.onSelected,
    this.resultCount,
    this.compact = false,
    this.inlineIconOnly = false,
    this.options,
    this.enableCustomPreset = false,
    this.customLabel,
    this.customTooltip,
    this.onConfigureCustom,
  });

  /// Active source id: `'all'`, `'soundcloud'`, `'youtube'`, `'bandcamp'`, `'spotify'`, `'custom'`.
  final String selectedId;
  final ValueChanged<String> onSelected;
  final int? resultCount;
  final bool compact;
  final bool inlineIconOnly;
  final List<SearchSourceOption>? options;
  final bool enableCustomPreset;
  final String? customLabel;
  final String? customTooltip;
  final VoidCallback? onConfigureCustom;

  static List<SearchSourceOption> buildOptions({
    bool includeCustom = false,
    String? customLabel,
  }) =>
      [
        SearchSourceOption(
          id: 'all',
          label: tr('Все источники'),
          badgeColor: const Color(0xFF2A2D36),
        ),
        const SearchSourceOption(
          id: 'soundcloud',
          label: 'SoundCloud',
          badgeColor: Color(0xFFFF5500),
        ),
        const SearchSourceOption(
          id: 'youtube',
          label: 'YouTube',
          badgeColor: Color(0xFFFF1F3D),
        ),
        const SearchSourceOption(
          id: 'bandcamp',
          label: 'Bandcamp',
          badgeColor: Color(0xFF1DA0C3),
        ),
        const SearchSourceOption(
          id: 'spotify',
          label: 'Spotify',
          badgeColor: Color(0xFF1DB954),
        ),
        if (includeCustom)
          SearchSourceOption(
            id: 'custom',
            label: (customLabel != null && customLabel.trim().isNotEmpty)
                ? customLabel.trim()
                : tr('Своё'),
            badgeColor: const Color(0xFF232530),
          ),
      ];

  @override
  State<SearchSourceWheelPicker> createState() =>
      _SearchSourceWheelPickerState();
}

class _SearchSourceWheelPickerState extends State<SearchSourceWheelPicker>
    with WidgetsBindingObserver {
  final GlobalKey _anchorKey = GlobalKey();
  OverlayEntry? _entry;
  ScrollPosition? _scrollPos;
  double _openScrollOffset = 0.0;
  bool _hovered = false;

  void _onAncestorScroll() {
    final pos = _scrollPos;
    if (pos == null || _entry == null) return;
    if ((pos.pixels - _openScrollOffset).abs() > 4.0) {
      _removeOverlay();
    }
  }

  @override
  void didChangeMetrics() {
    if (_entry != null) _removeOverlay();
  }

  void _detachScroll() {
    _scrollPos?.removeListener(_onAncestorScroll);
    _scrollPos = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  void _openOverlay() {
    if (_entry != null) return;
    final box = _anchorKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final origin = box.localToGlobal(Offset.zero);
    final anchorRect = origin & box.size;
    final options = widget.options ??
        SearchSourceWheelPicker.buildOptions(
          includeCustom: widget.enableCustomPreset,
          customLabel: widget.customLabel,
        );
    final initialIdx = math.max(
      0,
      options.indexWhere((o) => o.id == widget.selectedId),
    );

    _detachScroll();
    final scrollPos = Scrollable.maybeOf(context)?.position;
    if (scrollPos != null) {
      _scrollPos = scrollPos;
      _openScrollOffset = scrollPos.pixels;
      scrollPos.addListener(_onAncestorScroll);
    }
    WidgetsBinding.instance.addObserver(this);

    _entry = OverlayEntry(
      builder: (overlayCtx) => _RadialWheelOverlay(
        anchorRect: anchorRect,
        anchorBelow: widget.inlineIconOnly,
        options: options,
        initialIndex: initialIdx,
        onCommit: (id) {
          if (id != widget.selectedId) {
            widget.onSelected(id);
          }
        },
        onConfigureCustom: widget.enableCustomPreset
            ? widget.onConfigureCustom
            : null,
        onDismissed: _removeOverlay,
      ),
    );
    Overlay.of(context, rootOverlay: true).insert(_entry!);
  }

  void _removeOverlay({bool rebuild = true}) {
    _detachScroll();
    _entry?.remove();
    _entry = null;
    if (rebuild && mounted) setState(() {});
  }

  @override
  void dispose() {
    _removeOverlay(rebuild: false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final inkMuted = ink.withValues(alpha: isDark ? 0.48 : 0.50);
    final bg = isDark
        ? (_hovered ? const Color(0xFF111114) : const Color(0xFF08080A))
        : (_hovered ? const Color(0xFFFFFFFF) : const Color(0xFFFCFBF8));
    final border = isDark
        ? Colors.white.withValues(alpha: _hovered ? 0.18 : 0.11)
        : const Color(0xFF111214).withValues(alpha: _hovered ? 0.14 : 0.08);

    final options = widget.options ??
        SearchSourceWheelPicker.buildOptions(
          includeCustom: widget.enableCustomPreset,
          customLabel: widget.customLabel,
        );
    final current = options.firstWhere(
      (o) => o.id == widget.selectedId,
      orElse: () => options.first,
    );

    final tooltipMsg = (current.id == 'custom' &&
            widget.customTooltip != null &&
            widget.customTooltip!.trim().isNotEmpty)
        ? widget.customTooltip!
        : current.label;

    if (widget.inlineIconOnly) {
      final btnH = widget.compact ? 44.0 : 46.0;
      final isOpen = _entry != null;
      final activeBg = isDark
          ? (isOpen ? const Color(0xFF121216) : const Color(0xFF09090B))
          : (isOpen ? const Color(0xFFFFFFFF) : const Color(0xFFFCFBF8));
      final activeBorder = isDark
          ? Colors.white.withValues(alpha: isOpen ? 0.34 : (_hovered ? 0.24 : 0.15))
          : const Color(0xFF101012).withValues(alpha: isOpen ? 0.32 : (_hovered ? 0.22 : 0.13));
      final count = widget.resultCount;
      final showCount = count != null && count > 0;

      return Tooltip(
        message: tooltipMsg,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            key: _anchorKey,
            behavior: HitTestBehavior.opaque,
            onTap: () {
              _openOverlay();
              if (mounted) setState(() {});
            },
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  height: btnH,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: activeBg,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: activeBorder,
                      width: isOpen ? 1.4 : 1.0,
                    ),
                    boxShadow: isDark
                        ? const [
                            BoxShadow(
                              color: Color(0x55000000),
                              blurRadius: 12,
                              offset: Offset(0, 4),
                            ),
                          ]
                        : const [
                            BoxShadow(
                              color: Color(0x0E101012),
                              blurRadius: 10,
                              offset: Offset(0, 3),
                            ),
                          ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SearchSourceBadge(option: current, size: 22),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 15,
                        color: isOpen ? ink : ink.withValues(alpha: 0.68),
                      ),
                    ],
                  ),
                ),
                if (showCount)
                  Positioned(
                    top: -5,
                    right: -5,
                    child: IgnorePointer(
                      child: Container(
                        constraints: const BoxConstraints(minWidth: 20, minHeight: 16),
                        padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                        decoration: BoxDecoration(
                          color: isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          count > 999 ? '999+' : '$count',
                          style: TextStyle(
                            fontSize: 9.2,
                            fontWeight: FontWeight.w800,
                            height: 1.1,
                            color: isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE),
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    final h = widget.compact ? 38.0 : 42.0;

    return Tooltip(
      message: tooltipMsg,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          key: _anchorKey,
          behavior: HitTestBehavior.opaque,
          onTap: _openOverlay,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            height: h,
            padding: const EdgeInsets.only(left: 14, right: 16),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: border, width: 1),
              boxShadow: isDark
                  ? const [
                      BoxShadow(
                        color: Color(0x66000000),
                        blurRadius: 14,
                        offset: Offset(0, 4),
                      ),
                    ]
                  : const [
                      BoxShadow(
                        color: Color(0x14111214),
                        blurRadius: 16,
                        offset: Offset(0, 4),
                      ),
                    ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                CustomPaint(
                  size: const Size(6, 8),
                  painter: _TrianglePointerPainter(color: ink),
                ),
                const SizedBox(width: 12),
                SearchSourceBadge(option: current, size: 21),
                const SizedBox(width: 9),
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: widget.compact ? 140.0 : 184.0,
                    ),
                    child: Text(
                      current.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: widget.compact ? 12.8 : 13.4,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.1,
                        color: ink,
                      ),
                    ),
                  ),
                ),
                if (widget.resultCount != null && widget.resultCount! > 0) ...[
                  const SizedBox(width: 9),
                  Text(
                    '${widget.resultCount}',
                    style: TextStyle(
                      fontSize: 11.2,
                      fontWeight: FontWeight.w600,
                      color: inkMuted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RadialWheelOverlay extends StatefulWidget {
  const _RadialWheelOverlay({
    required this.anchorRect,
    required this.options,
    required this.initialIndex,
    required this.onCommit,
    required this.onDismissed,
    this.anchorBelow = false,
    this.onConfigureCustom,
  });

  final Rect anchorRect;
  final List<SearchSourceOption> options;
  final int initialIndex;
  final ValueChanged<String> onCommit;
  final VoidCallback onDismissed;
  final bool anchorBelow;
  final VoidCallback? onConfigureCustom;

  @override
  State<_RadialWheelOverlay> createState() => _RadialWheelOverlayState();
}

class _RadialWheelOverlayState extends State<_RadialWheelOverlay>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration? _lastTick;

  bool _wantOpen = true;
  double _openVal = 0.0;
  double _openVel = 0.0;

  late double _wheelPos;
  double _wheelVel = 0.0;
  late int _wheelTarget;
  bool _wheelFree = false;
  Timer? _settleTimer;

  bool _dragging = false;
  double _dragStartY = 0.0;
  double _dragLastY = 0.0;
  int _dragLastMs = 0;
  double _dragStartPos = 0.0;
  bool _dragMoved = false;
  int _lastHapticIdx = -1;
  bool _configHovered = false;

  final FocusNode _kbFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _wheelPos = widget.initialIndex.toDouble();
    _wheelTarget = widget.initialIndex;
    _lastHapticIdx = widget.initialIndex;
    _ticker = createTicker(_onTick)..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _kbFocus.requestFocus();
    });
  }

  void _onTick(Duration elapsed) {
    final prev = _lastTick;
    _lastTick = elapsed;
    if (prev == null) return;
    final dt = ((elapsed - prev).inMicroseconds / 1e6).clamp(0.004, 0.033);

    // 1. Symmetric critically-damped open/close spring
    final targetOpen = _wantOpen ? 1.0 : 0.0;
    final openForce = (targetOpen - _openVal) * 235.0 - _openVel * 27.5;
    _openVel += openForce * dt;
    _openVal += _openVel * dt;
    if ((!_wantOpen && _openVal <= 0.012 && _openVel.abs() < 0.15) ||
        ((targetOpen - _openVal).abs() < 0.001 && _openVel.abs() < 0.002)) {
      _openVal = targetOpen;
      _openVel = 0.0;
      if (!_wantOpen) {
        _ticker.stop();
        widget.onDismissed();
        return;
      }
    }

    // 2. Scroll wheel inertia + critically-damped spring settle
    final maxI = (widget.options.length - 1).toDouble();
    if (!_dragging) {
      if (_wheelFree) {
        _wheelPos += _wheelVel * dt;
        _wheelVel *= math.exp(-7.5 * dt);
        if (_wheelPos < 0.0) {
          _wheelVel += (0.0 - _wheelPos) * 185.0 * dt;
          _wheelPos *= 0.92;
        } else if (_wheelPos > maxI) {
          _wheelVel += (maxI - _wheelPos) * 185.0 * dt;
          _wheelPos = maxI + (_wheelPos - maxI) * 0.92;
        }
      } else {
        final f = (_wheelTarget - _wheelPos) * 180.0 - _wheelVel * 24.0;
        _wheelVel += f * dt;
        _wheelPos += _wheelVel * dt;
        if ((_wheelTarget - _wheelPos).abs() < 0.0005 && _wheelVel.abs() < 0.002) {
          _wheelPos = _wheelTarget.toDouble();
          _wheelVel = 0.0;
        }
      }
    }

    final rounded = _wheelPos.round().clamp(0, widget.options.length - 1);
    if (rounded != _lastHapticIdx) {
      _lastHapticIdx = rounded;
      HapticFeedback.selectionClick();
    }

    if (mounted) setState(() {});
  }

  void _closeAndCommit() {
    if (!_wantOpen) return;
    _settleTimer?.cancel();
    _wheelFree = false;
    _wheelTarget = _wheelPos.round().clamp(0, widget.options.length - 1);
    widget.onCommit(widget.options[_wheelTarget].id);
    setState(() => _wantOpen = false);
  }

  void _closeWithoutCommit() {
    if (!_wantOpen) return;
    _settleTimer?.cancel();
    _wheelFree = false;
    setState(() => _wantOpen = false);
  }

  void _stepTarget(int delta) {
    if (!_wantOpen) return;
    final next = (_wheelTarget + delta).clamp(0, widget.options.length - 1);
    if (next == _wheelTarget) return;
    _settleTimer?.cancel();
    _wheelFree = false;
    _wheelTarget = next;
    widget.onCommit(widget.options[_wheelTarget].id);
    setState(() {});
  }

  void _handleScroll(PointerScrollEvent e) {
    if (!_wantOpen) return;
    _wheelFree = true;
    final impulse = (e.scrollDelta.dy * 0.0085).clamp(-1.4, 1.4);
    _wheelVel += impulse * 9.5;
    _settleTimer?.cancel();
    _settleTimer = Timer(const Duration(milliseconds: 110), () {
      if (!mounted) return;
      _wheelFree = false;
      _wheelTarget = (_wheelPos + _wheelVel * 0.08)
          .round()
          .clamp(0, widget.options.length - 1);
      widget.onCommit(widget.options[_wheelTarget].id);
    });
  }

  @override
  void dispose() {
    _settleTimer?.cancel();
    _ticker.dispose();
    _kbFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final shellBg = isDark ? const Color(0xFF040405) : const Color(0xFFFFFFFF);
    final shellBorder = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : const Color(0xFF111214).withValues(alpha: 0.08);
    final focusFill = isDark
        ? Colors.white.withValues(alpha: 0.085)
        : const Color(0xFF111214).withValues(alpha: 0.055);

    final screen = MediaQuery.sizeOf(context);
    final ov = _openVal.clamp(0.0, 1.0);

    final collapsedW = widget.anchorBelow
        ? math.max(widget.anchorRect.width, 52.0)
        : math.max(widget.anchorRect.width, 200.0);
    final collapsedH = widget.anchorRect.height;
    final hasCustomConfig = widget.onConfigureCustom != null &&
        widget.options.any((o) => o.id == 'custom');
    final expandedW = widget.anchorBelow
        ? (hasCustomConfig
            ? math.min(296.0, math.max(248.0, screen.width - 24.0))
            : 236.0)
        : (hasCustomConfig ? 312.0 : 264.0);
    final expandedH = widget.anchorBelow ? 224.0 : 236.0;

    final w = collapsedW + (expandedW - collapsedW) * ov;
    final h = collapsedH + (expandedH - collapsedH) * ov;
    final radius = 14.0 + (20.0 - 14.0) * ov;

    final double rawLeft;
    final double rawTop;
    if (widget.anchorBelow) {
      // Right-aligned directly underneath the compact inline source button
      rawLeft = widget.anchorRect.right - w;
      rawTop = widget.anchorRect.bottom + 8.0 * ov;
    } else {
      // Symmetrically centered on anchor vertically; aligned smoothly horizontally & clamped to viewport
      final anchorCenter = widget.anchorRect.center;
      rawLeft = anchorCenter.dx - w / 2.0;
      rawTop = anchorCenter.dy - h / 2.0;
    }
    final left = rawLeft
        .clamp(12.0, math.max(12.0, screen.width - w - 12.0))
        .toDouble();
    final top = rawTop
        .clamp(12.0, math.max(12.0, screen.height - h - 12.0))
        .toDouble();

    final activeIdx = _wheelPos.round().clamp(0, widget.options.length - 1);

    return KeyboardListener(
      focusNode: _kbFocus,
      onKeyEvent: (ev) {
        if (ev is! KeyDownEvent) return;
        if (ev.logicalKey == LogicalKeyboardKey.escape) {
          _closeWithoutCommit();
        } else if (ev.logicalKey == LogicalKeyboardKey.enter ||
            ev.logicalKey == LogicalKeyboardKey.numpadEnter) {
          _closeAndCommit();
        } else if (ev.logicalKey == LogicalKeyboardKey.arrowDown) {
          _stepTarget(1);
        } else if (ev.logicalKey == LogicalKeyboardKey.arrowUp) {
          _stepTarget(-1);
        }
      },
      child: IgnorePointer(
        ignoring: !_wantOpen,
        child: Stack(
          children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _closeAndCommit,
              child: const SizedBox.expand(),
            ),
          ),
          Positioned(
            left: left,
            top: top,
            width: w,
            height: h,
            child: Listener(
              onPointerSignal: (sig) {
                if (sig is PointerScrollEvent) _handleScroll(sig);
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onVerticalDragStart: (d) {
                  _dragging = true;
                  _wheelFree = false;
                  _dragMoved = false;
                  _wheelVel = 0.0;
                  _settleTimer?.cancel();
                  _dragStartY = _dragLastY = d.globalPosition.dy;
                  _dragLastMs = DateTime.now().millisecondsSinceEpoch;
                  _dragStartPos = _wheelPos;
                },
                onVerticalDragUpdate: (d) {
                  if (!_dragging) return;
                  final nowMs = DateTime.now().millisecondsSinceEpoch;
                  final dy = d.globalPosition.dy - _dragStartY;
                  if (dy.abs() > 4) _dragMoved = true;

                  final dt = math.max(4, nowMs - _dragLastMs) / 1000.0;
                  final step = -(d.globalPosition.dy - _dragLastY) / 44.0;
                  _wheelVel = _wheelVel * 0.45 + (step / dt) * 0.55;
                  _dragLastY = d.globalPosition.dy;
                  _dragLastMs = nowMs;

                  var raw = _dragStartPos - dy / 44.0;
                  final maxI = (widget.options.length - 1).toDouble();
                  if (raw < 0) {
                    raw = raw * 0.28;
                  } else if (raw > maxI) {
                    raw = maxI + (raw - maxI) * 0.28;
                  }
                  _wheelPos = raw;
                  setState(() {});
                },
                onVerticalDragEnd: (_) {
                  if (!_dragging) return;
                  _dragging = false;
                  final projected = _wheelPos + _wheelVel * 0.14;
                  _wheelTarget =
                      projected.round().clamp(0, widget.options.length - 1);
                  widget.onCommit(widget.options[_wheelTarget].id);
                },
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    decoration: BoxDecoration(
                      color: shellBg,
                      borderRadius: BorderRadius.circular(radius),
                      border: Border.all(color: shellBorder, width: 1),
                      boxShadow: isDark
                          ? const [
                              BoxShadow(
                                color: Color(0xEB000000),
                                blurRadius: 54,
                                offset: Offset(0, 22),
                              ),
                            ]
                          : const [
                              BoxShadow(
                                color: Color(0x1C111214),
                                blurRadius: 48,
                                offset: Offset(0, 18),
                              ),
                            ],
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      children: [
                        // Radial arc ticks along left curve
                        if (ov > 0.02)
                          Positioned.fill(
                            child: IgnorePointer(
                              child: Opacity(
                                opacity: math.pow(ov, 1.5).toDouble(),
                                child: CustomPaint(
                                  painter: _RadialArcTicksPainter(
                                    wheelPos: _wheelPos,
                                    ink: ink,
                                    isDark: isDark,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        // Stationary center selection highlight pill
                        if (ov > 0.02)
                          Positioned(
                            left: 50,
                            right: 14,
                            top: (h - 40) / 2,
                            height: 40,
                            child: IgnorePointer(
                              child: Opacity(
                                opacity: math.pow(ov, 1.3).toDouble(),
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: focusFill,
                                    borderRadius: BorderRadius.circular(11),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        // Stationary center pointer triangle
                        Positioned(
                          left: 16,
                          top: (h - 8) / 2,
                          child: IgnorePointer(
                            child: CustomPaint(
                              size: const Size(6, 8),
                              painter: _TrianglePointerPainter(color: ink),
                            ),
                          ),
                        ),
                        // Curved dial items
                        for (var idx = 0; idx < widget.options.length; idx++)
                          _buildWheelItem(
                            idx: idx,
                            option: widget.options[idx],
                            shellH: h,
                            ov: ov,
                            activeIdx: activeIdx,
                            ink: ink,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
        ),
      ),
    );
  }

  Widget _buildWheelItem({
    required int idx,
    required SearchSourceOption option,
    required double shellH,
    required double ov,
    required int activeIdx,
    required Color ink,
  }) {
    final diff = idx - _wheelPos;
    final absD = diff.abs();
    final y = diff * (44.0 * ov);
    final arcX = math.pow(absD, 1.6).toDouble() * 9.5 * ov;
    final scale = (1.0 - absD * 0.065 * ov).clamp(0.82, 1.0);

    final openAlpha = absD > 2.45
        ? 0.0
        : (1.0 - math.pow(absD / 2.45, 1.35).toDouble()).clamp(0.0, 1.0);
    final collapsedAlpha = (1.0 - absD * 2.2).clamp(0.0, 1.0);
    final opacity =
        (collapsedAlpha * (1.0 - ov) + openAlpha * ov).clamp(0.0, 1.0);

    if (opacity < 0.02) return const SizedBox.shrink();

    final isSelected = idx == activeIdx && absD < 0.42;

    return Positioned(
      left: 0,
      right: 14,
      top: (shellH - 40.0) / 2.0 + y,
      height: 40,
      child: IgnorePointer(
        ignoring: opacity < 0.08,
        child: Opacity(
          opacity: opacity,
          child: Transform.translate(
            offset: Offset(arcX, 0),
            child: Transform.scale(
              scale: scale,
              alignment: Alignment.centerLeft,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (_dragMoved) return;
                  if (_wheelTarget == idx && (_wheelPos - idx).abs() < 0.28) {
                    _closeAndCommit();
                  } else {
                    _settleTimer?.cancel();
                    _wheelFree = false;
                    _wheelTarget = idx;
                    widget.onCommit(option.id);
                    setState(() {});
                  }
                },
                child: Padding(
                  padding: EdgeInsets.only(left: 34.0 + 26.0 * ov),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      if (constraints.maxWidth < 26) {
                        return const SizedBox.shrink();
                      }
                      if (constraints.maxWidth < 64) {
                        return Align(
                          alignment: Alignment.centerLeft,
                          child: SearchSourceBadge(option: option, size: 22),
                        );
                      }
                      final showConfigure = option.id == 'custom' &&
                          widget.onConfigureCustom != null &&
                          isSelected &&
                          ov > 0.85 &&
                          constraints.maxWidth >= 186;
                      final maxConfigW =
                          math.max(0.0, constraints.maxWidth - 76.0);
                      return Row(
                        children: [
                          SearchSourceBadge(option: option, size: 22),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              option.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.8,
                                fontWeight:
                                    isSelected ? FontWeight.w700 : FontWeight.w500,
                                color: ink,
                                letterSpacing: -0.1,
                              ),
                            ),
                          ),
                          if (showConfigure)
                            ConstrainedBox(
                              constraints: BoxConstraints(maxWidth: maxConfigW),
                              child: Padding(
                                padding: const EdgeInsets.only(left: 6, right: 6),
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  onEnter: (_) {
                                    if (!_configHovered && mounted) {
                                      setState(() => _configHovered = true);
                                    }
                                  },
                                  onExit: (_) {
                                    if (_configHovered && mounted) {
                                      setState(() => _configHovered = false);
                                    }
                                  },
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      _settleTimer?.cancel();
                                      _ticker.stop();
                                      final cb = widget.onConfigureCustom;
                                      widget.onDismissed();
                                      cb?.call();
                                    },
                                    child: AnimatedContainer(
                                      duration: const Duration(milliseconds: 120),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: _configHovered
                                            ? ink.withValues(alpha: 0.08)
                                            : Colors.transparent,
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.settings_outlined,
                                            size: 13.5,
                                            color: ink.withValues(
                                              alpha: _configHovered ? 0.88 : 0.62,
                                            ),
                                          ),
                                          const SizedBox(width: 3.5),
                                          Flexible(
                                            child: Text(
                                              tr('Настроить'),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              softWrap: false,
                                              style: TextStyle(
                                                fontSize: 11.8,
                                                fontWeight: FontWeight.w500,
                                                color: ink.withValues(
                                                  alpha: _configHovered ? 0.92 : 0.68,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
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
          ),
        ),
      ),
    );
  }
}

class _TrianglePointerPainter extends CustomPainter {
  const _TrianglePointerPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, size.height / 2)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _TrianglePointerPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _RadialArcTicksPainter extends CustomPainter {
  const _RadialArcTicksPainter({
    required this.wheelPos,
    required this.ink,
    required this.isDark,
  });

  final double wheelPos;
  final Color ink;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    const arcCx = 180.0;
    final arcCy = size.height / 2.0;
    const arcR = 142.0;
    final frac = wheelPos - wheelPos.floorToDouble();
    final rotDeg = -frac * 12.8;

    canvas.save();
    canvas.translate(arcCx, arcCy);
    canvas.rotate(rotDeg * math.pi / 180.0);
    canvas.translate(-arcCx, -arcCy);

    for (var step = -21; step <= 21; step++) {
      final deg = step * 3.2;
      final rad = (180.0 + deg) * math.pi / 180.0;
      final isMajor = step % 4 == 0;
      final r1 = arcR - (isMajor ? 6.5 : 3.2);
      const r2 = arcR;
      final fade = (1.0 - math.pow(deg.abs() / 62.0, 1.4).toDouble()).clamp(0.0, 1.0);
      if (fade <= 0.01) continue;

      final alpha = fade * (isMajor ? (isDark ? 0.36 : 0.34) : (isDark ? 0.16 : 0.16));
      final p1 = Offset(arcCx + math.cos(rad) * r1, arcCy + math.sin(rad) * r1);
      final p2 = Offset(arcCx + math.cos(rad) * r2, arcCy + math.sin(rad) * r2);
      canvas.drawLine(
        p1,
        p2,
        Paint()
          ..color = ink.withValues(alpha: alpha)
          ..strokeWidth = isMajor ? 1.2 : 0.85
          ..strokeCap = StrokeCap.round,
      );
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _RadialArcTicksPainter oldDelegate) =>
      oldDelegate.wheelPos != wheelPos ||
      oldDelegate.ink != ink ||
      oldDelegate.isDark != isDark;
}

class SearchSourceBadge extends StatelessWidget {
  const SearchSourceBadge({super.key, required this.option, required this.size});

  final SearchSourceOption option;
  final double size;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isCustom = option.id == 'custom';
    final badgeBg = isCustom
        ? (isDark ? const Color(0xFF2D303C) : const Color(0xFF22242E))
        : option.badgeColor;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: badgeBg,
        borderRadius: BorderRadius.circular(size * 0.27),
        border: isCustom && isDark
            ? Border.all(
                color: Colors.white.withValues(alpha: 0.14),
                width: 0.8,
              )
            : null,
      ),
      child: CustomPaint(
        size: Size.square(size),
        painter: _SourceGlyphPainter(id: option.id),
      ),
    );
  }
}

class _SourceGlyphPainter extends CustomPainter {
  const _SourceGlyphPainter({required this.id});
  final String id;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 22.0;
    canvas.save();
    canvas.scale(s, s);
    final fill = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final stroke = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;

    switch (id) {
      case 'soundcloud':
        // Authentic flat-bottom cloud body + 3 crisp left vertical equalizer bars
        final cloud = Path()
          ..moveTo(10.0, 8.0)
          ..cubicTo(10.0, 7.6, 10.3, 7.3, 10.8, 7.2)
          ..cubicTo(13.0, 6.8, 15.1, 8.2, 15.5, 10.4)
          ..cubicTo(15.8, 10.3, 16.1, 10.3, 16.4, 10.35)
          ..cubicTo(17.7, 10.55, 18.6, 11.6, 18.6, 12.85)
          ..cubicTo(18.6, 14.3, 17.4, 15.4, 15.9, 15.4)
          ..lineTo(10.5, 15.4)
          ..cubicTo(10.2, 15.4, 10.0, 15.15, 10.0, 14.85)
          ..close();
        canvas.drawPath(cloud, fill);
        canvas.drawRRect(
          RRect.fromLTRBR(7.7, 8.7, 8.95, 15.4, const Radius.circular(0.62)),
          fill,
        );
        canvas.drawRRect(
          RRect.fromLTRBR(5.6, 10.4, 6.85, 15.4, const Radius.circular(0.62)),
          fill,
        );
        canvas.drawRRect(
          RRect.fromLTRBR(3.5, 12.1, 4.75, 15.4, const Radius.circular(0.62)),
          fill,
        );
      case 'youtube':
        final tri = Path()
          ..moveTo(8.8, 7.4)
          ..lineTo(15.2, 11.0)
          ..lineTo(8.8, 14.6)
          ..close();
        canvas.drawPath(tri, fill);
      case 'bandcamp':
        final para = Path()
          ..moveTo(4.6, 14.8)
          ..lineTo(8.4, 7.2)
          ..lineTo(17.4, 7.2)
          ..lineTo(13.6, 14.8)
          ..close();
        canvas.drawPath(para, fill);
      case 'spotify':
        for (final (y, dy, dx) in [(8.4, 1.3, 5.2), (11.2, 1.0, 4.3), (13.8, 0.8, 3.3)]) {
          final p = Path()
            ..moveTo(11.0 - dx, y)
            ..quadraticBezierTo(11.0, y - dy, 11.0 + dx, y + 0.5);
          canvas.drawPath(p, stroke);
        }
      case 'custom':
        // Three horizontal sliders with thumb knobs matching the mockup icon
        final barPaint = stroke..strokeWidth = 1.45;
        canvas.drawLine(const Offset(5.2, 7.6), const Offset(16.8, 7.6), barPaint);
        canvas.drawLine(const Offset(5.2, 11.0), const Offset(16.8, 11.0), barPaint);
        canvas.drawLine(const Offset(5.2, 14.4), const Offset(16.8, 14.4), barPaint);
        canvas.drawCircle(const Offset(8.6, 7.6), 1.85, fill);
        canvas.drawCircle(const Offset(13.6, 11.0), 1.85, fill);
        canvas.drawCircle(const Offset(9.8, 14.4), 1.85, fill);
      default:
        // 'all' — clean globe
        canvas.drawCircle(const Offset(11, 11), 6.0, stroke..strokeWidth = 1.45);
        canvas.drawLine(const Offset(5.2, 11), const Offset(16.8, 11), stroke);
        canvas.drawOval(
          Rect.fromCenter(center: const Offset(11, 11), width: 6.2, height: 12.0),
          stroke,
        );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _SourceGlyphPainter oldDelegate) =>
      oldDelegate.id != id;
}
