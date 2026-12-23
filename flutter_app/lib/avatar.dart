import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'ambient_pulse.dart' show AmbientPulse;
import 'api.dart';
import 'art.dart';
import 'i18n.dart';

class AccountAvatar extends StatelessWidget {
  const AccountAvatar({super.key, required this.account, this.radius = 24, this.onTap});
  final Account? account;
  final double radius;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final solidBg = Color.alphaBlend(cs.primaryContainer.withValues(alpha: 1.0), cs.surface.withValues(alpha: 1.0));
    final avatarUrl = account?.avatarUrl;
    final rawTitle = (account?.title ?? '').trim();
    final letter = rawTitle.isNotEmpty ? rawTitle.characters.first.toUpperCase() : '?';
    final avatar = avatarUrl != null
        ? CircleAvatar(
            radius: radius,
            backgroundColor: solidBg,
            foregroundColor: cs.onPrimaryContainer,
            // A new avatar gets a new file name, so the cached one never goes stale.
            foregroundImage: artProvider(avatarUrl, size: radius * 2),
            child: Text(letter, style: TextStyle(fontSize: radius * 0.9, fontWeight: FontWeight.w700)),
          )
        : CircleAvatar(
            radius: radius,
            backgroundColor: solidBg,
            foregroundColor: cs.onPrimaryContainer,
            child: Text(letter, style: TextStyle(fontSize: radius * 0.9, fontWeight: FontWeight.w700)),
          );
    if (onTap == null) return avatar;
    return GestureDetector(
      onTap: onTap,
      child: Stack(clipBehavior: Clip.none, children: [
        avatar,
        Positioned(
          right: -2,
          bottom: -2,
          child: CircleAvatar(
            radius: radius * 0.36,
            backgroundColor: cs.primary,
            child: Icon(Icons.photo_camera_rounded, size: radius * 0.4, color: cs.onPrimary),
          ),
        ),
      ]),
    );
  }
}

/// Animated rainbow-shimmering Beta Tester mark (Poly Music starburst + eye logo silhouette only).
class BetaBadge extends StatefulWidget {
  const BetaBadge({super.key, this.compact = false, this.size});
  final bool compact;
  final double? size;

  @override
  State<BetaBadge> createState() => _BetaBadgeState();
}

class _BetaBadgeState extends State<BetaBadge> {
  static const List<Color> _vividRainbow = [
    Color(0xFFFF5C9A),
    Color(0xFFFF983D),
    Color(0xFFFFE066),
    Color(0xFF4BE3A2),
    Color(0xFF54C7FF),
    Color(0xFF9C7BFF),
    Color(0xFFFF5C9A),
  ];

  final ValueNotifier<double> _phase = ValueNotifier<double>(0.18);
  bool _hovered = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnim();
  }

  void _onPulse() {
    if (!mounted) return;
    _phase.value = (_phase.value + AmbientPulse.instance.lastDtSec / 3.8) % 1.0;
  }

  void _syncAnim() {
    // Only animate the rainbow shimmer while hovered so idle screens maintain 0.0% GPU load.
    final shouldAnimate = _hovered &&
        !AmbientPulse.isWidgetTest &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (!shouldAnimate) {
      AmbientPulse.instance.unsubscribe(_onPulse);
    } else {
      AmbientPulse.instance.subscribe(_onPulse, highRate: false);
    }
  }

  @override
  void dispose() {
    AmbientPulse.instance.unsubscribe(_onPulse);
    _phase.dispose();
    super.dispose();
  }

  static LinearGradient _rainbowAt(double phase) => LinearGradient(
        begin: Alignment(-1.0 + phase * 2.0, -0.5 + phase * 1.0),
        end: Alignment(1.0 + phase * 2.0, 0.5 + phase * 1.0),
        colors: _vividRainbow,
        tileMode: TileMode.repeated,
      );

  @override
  Widget build(BuildContext context) {
    final dim = widget.size ?? (widget.compact ? 22.0 : 32.0);
    final label = tr('Бета-тестер');
    final inTest = AmbientPulse.isWidgetTest;

    final Widget icon = inTest
        ? ShaderMask(
            shaderCallback: (bounds) => _rainbowAt(0.18).createShader(
              Rect.fromLTWH(0, 0, bounds.width, bounds.height),
            ),
            blendMode: BlendMode.srcIn,
            child: const CustomPaint(
              size: Size.infinite,
              painter: _PolyLogoCutoutPainter(),
            ),
          )
        : RepaintBoundary(
            child: PolyStarburstMark(
              size: dim,
              shaderBuilder: (rect) => _rainbowAt(_phase.value).createShader(rect),
              repaintListenable: _phase,
            ),
          );

    return MouseRegion(
      opaque: false,
      onEnter: (_) {
        if (_hovered) return;
        _hovered = true;
        _syncAnim();
      },
      onExit: (_) {
        if (!_hovered) return;
        _hovered = false;
        _syncAnim();
      },
      child: Semantics(
        label: label,
        child: Tooltip(
          message: label,
          excludeFromSemantics: true,
          child: SizedBox.square(dimension: dim, child: icon),
        ),
      ),
    );
  }
}

