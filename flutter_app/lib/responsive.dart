// Shared Material 3 adaptive screen metrics and safe text-scale wrappers for
// universal continuous adaptation across all resolutions, aspect ratios,
// orientations, split-screen multi-window, and foldables (280dp Fold cover ->
// 320dp SE -> 360dp Infinix XOS -> 393dp Poco HyperOS -> 412dp Pixel ->
// 600–1024dp unfolded foldables/tablets & 320–480dp landscape/split-screen).
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Logical viewport width tiers across phone families, display-zoom modes, and foldables.
enum ScreenWidthTier {
  /// `< 345dp`: Fold outer covers (`280x653`) and zoomed/compact phones (`320x711`, `320x568`).
  ultraCompact,

  /// `345..379dp`: Standard 720p phones (Infinix XOS `360x800`) and zoomed 1080p (`360x800`).
  compact,

  /// `380..404dp`: Standard MIUI/HyperOS 1080p phones (Poco `393x873`, `390x844`).
  medium,

  /// `>= 405dp`: Pixel (`412x915`), Max/Ultra (`430–480dp`), and foldables/tablets (`600dp+`).
  expanded,
}

/// Adaptive layout metrics derived continuously from [MediaQuery] / constraints.
@immutable
class ScreenLayout {
  const ScreenLayout._({
    required this.size,
    required this.padding,
    required this.viewPadding,
    required this.viewInsets,
    required this.textScaler,
  });

  factory ScreenLayout.of(BuildContext context) {
    final mq = MediaQuery.of(context);
    return ScreenLayout._(
      size: mq.size,
      padding: mq.padding,
      viewPadding: mq.viewPadding,
      viewInsets: mq.viewInsets,
      textScaler: mq.textScaler,
    );
  }

  final Size size;
  final EdgeInsets padding;
  final EdgeInsets viewPadding;
  final EdgeInsets viewInsets;
  final TextScaler textScaler;

  double get width => size.width;
  double get height => size.height;

  ScreenWidthTier get tier {
    if (width < 345) return ScreenWidthTier.ultraCompact;
    if (width < 380) return ScreenWidthTier.compact;
    if (width < 405) return ScreenWidthTier.medium;
    return ScreenWidthTier.expanded;
  }

  /// Ultra-narrow outer screens (`280–309dp`, e.g. Galaxy Z Fold outer cover).
  bool get isFoldCover => width < 310;

  bool get isUltraCompact => width < 345;
  bool get isNarrow => width < 365;
  bool get isCompact => width < 380;
  bool get isMedium => width >= 380 && width < 405;
  bool get isExpanded => width >= 405;

  /// Unfolded foldables and small tablets (`>= 600dp`, e.g. `673x841`, `717x882`, `768x1024`).
  bool get isWide => width >= 600;

  /// True when the full viewport activates the Landscape Split-Cockpit shell
  /// (`width > height && width >= 560 && height >= 280`, e.g. `800x360`, `667x375`).
  static bool isCockpitSize(Size size) =>
      size.width > size.height && size.width >= 560 && size.height >= 280;

  bool get isLandscapeCockpit => isCockpitSize(size);

  /// Landscape aspect ratio or landscape cockpit pane (`width > height * 1.05 || height < 460`).
  bool get isLandscape => width > height * 1.05 || height < 460;

  /// Classic Android 3-button navigation bar (`>= 40dp` bottom inset on XOS/MIUI).
  bool get hasThreeButtonNav => viewPadding.bottom >= 40 || padding.bottom >= 40;

  /// Usable vertical space after system bars and soft keyboard.
  double get usableHeight =>
      math.max(0.0, height - padding.top - padding.bottom - viewInsets.bottom);

  /// Short vertical space: `< 750dp` height or large 3-button system navigation bar.
  bool get isShort => height < 750 || hasThreeButtonNav;

  /// Ultra-short height (`< 640dp`, e.g. `320x568` SE or `360x640` 16:9).
  bool get isVeryShort => height < 640;

  /// Android split-screen multi-window, landscape phone, or keyboard-compressed viewport (`< 560dp`).
  bool get isSplitOrShort => height < 560 || usableHeight < 480;

