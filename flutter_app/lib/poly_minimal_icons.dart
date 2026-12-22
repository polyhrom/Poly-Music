// Crisp 1.5px stroke minimalist vector icons for Poly Music Desktop & Mobile.
// Replaces chunky generic Material Icons with optically balanced Swiss hairlines.
import 'dart:math' as math;

import 'package:flutter/material.dart';

enum PolyIconKind {
  home,
  search,
  library,
  profile,
  settings,
  week,
  history,
  together,
  feedback,
  sidebarToggle,
  queue,
  lyrics,
  heart,
  ban,
  shuffle,
  prev,
  next,
  repeat,
  repeatOne,
  volume,
  volumeMuted,
  expand,
  collapse,
  bell,
  plus,
  // Settings V9 & Progress Bar 1.5px stroke icons
  palette,
  wave,
  shield,
  database,
  pbLine,
  pbWave,
  pbCar,
  pbDuck,
  pbNyan,
  pbCosmic,
  zoom,
  snow,
  clock,
  windowPause,
  globe,
  keyboard,
  speaker,
  eq,
  quality,
  crossfade,
  normalize,
  moon,
  cache,
  download,
  importIcon,
  eyeOff,
  tune,
  flame,
  chevronDown,
  chevronRight,
  check,
}

class PolyMinimalIcon extends StatelessWidget {
  const PolyMinimalIcon(
    this.kind, {
    super.key,
    this.size = 18.0,
    required this.color,
    this.active = false,
    this.strokeWidth = 1.5,
  });

  final PolyIconKind kind;
  final double size;
  final Color color;
  final bool active;
  final double strokeWidth;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        size: Size.square(size),
        painter: _PolyMinimalIconPainter(
          kind: kind,
          color: color,
          active: active,
          strokeWidth: strokeWidth,
        ),
      ),
    );
  }
}

class _PolyMinimalIconPainter extends CustomPainter {
  const _PolyMinimalIconPainter({
    required this.kind,
    required this.color,
    required this.active,
    required this.strokeWidth,
  });