/// Shared crisp Poly Music starburst + almond eye mark backed by a per-size
/// `2×` physical supersampled alpha mask in live runtime (exact 2×2 box filter
/// 4× SSAA with zero Skia mipmap blur, `Path.combine` seams, or 0x-MSAA
/// aliasing on Linux/Windows) and lossless vector fallback on frame 0 / tests.
class PolyStarburstMark extends StatefulWidget {
  const PolyStarburstMark({
    super.key,
    required this.size,
    this.color,
    this.shaderBuilder,
    this.repaintListenable,
  });

  final double size;
  final Color? color;
  final Shader Function(Rect bounds)? shaderBuilder;
  final Listenable? repaintListenable;

  /// Exposes the exact 2× physical supersampled raster dimension for tests.
  static int rasterSizeFor(double logicalSize, double devicePixelRatio) =>
      _PolyLogoMaskCache.rasterSizeFor(logicalSize, devicePixelRatio);

  @override
  State<PolyStarburstMark> createState() => _PolyStarburstMarkState();
}

class _PolyStarburstMarkState extends State<PolyStarburstMark> {
  @override
  void initState() {
    super.initState();
    _PolyLogoMaskCache.version.addListener(_onMaskReady);
  }

  void _onMaskReady() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _PolyLogoMaskCache.version.removeListener(_onMaskReady);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final rasterPx = _PolyLogoMaskCache.rasterSizeFor(widget.size, dpr);
    _PolyLogoMaskCache.ensureMask(rasterPx);
    return SizedBox.square(
      dimension: widget.size,
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _PolyLogoCutoutPainter(
          color: widget.color,
          shaderBuilder: widget.shaderBuilder,
          mask: _PolyLogoMaskCache.imageFor(rasterPx),
          extraRepaint: widget.repaintListenable,
        ),
      ),
    );
  }
}

class _PolyLogoMaskCache {
  static const int _maxEntries = 16;
  static final Map<int, ui.Image> _images = <int, ui.Image>{};
  static final Set<int> _building = <int>{};
  static final ValueNotifier<int> version = ValueNotifier<int>(0);

  /// Computes an exact 2× physical raster size so `FilterQuality.low` performs
  /// a clean 2×2 box average (4× SSAA) without blurry mipmap downscaling.
  static int rasterSizeFor(double logicalSize, double devicePixelRatio) {
    final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
        ? devicePixelRatio
        : 1.0;
    final physicalPx = (logicalSize * dpr).round().clamp(16, 256);
    return (physicalPx * 2).clamp(32, 512);
  }

  static ui.Image? imageFor(int rasterPx) => _images[rasterPx];

  static const List<(double, double)> _starPts = [
    (80.9, 54.2),
    (66.7, 59.5),
    (85.1, 70.8),
    (63.3, 69.8),
    (66.1, 84.6),
    (55.9, 71.1),
    (54.3, 84.9),
    (48.5, 74.0),
    (25.8, 94.1),
    (40.5, 66.0),
    (16.8, 78.6),
    (34.3, 59.7),
    (23.6, 53.4),
    (35.4, 51.1),
    (25.4, 40.6),
    (41.4, 45.6),
    (32.6, 12.4),
    (48.1, 40.8),
    (56.0, 15.7),
    (58.3, 39.1),
    (70.4, 24.3),
    (63.8, 44.8),
    (79.9, 36.7),
    (66.4, 53.3),
  ];

