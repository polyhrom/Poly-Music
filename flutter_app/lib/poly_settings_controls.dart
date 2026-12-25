// Poly Music — Settings V9 Shared Controls (Desktop & Mobile)
// Pure obsidian #040405 / #08080A (Dark Flow Matrix) & warm paper #F4F3EE / #FFFFFF (Light Flow Paper).
// Soft 10px matte dropdown triggers, pure-black/white floating popovers with 1.5px monochrome icons,
// smooth matte toggle switches, live progress-bar preview strip, and instant Flow Matrix / Paper tiles.
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import 'anim_settings.dart' show ProgressBarCompanion;
import 'desktop/desktop_progress_bar.dart' show paintDuckProgressBar;
import 'i18n.dart';
import 'poly_minimal_icons.dart';
import 'theme.dart';

class PolyDropdownOption<T> {
  const PolyDropdownOption({
    required this.value,
    required this.label,
    this.subtitle,
    this.iconKind,
    this.locked = false,
  });

  final T value;
  final String label;
  final String? subtitle;
  final PolyIconKind? iconKind;
  final bool locked;
}

/// Soft-rounded 10px dropdown with pure obsidian `#040405` Dark popover
/// and crisp `#FFFFFF` Light popover + `1.5px` monochrome icons.
class PolySettingsDropdown<T> extends StatefulWidget {
  const PolySettingsDropdown({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.minMenuWidth = 212,
  });

  final T value;
  final List<PolyDropdownOption<T>> options;
  final ValueChanged<T> onChanged;
  final double minMenuWidth;

  @override
  State<PolySettingsDropdown<T>> createState() =>
      _PolySettingsDropdownState<T>();
}

