import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Canonical official 4-color Google "G" paths (`viewBox="0 0 48 48"`).
const String kGoogleRedSvgPath =
    'M24 9.5c3.54 0 6.71 1.22 9.21 3.6l6.85-6.85C35.9 2.38 30.47 0 24 0 '
    '14.62 0 6.51 5.38 2.56 13.22l7.98 6.19C12.43 13.72 17.74 9.5 24 9.5z';
const String kGoogleBlueSvgPath =
    'M46.98 24.55c0-1.57-.15-3.09-.38-4.55H24v9.02h12.94c-.58 2.96-2.26 '
    '5.48-4.78 7.18l7.73 6c4.51-4.18 7.09-10.36 7.09-17.65z';
const String kGoogleYellowSvgPath =
    'M10.53 28.59c-.48-1.45-.76-2.99-.76-4.59s.27-3.14.76-4.59l-7.98-6.19'
    'C.92 16.46 0 20.12 0 24c0 3.88.92 7.54 2.56 10.78l7.97-6.19z';
const String kGoogleGreenSvgPath =
    'M24 48c6.48 0 11.93-2.13 15.89-5.81l-7.73-6c-2.15 1.45-4.92 2.3-8.16 '
    '2.3-6.26 0-11.57-4.22-13.47-9.91l-7.98 6.19C6.51 42.62 14.62 48 24 48z';

/// Canonical official Telegram paper-plane path (`viewBox="0 0 24 24"` inside `r=12` badge).
const String kTelegramPlaneSvgPath =
    'M16.906 7.224c.1-.002.321.023.465.14a.506.506 0 0 1 .171.325c.016.093'
    '.036.306.02.472-.18 1.898-.962 6.502-1.36 8.627-.168.9-.499 1.201-.82 '
    '1.23-.696.065-1.225-.46-1.9-.902-1.056-.693-1.653-1.124-2.678-1.8-1.185'
    '-.78-.417-1.21.258-1.91.177-.184 3.247-2.977 3.307-3.23.007-.032.014'
    '-.15-.056-.212s-.174-.041-.249-.024c-.106.024-1.793 1.14-5.061 3.345'
    '-.48.33-.913.49-1.302.48-.428-.008-1.252-.241-1.865-.44-.752-.245'
    '-1.349-.374-1.297-.789.027-.216.325-.437.893-.663 3.498-1.524 5.83'
    '-2.529 6.998-3.014 3.332-1.386 4.025-1.627 4.476-1.635z';

final RegExp _svgTokenRe = RegExp(
  r'[MmLlHhVvCcSsAaZz]|[+-]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][+-]?\d+)?',
);

/// Parses standard SVG path data (`M/m`, `L/l`, `H/h`, `V/v`, `C/c`, `S/s`, `A/a`, `Z/z`)
/// into a Flutter [Path] in the path's native viewBox coordinate system.
Path parseSvgPathData(String d) {
  final tokens = _svgTokenRe.allMatches(d).map((m) => m.group(0)!).toList();
  final path = Path();
  var i = 0;
  var cmd = '';
  var prevCmd = '';
  var cx = 0.0, cy = 0.0;
  var sx = 0.0, sy = 0.0;
  var prevCtrlX = 0.0, prevCtrlY = 0.0;

  bool isCommandToken(String t) {
    final c = t.codeUnitAt(0);
    return (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
  }

  double nextNum() => double.parse(tokens[i++]);

  while (i < tokens.length) {
    if (isCommandToken(tokens[i])) {
      cmd = tokens[i++];
    }
    final isRel = cmd.codeUnitAt(0) >= 97;
    switch (cmd) {
      case 'M':
      case 'm':
        final x = nextNum();
        final y = nextNum();
        cx = isRel ? cx + x : x;
        cy = isRel ? cy + y : y;
        sx = cx;
        sy = cy;
        path.moveTo(cx, cy);
        prevCmd = 'M';
        cmd = isRel ? 'l' : 'L';
      case 'L':
      case 'l':
        final x = nextNum();
        final y = nextNum();
        cx = isRel ? cx + x : x;
        cy = isRel ? cy + y : y;
        path.lineTo(cx, cy);
        prevCmd = 'L';
      case 'H':
      case 'h':
        final x = nextNum();
        cx = isRel ? cx + x : x;
        path.lineTo(cx, cy);
        prevCmd = 'H';
      case 'V':
      case 'v':
        final y = nextNum();
        cy = isRel ? cy + y : y;
        path.lineTo(cx, cy);
        prevCmd = 'V';
      case 'C':
      case 'c':
        var x1 = nextNum();
        var y1 = nextNum();
        var x2 = nextNum();
        var y2 = nextNum();
        var x = nextNum();
        var y = nextNum();
        if (isRel) {
          x1 += cx;
          y1 += cy;
          x2 += cx;
          y2 += cy;
          x += cx;
          y += cy;
        }
        path.cubicTo(x1, y1, x2, y2, x, y);
        prevCtrlX = x2;
        prevCtrlY = y2;
        cx = x;
        cy = y;
        prevCmd = 'C';
      case 'S':
      case 's':
        final x1 = (prevCmd == 'C' || prevCmd == 'S') ? (2 * cx - prevCtrlX) : cx;
        final y1 = (prevCmd == 'C' || prevCmd == 'S') ? (2 * cy - prevCtrlY) : cy;
        var x2 = nextNum();
        var y2 = nextNum();
        var x = nextNum();
        var y = nextNum();
        if (isRel) {
          x2 += cx;
          y2 += cy;
          x += cx;
          y += cy;
        }
        path.cubicTo(x1, y1, x2, y2, x, y);
        prevCtrlX = x2;
        prevCtrlY = y2;
        cx = x;
        cy = y;
        prevCmd = 'S';
      case 'A':
      case 'a':
        final rx = nextNum().abs();
        final ry = nextNum().abs();
        final xAxisRot = nextNum();
        final largeArc = nextNum() != 0.0;
        final sweep = nextNum() != 0.0;
        var x = nextNum();
        var y = nextNum();
        if (isRel) {
          x += cx;
          y += cy;
        }
        path.arcToPoint(
          Offset(x, y),
          radius: Radius.elliptical(rx, ry),
          rotation: xAxisRot,
          largeArc: largeArc,
          clockwise: sweep,
        );
        cx = x;
        cy = y;
        prevCmd = 'A';
      case 'Z':
      case 'z':
        path.close();
        cx = sx;
        cy = sy;
        prevCmd = 'Z';
        if (i < tokens.length && !isCommandToken(tokens[i])) {
          cmd = 'M';
        }
      default:
        i++;
    }
  }
  return path;
}

final Path googleRedPath = parseSvgPathData(kGoogleRedSvgPath);
final Path googleBluePath = parseSvgPathData(kGoogleBlueSvgPath);
final Path googleYellowPath = parseSvgPathData(kGoogleYellowSvgPath);
final Path googleGreenPath = parseSvgPathData(kGoogleGreenSvgPath);
final Path telegramPlanePath = parseSvgPathData(kTelegramPlaneSvgPath);

/// Canonical 4-color official Google "G" mark inside a strict `SizedBox.square`.
class GoogleBrandIcon extends StatelessWidget {
  const GoogleBrandIcon({super.key, this.size = 20});
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        size: Size.square(size),
        painter: const _GoogleBrandPainter(),
      ),
    );
  }
}

