// Gooey "Ink Fill Filter Chips" Micro-Interaction (inspired by pin 2SIBXOGlV)
// for both Desktop & Mobile filter bars (e.g. Search source filters).
//
// How it works:
// - Left solid Anchor Pill displays the summary / live count (with smooth
//   odometer roll animation).
// - Outlined Filter Chips sit to its right.
// - Tapping an outlined chip slides it leftward against the Anchor Pill,
//   floods it with liquid ink from the contact edge, and draws a concave
//   gooey metaball bridge that seamlessly fuses both pills into a single
//   unified capsule `[count | Filter]` with a subtle hairline divider.
// - Tapping the fused chip again stretches, pinches off, and detaches it back
//   into an outlined chip while draining the ink fill.
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'anim_settings.dart' show isAnimationsOff;
import 'lava_glass.dart' show LavaGlassPalette;
import 'theme.dart' show isLavaGlassPreset;

class LiquidInkChipItem {
  const LiquidInkChipItem({
    required this.id,
    required this.label,
    this.tooltip,
  });

  final String id;
  final String label;
  final String? tooltip;
}

class LiquidInkFilterBar extends StatefulWidget {
  const LiquidInkFilterBar({
    super.key,
    required this.anchorCount,
    required this.anchorLabel,
    required this.items,
    required this.selectedId,
    required this.onSelect,
    this.height = 38.0,
    this.onTapAnchor,
  });

  /// Numeric count rendered bold inside the left Anchor Pill (null hides number).
  final int? anchorCount;

  /// Muted caption beside [anchorCount] (e.g. "треков" / "results" or "Все").
  final String anchorLabel;

  /// Selectable outlined filter chips (excluding the "all" reset state).
  final List<LiquidInkChipItem> items;

  /// Active chip id (`null` when reset / showing all).
  final String? selectedId;

  /// Called with the tapped chip's `id`, or `null` when toggling the active chip off.
  final ValueChanged<String?> onSelect;

  final double height;
  final VoidCallback? onTapAnchor;

  @override
  State<LiquidInkFilterBar> createState() => _LiquidInkFilterBarState();
}