  final PolyIconKind kind;
  final Color color;
  final bool active;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 20.0;
    canvas.save();
    canvas.scale(s, s);

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = active ? (strokeWidth + 0.15) : strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    final fill = Paint()
      ..color = color.withValues(alpha: active ? 0.18 : 0.0)
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    switch (kind) {
      case PolyIconKind.home:
        final p = Path()
          ..moveTo(3.2, 8.8)
          ..lineTo(10.0, 3.2)
          ..lineTo(16.8, 8.8)
          ..lineTo(16.8, 15.8)
          ..quadraticBezierTo(16.8, 16.9, 15.7, 16.9)
          ..lineTo(12.2, 16.9)
          ..lineTo(12.2, 12.2)
          ..quadraticBezierTo(12.2, 11.2, 11.2, 11.2)
          ..lineTo(8.8, 11.2)
          ..quadraticBezierTo(7.8, 11.2, 7.8, 12.2)
          ..lineTo(7.8, 16.9)
          ..lineTo(4.3, 16.9)
          ..quadraticBezierTo(3.2, 16.9, 3.2, 15.8)
          ..close();
        if (active) canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case PolyIconKind.search:
        if (active) {
          canvas.drawCircle(const Offset(9.0, 9.0), 5.6, fill);
        }
        canvas.drawCircle(const Offset(9.0, 9.0), 5.6, stroke);
        canvas.drawLine(const Offset(13.3, 13.3), const Offset(16.9, 16.9), stroke);

      case PolyIconKind.library:
        final r1 = RRect.fromRectAndRadius(
          const Rect.fromLTWH(3.0, 4.0, 3.9, 12.4),
          const Radius.circular(1.1),
        );
        final r2 = RRect.fromRectAndRadius(
          const Rect.fromLTWH(8.5, 4.0, 3.8, 12.4),
          const Radius.circular(1.1),
        );
        if (active) {
          canvas.drawRRect(r1, fill);
          canvas.drawRRect(r2, fill);
        }
        canvas.drawRRect(r1, stroke);
        canvas.drawRRect(r2, stroke);
        canvas.drawLine(const Offset(14.3, 4.6), const Offset(17.3, 15.6), stroke);

      case PolyIconKind.profile:
        if (active) canvas.drawCircle(const Offset(10.0, 6.8), 3.3, fill);
        canvas.drawCircle(const Offset(10.0, 6.8), 3.3, stroke);
        final arc = Path()
          ..moveTo(4.0, 16.6)
          ..quadraticBezierTo(4.8, 12.4, 10.0, 12.4)
          ..quadraticBezierTo(15.2, 12.4, 16.0, 16.6);
        canvas.drawPath(arc, stroke);

      case PolyIconKind.settings:
        canvas.drawLine(const Offset(3.8, 6.4), const Offset(16.2, 6.4), stroke);
        canvas.drawLine(const Offset(3.8, 13.6), const Offset(16.2, 13.6), stroke);
        final knobFill = Paint()
          ..color = active ? color : color.withValues(alpha: 0.25)
          ..style = PaintingStyle.fill;
        canvas.drawCircle(const Offset(7.5, 6.4), 2.1, knobFill);
        canvas.drawCircle(const Offset(7.5, 6.4), 2.1, stroke);
        canvas.drawCircle(const Offset(12.5, 13.6), 2.1, knobFill);
        canvas.drawCircle(const Offset(12.5, 13.6), 2.1, stroke);

      case PolyIconKind.week:
        final star = Path()
          ..moveTo(10.0, 2.7)
          ..lineTo(11.8, 7.6)
          ..lineTo(16.7, 9.4)
          ..lineTo(11.8, 11.2)
          ..lineTo(10.0, 16.1)
          ..lineTo(8.2, 11.2)
          ..lineTo(3.3, 9.4)
          ..lineTo(8.2, 7.6)
          ..close();
        if (active) canvas.drawPath(star, fill);
        canvas.drawPath(star, stroke);

      case PolyIconKind.history:
        final rect = Rect.fromCircle(center: const Offset(10.0, 10.0), radius: 6.4);
        canvas.drawArc(rect, -math.pi * 0.72, math.pi * 1.72, false, stroke);
        final arrow = Path()
          ..moveTo(3.6, 5.2)
          ..lineTo(3.7, 8.2)
          ..lineTo(6.7, 8.0);
        canvas.drawPath(arrow, stroke);
        canvas.drawLine(const Offset(10.0, 6.6), const Offset(10.0, 10.1), stroke);
        canvas.drawLine(const Offset(10.0, 10.1), const Offset(12.5, 11.6), stroke);

      case PolyIconKind.together:
        if (active) {
          canvas.drawCircle(const Offset(7.5, 10.0), 4.2, fill);
          canvas.drawCircle(const Offset(12.5, 10.0), 4.2, fill);
        }
        canvas.drawCircle(const Offset(7.5, 10.0), 4.2, stroke);
        canvas.drawCircle(const Offset(12.5, 10.0), 4.2, stroke);

      case PolyIconKind.feedback:
        final bubble = RRect.fromRectAndRadius(
          const Rect.fromLTWH(3.2, 3.6, 13.6, 10.6),
          const Radius.circular(3.0),
        );
        if (active) canvas.drawRRect(bubble, fill);
        canvas.drawRRect(bubble, stroke);
        canvas.drawLine(const Offset(6.5, 7.6), const Offset(13.5, 7.6), stroke);
        canvas.drawLine(const Offset(6.5, 10.6), const Offset(11.0, 10.6), stroke);
        final tail = Path()
          ..moveTo(6.5, 14.2)
          ..lineTo(5.4, 16.9)
          ..lineTo(9.2, 14.2);
        canvas.drawPath(tail, stroke);

      case PolyIconKind.sidebarToggle:
        final frame = RRect.fromRectAndRadius(
          const Rect.fromLTWH(2.6, 3.6, 14.8, 12.8),
          const Radius.circular(3.0),
        );
        canvas.drawRRect(frame, stroke);
        canvas.drawLine(const Offset(7.6, 3.6), const Offset(7.6, 16.4), stroke);

      case PolyIconKind.queue:
        canvas.drawLine(const Offset(3.5, 5.5), const Offset(16.5, 5.5), stroke);
        canvas.drawLine(const Offset(3.5, 10.0), const Offset(12.5, 10.0), stroke);
        canvas.drawLine(const Offset(3.5, 14.5), const Offset(10.2, 14.5), stroke);
        final tri = Path()
          ..moveTo(14.3, 11.2)
          ..lineTo(17.1, 13.0)
          ..lineTo(14.3, 14.8)
          ..close();
        canvas.drawPath(tri, Paint()..color = color);

      case PolyIconKind.lyrics:
        final box = RRect.fromRectAndRadius(
          const Rect.fromLTWH(3.2, 3.5, 13.6, 11.0),
          const Radius.circular(3.0),
        );
        canvas.drawRRect(box, stroke);
        canvas.drawLine(const Offset(6.5, 7.5), const Offset(13.5, 7.5), stroke);
        canvas.drawLine(const Offset(6.5, 10.7), const Offset(11.0, 10.7), stroke);

      case PolyIconKind.heart:
        final hp = Path()
          ..moveTo(10.0, 16.4)
          ..cubicTo(6.0, 13.4, 3.2, 10.8, 3.2, 7.4)
          ..cubicTo(3.2, 5.1, 4.9, 3.6, 7.0, 3.6)
          ..cubicTo(8.4, 3.6, 9.4, 4.3, 10.0, 5.4)
          ..cubicTo(10.6, 4.3, 11.6, 3.6, 13.0, 3.6)
          ..cubicTo(15.1, 3.6, 16.8, 5.1, 16.8, 7.4)
          ..cubicTo(16.8, 10.8, 14.0, 13.4, 10.0, 16.4)
          ..close();
        if (active) {
          canvas.drawPath(
            hp,
            Paint()
              ..color = color
              ..style = PaintingStyle.fill
              ..isAntiAlias = true,
          );
        }
        canvas.drawPath(hp, stroke);

      case PolyIconKind.ban:
        canvas.drawCircle(const Offset(10.0, 10.0), 6.2, stroke);
        canvas.drawLine(const Offset(5.8, 5.8), const Offset(14.2, 14.2), stroke);

      case PolyIconKind.shuffle:
        final p1 = Path()
          ..moveTo(3.2, 6.2)
          ..lineTo(6.6, 6.2)
          ..lineTo(13.2, 13.8)
          ..lineTo(16.6, 13.8);
        final p2 = Path()
          ..moveTo(3.2, 13.8)
          ..lineTo(6.6, 13.8)
          ..lineTo(8.8, 11.3);
        final p3 = Path()
          ..moveTo(11.2, 8.7)
          ..lineTo(13.2, 6.2)
          ..lineTo(16.6, 6.2);
        canvas.drawPath(p1, stroke);
        canvas.drawPath(p2, stroke);
        canvas.drawPath(p3, stroke);
        final a1 = Path()
          ..moveTo(14.5, 4.3)
          ..lineTo(16.8, 6.2)
          ..lineTo(14.5, 8.1);
        final a2 = Path()
          ..moveTo(14.5, 11.9)
          ..lineTo(16.8, 13.8)
          ..lineTo(14.5, 15.7);
        canvas.drawPath(a1, stroke);
        canvas.drawPath(a2, stroke);

      case PolyIconKind.prev:
        canvas.drawLine(const Offset(4.8, 4.8), const Offset(4.8, 15.2), stroke);
        final tp = Path()
          ..moveTo(15.2, 4.8)
          ..lineTo(7.4, 10.0)
          ..lineTo(15.2, 15.2)
          ..close();
        canvas.drawPath(tp, stroke);

      case PolyIconKind.next:
        canvas.drawLine(const Offset(15.2, 4.8), const Offset(15.2, 15.2), stroke);
        final tn = Path()
          ..moveTo(4.8, 4.8)
          ..lineTo(12.6, 10.0)
          ..lineTo(4.8, 15.2)
          ..close();
        canvas.drawPath(tn, stroke);

      case PolyIconKind.repeat:
      case PolyIconKind.repeatOne:
        final topArc = Path()
          ..moveTo(4.0, 9.2)
          ..lineTo(4.0, 7.6)
          ..quadraticBezierTo(4.0, 5.4, 6.2, 5.4)
          ..lineTo(15.8, 5.4);
        final topArr = Path()
          ..moveTo(13.6, 3.4)
          ..lineTo(16.0, 5.4)
          ..lineTo(13.6, 7.4);
        final botArc = Path()
          ..moveTo(16.0, 10.8)
          ..lineTo(16.0, 12.4)
          ..quadraticBezierTo(16.0, 14.6, 13.8, 14.6)
          ..lineTo(4.2, 14.6);
        final botArr = Path()
          ..moveTo(6.4, 12.6)
          ..lineTo(4.0, 14.6)
          ..lineTo(6.4, 16.6);
        canvas.drawPath(topArc, stroke);
        canvas.drawPath(topArr, stroke);
        canvas.drawPath(botArc, stroke);
        canvas.drawPath(botArr, stroke);
        if (kind == PolyIconKind.repeatOne) {
          canvas.drawLine(const Offset(10.0, 8.0), const Offset(10.0, 12.0), stroke);
          canvas.drawLine(const Offset(9.0, 8.8), const Offset(10.0, 8.0), stroke);
        }

      case PolyIconKind.volume:
      case PolyIconKind.volumeMuted:
        final sp = Path()
          ..moveTo(3.4, 8.0)
          ..lineTo(6.4, 8.0)
          ..lineTo(10.2, 4.8)
          ..lineTo(10.2, 15.2)
          ..lineTo(6.4, 12.0)
          ..lineTo(3.4, 12.0)
          ..close();
        canvas.drawPath(sp, stroke);
        if (kind == PolyIconKind.volume) {
          canvas.drawArc(
            Rect.fromCircle(center: const Offset(10.2, 10.0), radius: 3.4),
            -0.72,
            1.44,
            false,
            stroke,
          );
          canvas.drawArc(
            Rect.fromCircle(center: const Offset(10.2, 10.0), radius: 6.0),
            -0.78,
            1.56,
            false,
            stroke,
          );
        } else {
          canvas.drawLine(const Offset(13.0, 7.6), const Offset(17.0, 12.4), stroke);
          canvas.drawLine(const Offset(17.0, 7.6), const Offset(13.0, 12.4), stroke);
        }

      case PolyIconKind.expand:
        final e1 = Path()
          ..moveTo(11.6, 4.2)
          ..lineTo(15.8, 4.2)
          ..lineTo(15.8, 8.4);
        final e2 = Path()
          ..moveTo(8.4, 15.8)
          ..lineTo(4.2, 15.8)
          ..lineTo(4.2, 11.6);
        canvas.drawPath(e1, stroke);
        canvas.drawLine(const Offset(15.8, 4.2), const Offset(11.2, 8.8), stroke);
        canvas.drawPath(e2, stroke);
        canvas.drawLine(const Offset(4.2, 15.8), const Offset(8.8, 11.2), stroke);

      case PolyIconKind.collapse:
        final c1 = Path()
          ..moveTo(11.4, 4.4)
          ..lineTo(11.4, 8.6)
          ..lineTo(15.6, 8.6);
        final c2 = Path()
          ..moveTo(8.6, 15.6)
          ..lineTo(8.6, 11.4)
          ..lineTo(4.4, 11.4);
        canvas.drawPath(c1, stroke);
        canvas.drawLine(const Offset(15.8, 4.2), const Offset(11.4, 8.6), stroke);
        canvas.drawPath(c2, stroke);
        canvas.drawLine(const Offset(4.2, 15.8), const Offset(8.6, 11.4), stroke);

      case PolyIconKind.bell:
        final bp = Path()
          ..moveTo(5.2, 13.8)
          ..lineTo(5.2, 9.2)
          ..cubicTo(5.2, 6.2, 7.2, 4.2, 10.0, 4.2)
          ..cubicTo(12.8, 4.2, 14.8, 6.2, 14.8, 9.2)
          ..lineTo(14.8, 13.8)
          ..lineTo(16.4, 14.8)
          ..lineTo(3.6, 14.8)
          ..close();
        if (active) canvas.drawPath(bp, fill);
        canvas.drawPath(bp, stroke);
        canvas.drawArc(
          const Rect.fromLTWH(8.2, 14.8, 3.6, 2.6),
          0.0,
          math.pi,
          false,
          stroke,
        );
        canvas.drawLine(const Offset(10.0, 3.0), const Offset(10.0, 4.2), stroke);

      case PolyIconKind.plus:
        canvas.drawLine(const Offset(10.0, 4.5), const Offset(10.0, 15.5), stroke);
        canvas.drawLine(const Offset(4.5, 10.0), const Offset(15.5, 10.0), stroke);

      case PolyIconKind.palette:
        canvas.drawCircle(const Offset(10.0, 10.0), 6.4, stroke);
        final dot = Paint()..color = color..style = PaintingStyle.fill;
        canvas.drawCircle(const Offset(7.4, 8.4), 1.0, dot);
        canvas.drawCircle(const Offset(12.4, 7.8), 1.0, dot);
        canvas.drawCircle(const Offset(13.0, 11.8), 1.0, dot);

      case PolyIconKind.wave:
        final wp = Path()
          ..moveTo(2.6, 10.0)
          ..cubicTo(4.8, 5.4, 7.6, 5.4, 10.0, 10.0)
          ..cubicTo(12.4, 14.6, 15.2, 14.6, 17.4, 10.0);
        canvas.drawPath(wp, stroke);

      case PolyIconKind.shield:
        final sp = Path()
          ..moveTo(10.0, 2.9)
          ..lineTo(4.2, 5.3)
          ..lineTo(4.2, 9.8)
          ..cubicTo(4.2, 13.4, 6.7, 16.4, 10.0, 17.4)
          ..cubicTo(13.3, 16.4, 15.8, 13.4, 15.8, 9.8)
          ..lineTo(15.8, 5.3)
          ..close();
        if (active) canvas.drawPath(sp, fill);
        canvas.drawPath(sp, stroke);

      case PolyIconKind.database:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(3.4, 4.2, 13.2, 4.8), const Radius.circular(1.8)),
          stroke,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(3.4, 11.0, 13.2, 4.8), const Radius.circular(1.8)),
          stroke,
        );

      case PolyIconKind.pbLine:
        canvas.drawLine(const Offset(2.5, 10.0), const Offset(17.5, 10.0), stroke);
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(8.4, 7.7, 5.2, 4.6), const Radius.circular(2.3)),
          Paint()..color = color..style = PaintingStyle.fill,
        );

      case PolyIconKind.pbWave:
        canvas.drawLine(const Offset(3.5, 8.5), const Offset(3.5, 11.5), stroke);
        canvas.drawLine(const Offset(6.8, 6.0), const Offset(6.8, 14.0), stroke);
        canvas.drawLine(const Offset(10.0, 4.5), const Offset(10.0, 15.5), stroke);
        canvas.drawLine(const Offset(13.2, 7.0), const Offset(13.2, 13.0), stroke);
        canvas.drawLine(const Offset(16.5, 8.5), const Offset(16.5, 11.5), stroke);

      case PolyIconKind.pbCar:
        final cp = Path()
          ..moveTo(3.0, 12.6)
          ..lineTo(3.0, 10.6)
          ..lineTo(4.9, 7.6)
          ..lineTo(12.2, 7.6)
          ..lineTo(14.5, 10.0)
          ..lineTo(17.0, 10.2)
          ..lineTo(17.0, 12.6)
          ..close();
        canvas.drawPath(cp, stroke);
        canvas.drawCircle(const Offset(6.2, 13.2), 1.4, stroke);
        canvas.drawCircle(const Offset(13.8, 13.2), 1.4, stroke);

      case PolyIconKind.pbDuck:
        final dp = Path()
          ..moveTo(4.4, 12.4)
          ..cubicTo(4.4, 14.3, 6.2, 15.3, 9.2, 15.3)
          ..lineTo(13.0, 15.3)
          ..cubicTo(14.8, 15.3, 16.0, 14.2, 16.0, 12.7)
          ..cubicTo(16.0, 11.4, 15.0, 10.5, 13.5, 10.4)
          ..lineTo(12.2, 10.3)
          ..cubicTo(12.0, 9.0, 12.6, 7.8, 12.6, 6.9)
          ..cubicTo(12.6, 5.8, 11.7, 5.0, 10.5, 5.0)
          ..cubicTo(9.4, 5.0, 8.6, 5.7, 8.4, 6.8)
          ..lineTo(6.8, 7.5)
          ..lineTo(8.3, 8.2)
          ..cubicTo(8.1, 9.4, 7.2, 10.2, 5.9, 10.4)
          ..cubicTo(4.9, 10.6, 4.4, 11.4, 4.4, 12.4)
          ..close();
        canvas.drawPath(dp, stroke);

      case PolyIconKind.pbNyan:
        final w1 = Path()
          ..moveTo(2.4, 8.4)
          ..quadraticBezierTo(3.8, 7.2, 4.6, 8.4)
          ..quadraticBezierTo(5.4, 9.6, 6.6, 8.4);
        final w2 = Path()
          ..moveTo(2.4, 11.6)
          ..quadraticBezierTo(3.8, 10.4, 4.6, 11.6)
          ..quadraticBezierTo(5.4, 12.8, 6.6, 11.6);
        canvas.drawPath(w1, stroke);
        canvas.drawPath(w2, stroke);
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(8.6, 6.8, 8.4, 6.4), const Radius.circular(1.6)),
          stroke,
        );
        final ears = Path()
          ..moveTo(10.0, 6.8)
          ..lineTo(10.8, 5.0)
          ..lineTo(12.0, 6.8)
          ..moveTo(15.6, 6.8)
          ..lineTo(14.8, 5.0)
          ..lineTo(13.6, 6.8);
        canvas.drawPath(ears, stroke);

      case PolyIconKind.pbCosmic:
        final star = Path()
          ..moveTo(10.0, 3.2)
          ..lineTo(11.4, 8.0)
          ..lineTo(16.2, 9.5)
          ..lineTo(11.4, 11.0)
          ..lineTo(10.0, 15.8)
          ..lineTo(8.6, 11.0)
          ..lineTo(3.8, 9.5)
          ..lineTo(8.6, 8.0)
          ..close();
        canvas.drawPath(star, stroke);
        canvas.drawCircle(
          const Offset(15.4, 4.6),
          0.95,
          Paint()..color = color..style = PaintingStyle.fill,
        );

      case PolyIconKind.zoom:
        canvas.drawCircle(const Offset(10.0, 10.0), 6.2, stroke);
        canvas.drawLine(const Offset(10.0, 7.0), const Offset(10.0, 13.0), stroke);
        canvas.drawLine(const Offset(7.0, 10.0), const Offset(13.0, 10.0), stroke);

      case PolyIconKind.snow:
        canvas.drawLine(const Offset(10.0, 2.8), const Offset(10.0, 17.2), stroke);
        canvas.drawLine(const Offset(2.8, 10.0), const Offset(17.2, 10.0), stroke);
        canvas.drawLine(const Offset(5.0, 5.0), const Offset(15.0, 15.0), stroke);
        canvas.drawLine(const Offset(15.0, 5.0), const Offset(5.0, 15.0), stroke);

      case PolyIconKind.clock:
        canvas.drawCircle(const Offset(10.0, 10.0), 6.2, stroke);
        final ck = Path()
          ..moveTo(10.0, 6.6)
          ..lineTo(10.0, 10.2)
          ..lineTo(12.6, 11.6);
        canvas.drawPath(ck, stroke);

      case PolyIconKind.windowPause:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(3.2, 4.2, 13.6, 11.6), const Radius.circular(2.4)),
          stroke,
        );
        canvas.drawLine(const Offset(3.2, 8.0), const Offset(16.8, 8.0), stroke);

      case PolyIconKind.globe:
        canvas.drawCircle(const Offset(10.0, 10.0), 6.4, stroke);
        canvas.drawOval(
          Rect.fromCenter(center: const Offset(10.0, 10.0), width: 6.0, height: 12.8),
          stroke,
        );
        canvas.drawLine(const Offset(3.6, 10.0), const Offset(16.4, 10.0), stroke);

      case PolyIconKind.keyboard:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(2.8, 5.4, 14.4, 9.2), const Radius.circular(2.2)),
          stroke,
        );
        canvas.drawLine(const Offset(6.0, 8.8), const Offset(8.0, 8.8), stroke);
        canvas.drawLine(const Offset(10.0, 8.8), const Offset(14.0, 8.8), stroke);
        canvas.drawLine(const Offset(7.0, 11.8), const Offset(13.0, 11.8), stroke);

      case PolyIconKind.speaker:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(5.0, 2.8, 10.0, 14.4), const Radius.circular(2.2)),
          stroke,
        );
        canvas.drawCircle(const Offset(10.0, 12.0), 2.4, stroke);
        canvas.drawCircle(
          const Offset(10.0, 6.2),
          0.85,
          Paint()..color = color..style = PaintingStyle.fill,
        );

      case PolyIconKind.eq:
        canvas.drawLine(const Offset(5.2, 4.0), const Offset(5.2, 16.0), stroke);
        canvas.drawLine(const Offset(10.0, 4.0), const Offset(10.0, 16.0), stroke);
        canvas.drawLine(const Offset(14.8, 4.0), const Offset(14.8, 16.0), stroke);
        final knob = Paint()..color = color..style = PaintingStyle.fill;
        canvas.drawCircle(const Offset(5.2, 8.0), 1.4, knob);
        canvas.drawCircle(const Offset(10.0, 12.2), 1.4, knob);
        canvas.drawCircle(const Offset(14.8, 6.8), 1.4, knob);

      case PolyIconKind.quality:
        canvas.drawLine(const Offset(3.2, 12.0), const Offset(3.2, 8.0), stroke);
        canvas.drawLine(const Offset(6.6, 14.2), const Offset(6.6, 5.8), stroke);
        canvas.drawLine(const Offset(10.0, 16.0), const Offset(10.0, 4.0), stroke);
        canvas.drawLine(const Offset(13.4, 13.4), const Offset(13.4, 6.6), stroke);
        canvas.drawLine(const Offset(16.8, 11.6), const Offset(16.8, 8.4), stroke);

      case PolyIconKind.crossfade:
        final cf = Path()
          ..moveTo(3.2, 13.4)
          ..cubicTo(6.8, 13.4, 7.6, 6.6, 10.0, 6.6)
          ..cubicTo(12.4, 6.6, 13.2, 13.4, 16.8, 13.4);
        canvas.drawPath(cf, stroke);

      case PolyIconKind.normalize:
        canvas.drawLine(const Offset(3.4, 10.0), const Offset(16.6, 10.0), stroke);
        canvas.drawLine(const Offset(6.4, 6.8), const Offset(13.6, 6.8), stroke);
        canvas.drawLine(const Offset(6.4, 13.2), const Offset(13.6, 13.2), stroke);

      case PolyIconKind.moon:
        final mp = Path()
          ..moveTo(14.8, 12.6)
          ..arcToPoint(const Offset(7.4, 5.2), radius: const Radius.circular(5.6), clockwise: false)
          ..arcToPoint(const Offset(14.8, 12.6), radius: const Radius.circular(5.8), largeArc: true);
        canvas.drawPath(mp, stroke);

      case PolyIconKind.cache:
        canvas.drawArc(
          const Rect.fromLTWH(4.2, 4.2, 11.6, 11.6),
          -0.6,
          4.8,
          false,
          stroke,
        );
        final arr = Path()
          ..moveTo(4.2, 4.4)
          ..lineTo(4.2, 7.6)
          ..lineTo(7.4, 7.6);
        canvas.drawPath(arr, stroke);

      case PolyIconKind.download:
        canvas.drawLine(const Offset(10.0, 3.6), const Offset(10.0, 12.8), stroke);
        final da = Path()
          ..moveTo(6.4, 9.6)
          ..lineTo(10.0, 13.2)
          ..lineTo(13.6, 9.6);
        canvas.drawPath(da, stroke);
        canvas.drawLine(const Offset(4.0, 16.0), const Offset(16.0, 16.0), stroke);

      case PolyIconKind.importIcon:
        final ip = Path()
          ..moveTo(3.8, 14.2)
          ..lineTo(7.8, 10.2)
          ..lineTo(10.8, 13.2)
          ..lineTo(16.2, 6.8);
        canvas.drawPath(ip, stroke);

      case PolyIconKind.eyeOff:
        final ep = Path()
          ..moveTo(3.0, 10.0)
          ..quadraticBezierTo(10.0, 4.8, 17.0, 10.0)
          ..quadraticBezierTo(10.0, 15.2, 3.0, 10.0);
        canvas.drawPath(ep, stroke);
        canvas.drawLine(const Offset(4.2, 4.2), const Offset(15.8, 15.8), stroke);

      case PolyIconKind.tune:
        canvas.drawLine(const Offset(3.5, 6.8), const Offset(16.5, 6.8), stroke);
        canvas.drawLine(const Offset(3.5, 13.2), const Offset(16.5, 13.2), stroke);
        final fillBg = Paint()..color = color..style = PaintingStyle.fill;
        canvas.drawCircle(const Offset(7.4, 6.8), 1.8, fillBg);
        canvas.drawCircle(const Offset(12.6, 13.2), 1.8, fillBg);

      case PolyIconKind.flame:
        final fp = Path()
          ..moveTo(10.0, 3.2)
          ..cubicTo(13.5, 6.2, 15.2, 9.2, 15.2, 12.0)
          ..cubicTo(15.2, 14.9, 12.9, 16.8, 10.0, 16.8)
          ..cubicTo(7.1, 16.8, 4.8, 14.9, 4.8, 12.0)
          ..cubicTo(4.8, 9.8, 6.2, 7.6, 7.4, 6.4)
          ..cubicTo(7.4, 8.2, 8.5, 8.8, 9.0, 8.6)
          ..cubicTo(8.8, 6.4, 9.2, 4.6, 10.0, 3.2)
          ..close();
        if (active) canvas.drawPath(fp, fill);
        canvas.drawPath(fp, stroke);

      case PolyIconKind.chevronDown:
        final cd = Path()
          ..moveTo(5.4, 7.8)
          ..lineTo(10.0, 12.4)
          ..lineTo(14.6, 7.8);
        canvas.drawPath(cd, stroke);

      case PolyIconKind.chevronRight:
        final cr = Path()
          ..moveTo(7.8, 5.4)
          ..lineTo(12.4, 10.0)
          ..lineTo(7.8, 14.6);
        canvas.drawPath(cr, stroke);

      case PolyIconKind.check:
        final ch = Path()
          ..moveTo(4.8, 10.4)
          ..lineTo(8.4, 14.0)
          ..lineTo(15.4, 6.4);
        canvas.drawPath(ch, stroke);
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _PolyMinimalIconPainter oldDelegate) =>
      oldDelegate.kind != kind ||
      oldDelegate.color != color ||
      oldDelegate.active != active ||
      oldDelegate.strokeWidth != strokeWidth;
}