class _GoogleBrandPainter extends CustomPainter {
  const _GoogleBrandPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final side = math.min(size.width, size.height);
    if (side <= 0) return;
    final scale = side / 48.0;
    // Center the 46.98×48.0 glyph inside the square viewport with uniform scale.
    final dx = (size.width - side) * 0.5 + (48.0 - 46.98) * 0.5 * scale;
    final dy = (size.height - side) * 0.5;

    final p = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    canvas
      ..save()
      ..translate(dx, dy)
      ..scale(scale, scale);

    p.color = const Color(0xFFEA4335);
    canvas.drawPath(googleRedPath, p);

    p.color = const Color(0xFF4285F4);
    canvas.drawPath(googleBluePath, p);

    p.color = const Color(0xFFFBBC05);
    canvas.drawPath(googleYellowPath, p);

    p.color = const Color(0xFF34A853);
    canvas.drawPath(googleGreenPath, p);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _GoogleBrandPainter oldDelegate) => false;
}

/// Canonical official Telegram icon inside a strict `SizedBox.square`.
///
/// When [badge] is `true` (default), renders the official `#2AABEE` circular badge
/// with the crisp white paper-plane silhouette (`0 0 24 24`).
/// When [badge] is `false`, renders the official paper-plane silhouette alone using
/// [color] (or `IconTheme.of(context).color`) optically centered inside [size].
class TelegramBrandIcon extends StatelessWidget {
  const TelegramBrandIcon({
    super.key,
    this.size = 22,
    this.badge = true,
    this.color,
  });

  final double size;
  final bool badge;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final effectiveColor =
        color ?? IconTheme.of(context).color ?? Theme.of(context).colorScheme.onPrimary;
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        size: Size.square(size),
        painter: _TelegramBrandPainter(
          badge: badge,
          color: effectiveColor,
        ),
      ),
    );
  }
}

class _TelegramBrandPainter extends CustomPainter {
  const _TelegramBrandPainter({
    required this.badge,
    required this.color,
  });

  final bool badge;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final side = math.min(size.width, size.height);
    if (side <= 0) return;

    final p = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    if (badge) {
      final scale = side / 24.0;
      final dx = (size.width - side) * 0.5;
      final dy = (size.height - side) * 0.5;

      canvas
        ..save()
        ..translate(dx, dy)
        ..scale(scale, scale);

      p.color = const Color(0xFF2AABEE);
      canvas.drawCircle(const Offset(12.0, 12.0), 12.0, p);

      p.color = Colors.white;
      canvas.drawPath(telegramPlanePath, p);

      canvas.restore();
      return;
    }

    // Standalone plane silhouette (`x: 4.54..17.56`, `y: 7.22..18.02` in `0 0 24 24`):
    // scale uniformly and optically center the visual mass of the paper plane.
    final scale = side / 14.6;
    final cx = size.width * 0.5 - 11.35 * scale;
    final cy = size.height * 0.5 - 12.62 * scale;

    canvas
      ..save()
      ..translate(cx, cy)
      ..scale(scale, scale);

    p.color = color;
    canvas.drawPath(telegramPlanePath, p);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _TelegramBrandPainter oldDelegate) =>
      oldDelegate.badge != badge || oldDelegate.color != color;
}

/// Shared `38×38`, `borderRadius: 12` icon container matching `SettingsIcon`
/// in `settings_page.dart` so brand marks align identically with Material icons
/// across «Способы входа».
class SettingsBrandIcon extends StatelessWidget {
  const SettingsBrandIcon({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: .65),
        borderRadius: BorderRadius.circular(12),
      ),
      alignment: Alignment.center,
      child: child,
    );
  }
}