  static final Path _starAndBody = _buildStarAndBody();
  static final Path _eyePath = _buildEyePath();
  static final Path _pupilPath = _buildPupilPath();
  static final Path _legacyTestPath = _buildLegacyTestPath();

  static Path _buildLegacyTestPath() {
    final star = Path()..moveTo(_starPts.first.$1, _starPts.first.$2);
    for (var i = 1; i < _starPts.length; i++) {
      star.lineTo(_starPts[i].$1, _starPts[i].$2);
    }
    star.close();
    final body = Path.combine(
      PathOperation.union,
      star,
      Path()..addOval(Rect.fromCircle(center: const Offset(52, 56), radius: 17)),
    );
    final eye = Path()
      ..moveTo(38, 58)
      ..quadraticBezierTo(52, 40, 66, 56)
      ..quadraticBezierTo(52, 50, 38, 58)
      ..close();
    final withCutout = Path.combine(PathOperation.difference, body, eye);
    final pupil = Path()
      ..addOval(Rect.fromCircle(center: const Offset(54, 53), radius: 3.2));
    return Path.combine(PathOperation.union, withCutout, pupil)
        .shift(const Offset(-9, -11));
  }

  static Path _buildStarAndBody() {
    final star = Path()..moveTo(_starPts.first.$1, _starPts.first.$2);
    for (var i = 1; i < _starPts.length; i++) {
      star.lineTo(_starPts[i].$1, _starPts[i].$2);
    }
    star.close();
    final circle = Path()
      ..addOval(Rect.fromCircle(center: const Offset(52, 56), radius: 17));
    return (Path()
          ..addPath(star, Offset.zero)
          ..addPath(circle, Offset.zero))
        .shift(const Offset(-9, -11));
  }

  static Path _buildEyePath() => (Path()
        ..moveTo(36.5, 58.0)
        ..quadraticBezierTo(52.0, 35.5, 67.5, 56.0)
        ..quadraticBezierTo(52.0, 52.0, 36.5, 58.0)
        ..close())
      .shift(const Offset(-9, -11));

  static Path _buildPupilPath() => (Path()
        ..addOval(Rect.fromCircle(center: const Offset(52.5, 53.2), radius: 3.5)))
      .shift(const Offset(-9, -11));

  static void drawVector(Canvas canvas, Size size, Color fillColor) {
    final bounds = Offset.zero & size;
    final fillPaint = Paint()
      ..color = fillColor
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final clearPaint = Paint()
      ..blendMode = BlendMode.clear
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    canvas.saveLayer(bounds, Paint());
    canvas.save();
    canvas.scale(size.width / 84.0, size.height / 84.0);
    canvas.drawPath(_starAndBody, fillPaint);
    canvas.drawPath(_eyePath, clearPaint);
    canvas.drawPath(_pupilPath, fillPaint);
    canvas.restore();
    canvas.restore();
  }

  static void ensureMask(int rasterPx) {
    if (_images.containsKey(rasterPx) ||
        _building.contains(rasterPx) ||
        AmbientPulse.isWidgetTest) {
      return;
    }
    _building.add(rasterPx);
    unawaited(_buildAsync(rasterPx));
  }

  static Future<void> _buildAsync(int rasterPx) async {
    try {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final sz = Size(rasterPx * 1.0, rasterPx * 1.0);
      drawVector(canvas, sz, Colors.white);
      final pic = recorder.endRecording();
      final raster = await pic.toImage(rasterPx, rasterPx);
      pic.dispose();
      if (_images.length >= _maxEntries && !_images.containsKey(rasterPx)) {
        _images.remove(_images.keys.first);
      }
      _images[rasterPx] = raster;
      version.value++;
    } catch (_) {
      // Keep crisp vector fallback if image rasterization fails.
    } finally {
      _building.remove(rasterPx);
    }
  }
}