class _PolySettingsDropdownState<T> extends State<PolySettingsDropdown<T>>
    with WidgetsBindingObserver {
  final GlobalKey _triggerKey = GlobalKey();
  OverlayEntry? _entry;
  ScrollPosition? _scrollPos;
  double _openScrollOffset = 0.0;
  bool _hovered = false;
  bool _open = false;

  void _toggle() {
    if (_open) {
      _close();
    } else {
      _show();
    }
  }

  void _onAncestorScroll() {
    final pos = _scrollPos;
    if (pos == null || _entry == null) return;
    if ((pos.pixels - _openScrollOffset).abs() > 2.0) {
      _close();
    }
  }

  @override
  void didChangeMetrics() {
    if (_entry != null) _close();
  }

  void _detachScroll() {
    _scrollPos?.removeListener(_onAncestorScroll);
    _scrollPos = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  void _show() {
    if (_entry != null) return;
    final box = _triggerKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    _detachScroll();
    final scrollPos = Scrollable.maybeOf(context)?.position;
    if (scrollPos != null) {
      _scrollPos = scrollPos;
      _openScrollOffset = scrollPos.pixels;
      scrollPos.addListener(_onAncestorScroll);
    }
    WidgetsBinding.instance.addObserver(this);
    setState(() => _open = true);
    _entry = OverlayEntry(
      builder: (_) => _PolyDropdownOverlay<T>(
        anchorRect: rect,
        value: widget.value,
        options: widget.options,
        minWidth: widget.minMenuWidth,
        onSelected: (v) {
          _close();
          widget.onChanged(v);
        },
        onDismiss: _close,
      ),
    );
    Overlay.of(context, rootOverlay: true).insert(_entry!);
  }

  void _close() {
    _detachScroll();
    _entry?.remove();
    _entry = null;
    if (mounted && _open) setState(() => _open = false);
  }

  @override
  void dispose() {
    _detachScroll();
    _entry?.remove();
    _entry = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
    final bg = isDark
        ? (_open || _hovered
            ? const Color(0xFF111114)
            : const Color(0xFF08080A))
        : (_open || _hovered
            ? const Color(0xFF111214).withValues(alpha: 0.105)
            : const Color(0xFF111214).withValues(alpha: 0.06));
    final border = isDark
        ? Colors.white.withValues(alpha: _open ? 0.20 : (_hovered ? 0.15 : 0.11))
        : Colors.transparent;

    final current = widget.options.firstWhere(
      (o) => o.value == widget.value,
      orElse: () => widget.options.first,
    );

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        key: _triggerKey,
        behavior: HitTestBehavior.opaque,
        onTap: _toggle,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          height: 34,
          padding: const EdgeInsets.only(left: 13, right: 10),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: border, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 168),
                child: Text(
                  current.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
              ),
              const SizedBox(width: 7),
              AnimatedRotation(
                duration: const Duration(milliseconds: 170),
                curve: Curves.easeOutCubic,
                turns: _open ? 0.5 : 0.0,
                child: PolyMinimalIcon(
                  PolyIconKind.chevronDown,
                  size: 14,
                  color: ink2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PolyDropdownOverlay<T> extends StatefulWidget {
  const _PolyDropdownOverlay({
    required this.anchorRect,
    required this.value,
    required this.options,
    required this.minWidth,
    required this.onSelected,
    required this.onDismiss,
  });

  final Rect anchorRect;
  final T value;
  final List<PolyDropdownOption<T>> options;
  final double minWidth;
  final ValueChanged<T> onSelected;
  final VoidCallback onDismiss;

  @override
  State<_PolyDropdownOverlay<T>> createState() =>
      _PolyDropdownOverlayState<T>();
}

class _PolyDropdownOverlayState<T> extends State<_PolyDropdownOverlay<T>>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _anim;
  final FocusNode _focus = FocusNode();
  int _hoveredIdx = -1;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 170),
    );
    _anim = CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic);
    _ctrl.forward();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.40);
    // Pure obsidian black in Dark (#040405), crisp pure white in Light (#FFFFFF)
    final menuBg = isDark ? const Color(0xFF040405) : const Color(0xFFFFFFFF);
    final menuBorder = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : const Color(0xFF111214).withValues(alpha: 0.11);
    final selBg = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : const Color(0xFF111214).withValues(alpha: 0.065);

    final screen = MediaQuery.sizeOf(context);
    final menuW = math.max(widget.minWidth, widget.anchorRect.width);
    final estH = widget.options.length * 36.0 + 12.0;

    final openAbove =
        widget.anchorRect.bottom + 6 + estH > screen.height - 16 &&
            widget.anchorRect.top - 6 - estH > 16;
    final left = (widget.anchorRect.right - menuW)
        .clamp(12.0, math.max(12.0, screen.width - menuW - 12.0))
        .toDouble();
    final top = (openAbove
            ? (widget.anchorRect.top - 6 - estH)
                .clamp(12.0, screen.height - 12.0)
            : (widget.anchorRect.bottom + 6)
                .clamp(12.0, screen.height - 12.0))
        .toDouble();

    return KeyboardListener(
      focusNode: _focus,
      onKeyEvent: (ev) {
        if (ev.logicalKey == LogicalKeyboardKey.escape) {
          widget.onDismiss();
        }
      },
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: widget.onDismiss,
              child: const SizedBox.expand(),
            ),
          ),
          Positioned(
            left: left,
            top: top,
            width: menuW,
            child: AnimatedBuilder(
              animation: _anim,
              builder: (_, child) {
                final v = _anim.value;
                final dy = (openAbove ? 6.0 : -6.0) * (1.0 - v);
                return Opacity(
                  opacity: v,
                  child: Transform.translate(
                    offset: Offset(0, dy),
                    child: Transform.scale(
                      scale: 0.97 + 0.03 * v,
                      alignment: openAbove
                          ? Alignment.bottomRight
                          : Alignment.topRight,
                      child: child,
                    ),
                  ),
                );
              },
              child: Material(
                color: Colors.transparent,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: math.min(340.0, screen.height * 0.55),
                  ),
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: menuBg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: menuBorder, width: 1),
                      boxShadow: isDark
                          ? const [
                              BoxShadow(
                                color: Color(0xEB000000),
                                blurRadius: 48,
                                offset: Offset(0, 20),
                              ),
                            ]
                          : const [
                              BoxShadow(
                                color: Color(0x1F111214),
                                blurRadius: 36,
                                offset: Offset(0, 14),
                              ),
                            ],
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0; i < widget.options.length; i++)
                            _buildItem(
                              idx: i,
                              opt: widget.options[i],
                              ink: ink,
                              ink2: ink2,
                              ink3: ink3,
                              selBg: selBg,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildItem({
    required int idx,
    required PolyDropdownOption<T> opt,
    required Color ink,
    required Color ink2,
    required Color ink3,
    required Color selBg,
  }) {
    final sel = opt.value == widget.value;
    final hov = _hoveredIdx == idx;
    return MouseRegion(
      cursor: opt.locked
          ? SystemMouseCursors.forbidden
          : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hoveredIdx = idx),
      onExit: (_) {
        if (_hoveredIdx == idx) setState(() => _hoveredIdx = -1);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.onSelected(opt.value),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          height: 35,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: (sel || hov) ? selBg : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              if (opt.iconKind != null) ...[
                PolyMinimalIcon(
                  opt.iconKind!,
                  size: 16,
                  color: opt.locked
                      ? ink3
                      : (sel || hov ? ink : ink2),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  opt.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.6,
                    fontWeight: sel ? FontWeight.w600 : FontWeight.w500,
                    color: opt.locked ? ink3 : (sel || hov ? ink : ink2),
                  ),
                ),
              ),
              if (opt.subtitle != null && opt.subtitle!.isNotEmpty && !sel) ...[
                const SizedBox(width: 8),
                Text(
                  opt.subtitle!,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: ink3,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              if (sel) ...[
                const SizedBox(width: 8),
                PolyMinimalIcon(
                  PolyIconKind.check,
                  size: 13.5,
                  color: ink,
                  strokeWidth: 1.8,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Smooth matte `42×24` toggle switch matching Settings V9.
class PolySettingsSwitch extends StatelessWidget {
  const PolySettingsSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trackOn = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final trackOff = isDark
        ? Colors.white.withValues(alpha: 0.15)
        : const Color(0xFF111214).withValues(alpha: 0.18);
    final knobOn = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
    final knobOff = isDark
        ? const Color(0xFFF6F6F8).withValues(alpha: 0.72)
        : const Color(0xFFFFFFFF);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => onChanged(!value),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 190),
          curve: Curves.easeOutCubic,
          width: 42,
          height: 24,
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: value ? trackOn : trackOff,
            borderRadius: BorderRadius.circular(12),
          ),
          child: AnimatedAlign(
            duration: const Duration(milliseconds: 190),
            curve: Curves.easeOutCubic,
            alignment: value ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                color: value ? knobOn : knobOff,
                borderRadius: BorderRadius.circular(9),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x2E000000),
                    blurRadius: 3,
                    offset: Offset(0, 1),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Soft-rounded 10px obsidian/paper action button for Settings V9.
class PolySettingsButton extends StatefulWidget {
  const PolySettingsButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.primary = false,
    this.danger = false,
    this.leading,
    this.height = 33,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool primary;
  final bool danger;
  final Widget? leading;
  final double height;

  @override
  State<PolySettingsButton> createState() => _PolySettingsButtonState();
}

class _PolySettingsButtonState extends State<PolySettingsButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final bg = widget.primary
        ? ink
        : (isDark
            ? (_hovered ? const Color(0xFF131317) : const Color(0xFF08080A))
            : (_hovered
                ? const Color(0xFF111214).withValues(alpha: 0.105)
                : const Color(0xFF111214).withValues(alpha: 0.06)));
    final fg = widget.primary
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE))
        : (widget.danger ? const Color(0xFFFF5C6A) : ink);
    final border = widget.primary
        ? Colors.transparent
        : (isDark
            ? Colors.white.withValues(alpha: _hovered ? 0.18 : 0.11)
            : Colors.transparent);

    return MouseRegion(
      cursor: widget.onPressed != null
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onPressed,
        child: Opacity(
          opacity: widget.onPressed == null ? 0.45 : 1.0,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            height: widget.height,
            padding: const EdgeInsets.symmetric(horizontal: 13),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: border, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.leading != null) ...[
                  widget.leading!,
                  const SizedBox(width: 7),
                ],
                Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Instant 2-tile theme switcher: Flow Matrix (Dark #000000) ↔ Flow Paper (Light #F4F3EE).
class PolyQuickThemeRow extends StatelessWidget {
  const PolyQuickThemeRow({
    super.key,
    required this.onSelectDark,
    required this.onSelectLight,
  });

  final VoidCallback onSelectDark;
  final VoidCallback onSelectLight;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: themePreset,
      builder: (context, presetId, _) {
        final darkActive = presetId == flowDarkPresetId;
        final lightActive = presetId == flowLightPresetId;

        return Row(
          children: [
            Expanded(
              child: _QuickThemeTile(
                title: 'Flow Matrix',
                subtitle: tr('Чистый чёрный'),
                active: darkActive,
                isLightSwatch: false,
                onTap: onSelectDark,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _QuickThemeTile(
                title: 'Flow Paper',
                subtitle: tr('Тёплая бумага'),
                active: lightActive,
                isLightSwatch: true,
                onTap: onSelectLight,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _QuickThemeTile extends StatefulWidget {
  const _QuickThemeTile({
    required this.title,
    required this.subtitle,
    required this.active,
    required this.isLightSwatch,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final bool active;
  final bool isLightSwatch;
  final VoidCallback onTap;

  @override
  State<_QuickThemeTile> createState() => _QuickThemeTileState();
}

class _QuickThemeTileState extends State<_QuickThemeTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.58);
    final bg = isDark
        ? (widget.active || _hovered
            ? const Color(0xFF111114)
            : const Color(0xFF08080A))
        : (widget.active || _hovered
            ? const Color(0xFF111214).withValues(alpha: 0.10)
            : const Color(0xFF111214).withValues(alpha: 0.055));
    final border = widget.active
        ? ink
        : (isDark
            ? Colors.white.withValues(alpha: _hovered ? 0.16 : 0.10)
            : Colors.transparent);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: border, width: 1),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: widget.isLightSwatch
                      ? const Color(0xFFF4F3EE)
                      : const Color(0xFF000000),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: widget.isLightSwatch
                        ? Colors.black.withValues(alpha: 0.14)
                        : Colors.white.withValues(alpha: 0.16),
                  ),
                  gradient: widget.isLightSwatch
                      ? const RadialGradient(
                          center: Alignment(0.45, -0.35),
                          radius: 0.95,
                          colors: [
                            Color(0xFF3B82F6),
                            Color(0xFFCBD9F8),
                            Color(0xFFF4F3EE),
                          ],
                        )
                      : const RadialGradient(
                          center: Alignment(0.45, -0.35),
                          radius: 0.95,
                          colors: [
                            Color(0xFFFF4D00),
                            Color(0xFFFFE600),
                            Color(0xFF00B8FF),
                            Color(0xFF000000),
                          ],
                        ),
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: ink,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      widget.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: ink2),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Live miniature preview strip right under «Стиль прогресс-бара».
class PolyProgressBarPreviewStrip extends StatelessWidget {
  const PolyProgressBarPreviewStrip({super.key, required this.style});

  final ProgressBarCompanion style;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.42);
    final bg = isDark
        ? const Color(0xFF08080A)
        : const Color(0xFF111214).withValues(alpha: 0.055);
    final border = isDark
        ? Colors.white.withValues(alpha: 0.10)
        : Colors.transparent;

    return Container(
      height: 28,
      margin: const EdgeInsets.only(top: 9),
      padding: const EdgeInsets.symmetric(horizontal: 11),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: border, width: 1),
      ),
      child: Row(
        children: [
          Text(
            '1:48',
            style: TextStyle(
              fontSize: 10.5,
              color: ink3,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: CustomPaint(
              size: Size(
                double.infinity,
                style == ProgressBarCompanion.duck ? 22 : 14,
              ),
              painter: _MiniProgressPreviewPainter(
                style: style,
                isDark: isDark,
                ink: ink,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '2:23',
            style: TextStyle(
              fontSize: 10.5,
              color: ink3,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniProgressPreviewPainter extends CustomPainter {
  const _MiniProgressPreviewPainter({
    required this.style,
    required this.isDark,
    required this.ink,
  });

  final ProgressBarCompanion style;
  final bool isDark;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2;
    final fillW = size.width * 0.66;

    if (style == ProgressBarCompanion.waveform) {
      const bars = 28;
      final step = size.width / bars;
      for (var i = 0; i < bars; i++) {
        final x = i * step + step * 0.5;
        final h = 3.0 + (math.sin(i * 0.85).abs() * 7.5);
        final played = x <= fillW;
        final col = played
            ? (isDark ? const Color(0xFF00D2FF) : ink)
            : ink.withValues(alpha: 0.16);
        canvas.drawLine(
          Offset(x, cy - h / 2),
          Offset(x, cy + h / 2),
          Paint()
            ..color = col
            ..strokeWidth = 2.0
            ..strokeCap = StrokeCap.round,
        );
      }
      return;
    }

    if (style == ProgressBarCompanion.duck) {
      paintDuckProgressBar(
        canvas: canvas,
        size: size,
        trackLeft: 2.0,
        trackWidth: math.max(1.0, size.width - 4.0),
        barY: size.height - 5.5,
        fillX: 2.0 + math.max(1.0, size.width - 4.0) * 0.64,
        playing: true,
        animTimeSec: 0.72,
        bass: 0.35,
        energy: 0.55,
        isLight: !isDark,
      );
      return;
    }

    // Track background
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(0, cy - 1.8, size.width, 3.6),
        const Radius.circular(2),
      ),
      Paint()..color = ink.withValues(alpha: 0.12),
    );

    final List<Color> gradColors = switch (style) {
      ProgressBarCompanion.none => isDark
          ? const [
              Color(0xFF0E42FF),
              Color(0xFF00D2FF),
              Color(0xFF4BE87A),
              Color(0xFFFFE600),
              Color(0xFFFF6A00),
            ]
          : [ink, ink],
      ProgressBarCompanion.car => const [Color(0xFFFF2414), Color(0xFFFF6A00)],
      ProgressBarCompanion.duck => const [Color(0xFFFFE600), Color(0xFFFF9D00)],
      ProgressBarCompanion.nyan => const [
          Color(0xFFFF4D4D),
          Color(0xFFFFA64D),
          Color(0xFFFFFF4D),
          Color(0xFF4DFF88),
          Color(0xFF4DC3FF),
          Color(0xFFB84DFF),
        ],
      ProgressBarCompanion.cosmic => const [Color(0xFF9B84EC), Color(0xFF52B6FF)],
      ProgressBarCompanion.waveform => [ink, ink],
    };

    final fillRect = Rect.fromLTWH(0, cy - 1.8, fillW, 3.6);
    final fillPaint = Paint()
      ..shader = LinearGradient(colors: gradColors).createShader(fillRect);
    canvas.drawRRect(
      RRect.fromRectAndRadius(fillRect, const Radius.circular(2)),
      fillPaint,
    );

    // Capsule head
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(fillW, cy), width: 11, height: 7.5),
        const Radius.circular(4),
      ),
      Paint()..color = ink,
    );
  }

  @override
  bool shouldRepaint(covariant _MiniProgressPreviewPainter oldDelegate) =>
      oldDelegate.style != style ||
      oldDelegate.isDark != isDark ||
      oldDelegate.ink != ink;
}

/// Maps [ProgressBarCompanion] to its crisp 1.5px monochrome [PolyIconKind].
PolyIconKind progressBarCompanionIcon(ProgressBarCompanion c) => switch (c) {
      ProgressBarCompanion.none => PolyIconKind.pbLine,
      ProgressBarCompanion.waveform => PolyIconKind.pbWave,
      ProgressBarCompanion.car => PolyIconKind.pbCar,
      ProgressBarCompanion.duck => PolyIconKind.pbDuck,
      ProgressBarCompanion.nyan => PolyIconKind.pbNyan,
      ProgressBarCompanion.cosmic => PolyIconKind.pbCosmic,
    };