class _LiquidInkFilterBarState extends State<LiquidInkFilterBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fuseCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 380),
    value: widget.selectedId != null ? 1.0 : 0.0,
  );

  String? _renderedActiveId;
  String? _hoveredId;

  @override
  void initState() {
    super.initState();
    _renderedActiveId = widget.selectedId;
  }

  @override
  void didUpdateWidget(covariant LiquidInkFilterBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedId != oldWidget.selectedId) {
      if (widget.selectedId != null) {
        _renderedActiveId = widget.selectedId;
        if (isAnimationsOff) {
          _fuseCtrl.value = 1.0;
        } else {
          // If switching directly between two chips, give a fresh elastic fuse pop
          _fuseCtrl.forward(from: oldWidget.selectedId != null ? 0.18 : 0.0);
        }
      } else {
        if (isAnimationsOff) {
          _fuseCtrl.value = 0.0;
          _renderedActiveId = null;
        } else {
          _fuseCtrl.reverse().then((_) {
            if (mounted && widget.selectedId == null) {
              setState(() => _renderedActiveId = null);
            }
          });
        }
      }
    }
  }

  @override
  void dispose() {
    _fuseCtrl.dispose();
    super.dispose();
  }

  void _handleChipTap(LiquidInkChipItem item) {
    HapticFeedback.selectionClick();
    if (widget.selectedId == item.id) {
      widget.onSelect(null);
    } else {
      widget.onSelect(item.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final lava = isLavaGlassPreset();
    final h = widget.height;

    // High-contrast monochrome ink aesthetic inspired by pin 2SIBXOGlV,
    // adapted crisply for dark UI (satin alabaster ink + jet-black text in
    // Lava Graphite; clean primary ink in standard themes).
    final Color inkFill = lava ? LavaGlassPalette.satinWhite : cs.primary;
    final Color inkText = lava ? LavaGlassPalette.satinInk : cs.onPrimary;
    final Color inkMuted = inkText.withValues(alpha: 0.54);
    final Color outlineColor = lava
        ? Colors.white.withValues(alpha: 0.24)
        : cs.outline.withValues(alpha: 0.55);
    final Color outlinedText = lava ? LavaGlassPalette.satinWhite : cs.onSurface;

    // Active item (shown fused next to the anchor pill) vs remaining outlined items
    final activeId = widget.selectedId ?? _renderedActiveId;
    LiquidInkChipItem? activeItem;
    final restItems = <LiquidInkChipItem>[];
    for (final it in widget.items) {
      if (it.id == activeId) {
        activeItem = it;
      } else {
        restItems.add(it);
      }
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      physics: const BouncingScrollPhysics(),
      child: AnimatedBuilder(
        animation: _fuseCtrl,
        builder: (context, _) {
          final rawT = _fuseCtrl.value.clamp(0.0, 1.0);
          final fuseT = Curves.easeOutCubic.transform(rawT);
          // Gap closes from 10px -> 0px as the chip slides in & fuses with metaball waist
          final bridgeGap = (1.0 - fuseT) * 10.0;
          // Waist pinch peaks mid-transition (0.35..0.85) like real viscous ink
          final bridgeStrength = activeItem != null
              ? Curves.easeInOut.transform(rawT)
              : 0.0;

          final anchorPill = GestureDetector(
            onTap: () {
              HapticFeedback.selectionClick();
              if (widget.onTapAnchor != null) {
                widget.onTapAnchor!();
              } else if (widget.selectedId != null) {
                widget.onSelect(null);
              }
            },
            child: MouseRegion(
              cursor: widget.selectedId != null
                  ? SystemMouseCursors.click
                  : MouseCursor.defer,
              child: Container(
                height: h,
                padding: EdgeInsets.fromLTRB(
                  15,
                  0,
                  activeItem != null ? (15 - 3 * fuseT) : 15,
                  0,
                ),
                decoration: BoxDecoration(
                  color: inkFill,
                  borderRadius: BorderRadius.horizontal(
                    left: Radius.circular(h * 0.5),
                    right: Radius.circular(h * 0.5 * (1.0 - 0.72 * fuseT)),
                  ),
                ),
                alignment: Alignment.center,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.anchorCount != null) ...[
                      AnimatedSwitcher(
                        duration: isAnimationsOff
                            ? Duration.zero
                            : const Duration(milliseconds: 220),
                        transitionBuilder: (child, anim) {
                          final slide = Tween<Offset>(
                            begin: const Offset(0, 0.35),
                            end: Offset.zero,
                          ).animate(CurvedAnimation(
                            parent: anim,
                            curve: Curves.easeOutCubic,
                          ));
                          return ClipRect(
                            child: FadeTransition(
                              opacity: anim,
                              child: SlideTransition(position: slide, child: child),
                            ),
                          );
                        },
                        child: Text(
                          '${widget.anchorCount}',
                          key: ValueKey(widget.anchorCount),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: inkText,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      const SizedBox(width: 5),
                    ],
                    Text(
                      widget.anchorLabel,
                      style: TextStyle(
                        fontSize: 13.0,
                        fontWeight: widget.anchorCount != null
                            ? FontWeight.w600
                            : FontWeight.w800,
                        color: widget.anchorCount != null ? inkMuted : inkText,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );

          Widget? fusedChipWidget;
          if (activeItem != null) {
            final it = activeItem;
            final fillT = Curves.easeOutQuart.transform(rawT);
            final textCol = Color.lerp(outlinedText, inkText, fillT) ?? inkText;
            final chipBtn = GestureDetector(
              key: ValueKey('liquid_chip_${it.id}'),
              onTap: () => _handleChipTap(it),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                onEnter: (_) => setState(() => _hoveredId = it.id),
                onExit: (_) {
                  if (_hoveredId == it.id) setState(() => _hoveredId = null);
                },
                child: ClipRRect(
                  borderRadius: BorderRadius.horizontal(
                    left: Radius.circular(h * 0.5 * (1.0 - 0.72 * fuseT)),
                    right: Radius.circular(h * 0.5),
                  ),
                  child: SizedBox(
                    height: h,
                    child: CustomPaint(
                      painter: _LiquidInkChipFillPainter(
                        fillProgress: fillT,
                        inkColor: inkFill,
                        outlineColor: outlineColor,
                        leftRadius: h * 0.5 * (1.0 - 0.72 * fuseT),
                        rightRadius: h * 0.5,
                      ),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          15 - 3 * fuseT,
                          0,
                          15,
                          0,
                        ),
                        child: Center(
                          child: Text(
                            it.label,
                            style: TextStyle(
                              fontSize: 13.0,
                              fontWeight: FontWeight.w700,
                              color: textCol,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            fusedChipWidget = it.tooltip != null
                ? Tooltip(message: it.tooltip!, child: chipBtn)
                : chipBtn;
          }

          return Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Anchor Pill + Gooey Liquid Metaball Joint + Fused Active Chip
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  anchorPill,
                  if (activeItem != null) ...[
                    // Concave gooey liquid ink bridge + hairline divider inside the waist
                    SizedBox(
                      width: math.max(1.0, bridgeGap + 8.0 * bridgeStrength),
                      height: h,
                      child: CustomPaint(
                        painter: _LiquidMetaballJointPainter(
                          fuseProgress: fuseT,
                          inkColor: inkFill,
                          dividerColor: inkText.withValues(alpha: 0.24 * fuseT),
                        ),
                      ),
                    ),
                    fusedChipWidget!,
                  ],
                ],
              ),
              // Remaining outlined filter chips
              for (final it in restItems) ...[
                const SizedBox(width: 9),
                _OutlinedInkChip(
                  key: ValueKey('liquid_chip_${it.id}'),
                  item: it,
                  height: h,
                  outlineColor: outlineColor,
                  textColor: outlinedText,
                  hovered: _hoveredId == it.id,
                  onHover: (v) {
                    if (v) {
                      setState(() => _hoveredId = it.id);
                    } else if (_hoveredId == it.id) {
                      setState(() => _hoveredId = null);
                    }
                  },
                  onTap: () => _handleChipTap(it),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _OutlinedInkChip extends StatelessWidget {
  const _OutlinedInkChip({
    super.key,
    required this.item,
    required this.height,
    required this.outlineColor,
    required this.textColor,
    required this.hovered,
    required this.onHover,
    required this.onTap,
  });

  final LiquidInkChipItem item;
  final double height;
  final Color outlineColor;
  final Color textColor;
  final bool hovered;
  final ValueChanged<bool> onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final pill = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedScale(
          scale: hovered ? 1.03 : 1.0,
          duration: isAnimationsOff
              ? Duration.zero
              : const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          child: AnimatedContainer(
            duration: isAnimationsOff
                ? Duration.zero
                : const Duration(milliseconds: 150),
            height: height,
            padding: const EdgeInsets.symmetric(horizontal: 15),
            decoration: BoxDecoration(
              color: hovered
                  ? Colors.white.withValues(alpha: 0.08)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(height * 0.5),
              border: Border.all(
                color: hovered
                    ? outlineColor.withValues(alpha: 0.92)
                    : outlineColor,
                width: 1.3,
              ),
            ),
            alignment: Alignment.center,
            child: Text(
              item.label,
              style: TextStyle(
                fontSize: 13.0,
                fontWeight: FontWeight.w700,
                color: textColor,
              ),
            ),
          ),
        ),
      ),
    );
    return item.tooltip != null
        ? Tooltip(message: item.tooltip!, child: pill)
        : pill;
  }
}

/// Paints the signature concave gooey metaball waist connecting the Anchor Pill
/// and the sliding active chip (matching `2SIBXOGlV` shot 10's exact pinch waist!),
/// resolving smoothly into a solid fused joint with a thin vertical divider `|`.
class _LiquidMetaballJointPainter extends CustomPainter {
  _LiquidMetaballJointPainter({
    required this.fuseProgress,
    required this.inkColor,
    required this.dividerColor,
  });

  final double fuseProgress;
  final Color inkColor;
  final Color dividerColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (fuseProgress <= 0.05 || size.isEmpty) return;

    final w = size.width;
    final h = size.height;
    // Slight bleed (-2..w+2) ensures zero subpixel hairline seam against neighboring pills.
    final left = -3.0;
    final right = w + 3.0;

    // Concave waist depth: deep hourglass pinch at mid-fuse (t ~ 0.55),
    // settling into a subtle organic pinch (like shot 10!) at full fuse (t = 1.0).
    final pinchNorm = (1.0 - fuseProgress) * 0.36 + 0.065 * fuseProgress;
    final insetY = (h * pinchNorm).clamp(0.0, h * 0.44);

    final path = Path()
      ..moveTo(left, 0)
      ..quadraticBezierTo(w * 0.5, insetY, right, 0)
      ..lineTo(right, h)
      ..quadraticBezierTo(w * 0.5, h - insetY, left, h)
      ..close();

    final alpha = ((fuseProgress - 0.05) / 0.35).clamp(0.0, 1.0);
    canvas.drawPath(
      path,
      Paint()..color = inkColor.withValues(alpha: alpha),
    );

    // Subtle vertical divider inside the fused pill (`16 results | Tennis`)
    if (fuseProgress > 0.45) {
      final divH = h * 0.44;
      canvas.drawLine(
        Offset(w * 0.5, (h - divH) * 0.5),
        Offset(w * 0.5, (h + divH) * 0.5),
        Paint()
          ..color = dividerColor
          ..strokeWidth = 1.0
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LiquidMetaballJointPainter oldDelegate) =>
      (oldDelegate.fuseProgress - fuseProgress).abs() > 0.002 ||
      oldDelegate.inkColor != inkColor ||
      oldDelegate.dividerColor != dividerColor;
}

/// Floods the selected chip with a smooth radial liquid ink wave originating
/// from its left contact point while fading out the resting outline border.
class _LiquidInkChipFillPainter extends CustomPainter {
  _LiquidInkChipFillPainter({
    required this.fillProgress,
    required this.inkColor,
    required this.outlineColor,
    required this.leftRadius,
    required this.rightRadius,
  });

  final double fillProgress;
  final Color inkColor;
  final Color outlineColor;
  final double leftRadius;
  final double rightRadius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndCorners(
      rect,
      topLeft: Radius.circular(leftRadius),
      bottomLeft: Radius.circular(leftRadius),
      topRight: Radius.circular(rightRadius),
      bottomRight: Radius.circular(rightRadius),
    );

    // Resting outline fades smoothly as ink floods the chip
    if (fillProgress < 0.96) {
      canvas.drawRRect(
        rrect.deflate(0.65),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.3
          ..color = outlineColor.withValues(alpha: (1.0 - fillProgress).clamp(0.0, 1.0)),
      );
    }

    if (fillProgress > 0.01) {
      final dy = size.height * 0.65;
      final maxR = math.sqrt(size.width * size.width + dy * dy) + 4.0;
      final r = maxR * fillProgress;
      canvas.save();
      canvas.clipRRect(rrect);
      canvas.drawCircle(
        Offset(-4.0, size.height * 0.5),
        r,
        Paint()..color = inkColor,
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _LiquidInkChipFillPainter oldDelegate) =>
      (oldDelegate.fillProgress - fillProgress).abs() > 0.002 ||
      oldDelegate.inkColor != inkColor ||
      oldDelegate.outlineColor != outlineColor ||
      (oldDelegate.leftRadius - leftRadius).abs() > 0.1;
}