  /// Effective text scale factor for `14dp` body text.
  double get scaleFactor => textScaler.scale(14.0) / 14.0;

  /// Continuous horizontal page gutter:
  /// - `10dp` on `< 310dp` (Fold cover `280dp`)
  /// - `12dp` on `310..364dp` (`320–360dp` compact)
  /// - `16dp` on `365..599dp` (standard `375–480dp` phones — preserves `412dp` golden metrics)
  /// - `24dp` on `>= 600dp` (unfolded foldables & tablets)
  double get horizontalPadding {
    if (width < 310) return 10.0;
    if (width < 365) return 12.0;
    if (width >= 600) return 24.0;
    return 16.0;
  }

  EdgeInsets get pageHorizontalInsets => EdgeInsets.symmetric(horizontal: horizontalPadding);

  /// Full-screen player horizontal gutter scaled smoothly across `280dp..600dp+`.
  double get playerHorizontalPadding {
    if (width < 310) return 12.0;
    if (width < 345) return 14.0;
    if (width < 380) return 18.0;
    return 22.0;
  }

  /// Max readable width for centered single-column content / modal sheets on foldables & tablets.
  double get readableMaxWidth => 560.0;

  /// Safe width for modal `AlertDialog` content so dialogs never overflow `280–320dp` viewports.
  double get dialogContentWidth =>
      (width - horizontalPadding * 2 - 32.0).clamp(220.0, 360.0);

  /// Adaptive grid column count (`2 -> 3 -> 4`) based on available width.
  int gridColumns({double minTileWidth = 160.0, int min = 2, int max = 4}) {
    final inner = math.max(width - horizontalPadding * 2, minTileWidth);
    return (inner / minTileWidth).floor().clamp(min, max);
  }

  /// Tighter visual density on `< 380dp` or split-screen so multi-icon rows never push or wrap awkwardly.
  VisualDensity get iconDensity =>
      (isCompact || isSplitOrShort) ? VisualDensity.compact : VisualDensity.standard;

  /// Tap-target box size for dense icon rows (`34dp` on `<310dp`, `36dp` on `<345dp`, `40dp` on `<380dp`, `44dp` otherwise).
  double get iconTapSize {
    if (width < 310) return 34.0;
    if (width < 345) return 36.0;
    if (width < 380) return 40.0;
    return 44.0;
  }

  BoxConstraints get compactIconConstraints => BoxConstraints.tightFor(
        width: iconTapSize,
        height: iconTapSize,
      );

  ButtonStyle compactIconButtonStyle({double? size, EdgeInsetsGeometry? padding}) {
    final dim = size ?? iconTapSize;
    return IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: iconDensity,
      minimumSize: Size.square(dim),
      fixedSize: Size.square(dim),
      padding: padding ?? EdgeInsets.zero,
    );
  }
}

/// Clamps extreme OS font/display scaling (`0.85x..1.50x`) so XOS/MIUI/HyperOS
/// zoom cannot push icons out of alignment while keeping `1.0x` untouched.
class ClampedTextScale extends StatelessWidget {
  const ClampedTextScale({
    super.key,
    required this.child,
    this.minScale = 0.85,
    this.maxScale = 1.18,
  });

  /// Global app-level clamp for `MaterialApp.builder`.
  const ClampedTextScale.app({
    super.key,
    required this.child,
  })  : minScale = 0.85,
        maxScale = 1.18;

  /// Dense chrome clamp (`NavigationBar`, `MiniPlayer`, transport controls, segmented pills).
  const ClampedTextScale.chrome({
    super.key,
    required this.child,
    this.maxScale = 1.08,
  }) : minScale = 0.85;

  final Widget child;
  final double minScale;
  final double maxScale;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.maybeOf(context);
    if (mq == null) return child;
    final w = mq.size.width;
    final widthCap = w < 310 ? 1.04 : (w < 345 ? 1.12 : maxScale);
    final effectiveMax = math.min(maxScale, widthCap);
    final clampedScaler = mq.textScaler.clamp(
      minScaleFactor: minScale,
      maxScaleFactor: effectiveMax,
    );
    if (clampedScaler == mq.textScaler) return child;
    return MediaQuery(
      data: mq.copyWith(textScaler: clampedScaler),
      child: child,
    );
  }
}