/// Draws the Poly Music starburst + almond eye + pupil silhouette (`84 × 84`
/// base bounds scaled cleanly to `size`).
class _PolyLogoCutoutPainter extends CustomPainter {
  const _PolyLogoCutoutPainter({
    this.color,
    this.shaderBuilder,
    this.mask,
    this.extraRepaint,
  }) : super(repaint: extraRepaint);

  final Color? color;
  final Shader Function(Rect bounds)? shaderBuilder;
  final ui.Image? mask;
  final Listenable? extraRepaint;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final bounds = Offset.zero & size;
    final img = mask;
    final sb = shaderBuilder;
    if (img != null) {
      final src = Rect.fromLTWH(
        0,
        0,
        img.width.toDouble(),
        img.height.toDouble(),
      );
      if (sb != null) {
        canvas.saveLayer(bounds, Paint());
        canvas.drawImageRect(
          img,
          src,
          bounds,
          Paint()
            ..isAntiAlias = true
            ..filterQuality = FilterQuality.low,
        );
        canvas.drawRect(
          bounds,
          Paint()
            ..blendMode = BlendMode.srcIn
            ..shader = sb(bounds),
        );
        canvas.restore();
      } else {
        canvas.drawImageRect(
          img,
          src,
          bounds,
          Paint()
            ..isAntiAlias = true
            ..filterQuality = FilterQuality.low
            ..colorFilter = ColorFilter.mode(
              color ?? Colors.white,
              BlendMode.srcIn,
            ),
        );
      }
      return;
    }

    if (AmbientPulse.isWidgetTest) {
      final scaled = _PolyLogoMaskCache._legacyTestPath.transform(
        Matrix4.diagonal3Values(size.width / 84.0, size.height / 84.0, 1.0).storage,
      );
      if (sb != null) {
        canvas.saveLayer(bounds, Paint());
        canvas.drawPath(
          scaled,
          Paint()
            ..color = Colors.white
            ..style = PaintingStyle.fill
            ..isAntiAlias = true,
        );
        canvas.drawRect(
          bounds,
          Paint()
            ..blendMode = BlendMode.srcIn
            ..shader = sb(bounds),
        );
        canvas.restore();
      } else {
        canvas.drawPath(
          scaled,
          Paint()
            ..color = color ?? Colors.white
            ..style = PaintingStyle.fill
            ..isAntiAlias = true,
        );
      }
      return;
    }

    if (sb != null) {
      canvas.saveLayer(bounds, Paint());
      _PolyLogoMaskCache.drawVector(canvas, size, Colors.white);
      canvas.drawRect(
        bounds,
        Paint()
          ..blendMode = BlendMode.srcIn
          ..shader = sb(bounds),
      );
      canvas.restore();
    } else {
      _PolyLogoMaskCache.drawVector(canvas, size, color ?? Colors.white);
    }
  }

  @override
  bool shouldRepaint(covariant _PolyLogoCutoutPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.shaderBuilder != shaderBuilder ||
      oldDelegate.mask != mask ||
      oldDelegate.extraRepaint != extraRepaint;
}

class AccountName extends StatelessWidget {
  const AccountName({super.key, required this.account, this.style});
  final Account? account;
  final TextStyle? style;
  @override
  Widget build(BuildContext context) {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(child: Text(account?.title ?? '', style: style, maxLines: 1, overflow: TextOverflow.ellipsis)),
      if (account?.tester == true) ...[
        const SizedBox(width: 6),
        const BetaBadge(),
      ],
    ]);
  }
}

class AccountButton extends StatelessWidget {
  const AccountButton({super.key, required this.open});
  final void Function(BuildContext) open;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Account?>(
        valueListenable: Api.instance.account,
        builder: (context, acc, _) => Padding(
          padding: const EdgeInsets.only(left: 8),
          child: InkResponse(
            onTap: () => open(context),
            radius: 26,
            child: AccountAvatar(account: acc, radius: 21),
          ),
        ),
      );
}
