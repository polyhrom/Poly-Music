// Shared custom colour spectrum picker & interactive image/screen pipette («Пипетка»)
// used across Accent colour, Background gradient, and «Любимое» tile customization.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'i18n.dart';

/// Wraps the root app tree in `main.dart` so the pipette can sample live screen pixels.
final GlobalKey appScreenBoundaryKey = GlobalKey();
final ValueNotifier<bool> screenPipetteArmed = ValueNotifier<bool>(false);

final RegExp _hexRe = RegExp(r'^#[0-9a-fA-F]{6}$');

bool isHexColorString(String? s) => s != null && _hexRe.hasMatch(s);

Color? parseHexColor(String? s) {
  if (!isHexColorString(s)) return null;
  return Color(0xFF000000 | int.parse(s!.substring(1), radix: 16));
}

String colorToHex(Color c) =>
    '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

Color contrastingOnColor(Color bg) =>
    bg.computeLuminance() > 0.42 ? const Color(0xFF141318) : Colors.white;

const List<Color> _rainbowSweep = [
  Color(0xFFFF5C9A),
  Color(0xFFFF8A3D),
  Color(0xFFF5C542),
  Color(0xFF3FBF7F),
  Color(0xFF38BDF8),
  Color(0xFF8B6CFF),
  Color(0xFFD946EF),
  Color(0xFFFF5C9A),
];

/// Captures [appScreenBoundaryKey] as a decoded [ui.Image] + raw RGBA bytes.
Future<_SampleImage?> _captureScreenSample() async {
  screenPipetteArmed.value = true;
  try {
    WidgetsBinding.instance.scheduleFrame();
    await WidgetsBinding.instance.endOfFrame;
    WidgetsBinding.instance.scheduleFrame();
    await WidgetsBinding.instance.endOfFrame;
    final ctx = appScreenBoundaryKey.currentContext;
    if (ctx == null || !ctx.mounted) return null;
    final ro = ctx.findRenderObject();
    if (ro is! RenderRepaintBoundary) return null;
    final img = await ro.toImage(pixelRatio: 0.75);
    try {
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) {
        img.dispose();
        return null;
      }
      return _SampleImage(img, bd.buffer.asUint8List());
    } catch (_) {
      img.dispose();
      return null;
    }
  } catch (_) {
    return null;
  } finally {
    screenPipetteArmed.value = false;
  }
}

Future<_SampleImage?> _decodeBytesSample(Uint8List bytes) async {
  ui.Codec? codec;
  ui.Image? img;
  try {
    codec = await ui.instantiateImageCodec(
      bytes,
      targetWidth: 1080,
    );
    final frame = await codec.getNextFrame();
    img = frame.image;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (bd == null) {
      img.dispose();
      return null;
    }
    final sample = _SampleImage(img, bd.buffer.asUint8List());
    img = null;
    return sample;
  } catch (_) {
    img?.dispose();
    return null;
  } finally {
    codec?.dispose();
  }
}

class _SampleImage {
  _SampleImage(this.image, this.rgba);
  final ui.Image image;
  final Uint8List rgba;
  bool _disposed = false;

  int get width => image.width;
  int get height => image.height;

  void disposeDeferred() {
    if (_disposed) return;
    _disposed = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => image.dispose());
  }

  void disposeNow() {
    if (_disposed) return;
    _disposed = true;
    image.dispose();
  }

  Color sampleNormalized(Offset norm) {
    if (width <= 0 || height <= 0 || rgba.length < 4) {
      return const Color(0xFF8B6CFF);
    }
    final x = (norm.dx.clamp(0.0, 1.0) * (width - 1)).round();
    final y = (norm.dy.clamp(0.0, 1.0) * (height - 1)).round();
    final idx = (y * width + x) * 4;
    if (idx < 0 || idx + 3 >= rgba.length) return const Color(0xFF8B6CFF);
    return Color.fromARGB(255, rgba[idx], rgba[idx + 1], rgba[idx + 2]);
  }
}

/// Opens the interactive Pipette («Пипетка») over the current app screen (with an option
/// to load any photo from the gallery) and returns the sampled [Color].
Future<Color?> openScreenOrImagePipette(
  BuildContext context, {
  Color initial = const Color(0xFF8B6CFF),
}) async {
  final captured = await _captureScreenSample();
  if (!context.mounted) {
    captured?.disposeNow();
    return null;
  }
  if (captured == null) {
    return showCustomColorDialog(context, initial: initial);
  }
  return Navigator.of(context, rootNavigator: true).push<Color>(
    PageRouteBuilder<Color>(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (ctx, anim, _) => FadeTransition(
        opacity: anim,
        child: _PipetteScreen(initialSample: captured, initialColor: initial),
      ),
    ),
  );
}

class _PipetteScreen extends StatefulWidget {
  const _PipetteScreen({
    required this.initialSample,
    required this.initialColor,
  });
  final _SampleImage initialSample;
  final Color initialColor;

  @override
  State<_PipetteScreen> createState() => _PipetteScreenState();
}

class _PipetteScreenState extends State<_PipetteScreen> {
  late _SampleImage _sample = widget.initialSample;
  Offset _norm = const Offset(0.5, 0.38);
  late Color _picked = _sample.sampleNormalized(_norm);

  @override
  void dispose() {
    _sample.disposeDeferred();
    super.dispose();
  }

  void _updateFromLocal(Offset local, Rect imgRect) {
    if (imgRect.width <= 0 || imgRect.height <= 0) return;
    final nx = ((local.dx - imgRect.left) / imgRect.width).clamp(0.0, 1.0);
    final ny = ((local.dy - imgRect.top) / imgRect.height).clamp(0.0, 1.0);
    final nextNorm = Offset(nx, ny);
    final nextColor = _sample.sampleNormalized(nextNorm);
    setState(() {
      _norm = nextNorm;
      _picked = nextColor;
    });
  }

  Future<void> _pickGalleryPhoto() async {
    try {
      final files = await FilePicker.pickFiles(type: FileType.image);
      if (files.isEmpty) return;
      final bytes = await files.first.readAsBytes();
      final decoded = await _decodeBytesSample(bytes);
      if (decoded == null) return;
      if (!mounted) {
        decoded.disposeNow();
        return;
      }
      HapticFeedback.selectionClick();
      final prev = _sample;
      setState(() {
        _sample = decoded;
        _norm = const Offset(0.5, 0.5);
        _picked = _sample.sampleNormalized(_norm);
      });
      prev.disposeDeferred();
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final hex = colorToHex(_picked).toUpperCase();
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xFF0E0D12),
        appBar: AppBar(
          backgroundColor: const Color(0xFF0E0D12),
          foregroundColor: Colors.white,
          iconTheme: const IconThemeData(color: Colors.white),
          titleTextStyle: const TextStyle(
            color: Colors.white,
            fontSize: 20,
            fontWeight: FontWeight.w700,
          ),
          leading: IconButton(
            tooltip: tr('Отмена'),
            icon: const Icon(Icons.close_rounded, color: Colors.white),
            onPressed: () => Navigator.of(context).pop(),
          ),
          title: Text(tr('Пипетка')),
          actions: [
            TextButton.icon(
              style: TextButton.styleFrom(foregroundColor: Colors.white),
              onPressed: _pickGalleryPhoto,
              icon: const Icon(Icons.photo_library_outlined, size: 19),
              label: Text(tr('Из галереи')),
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                tr('Наведи прицел на нужный оттенок на экране или выбери фото из галереи'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Colors.white.withValues(alpha: 0.72),
                ),
              ),
            ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final boxSize = Size(constraints.maxWidth, constraints.maxHeight);
                  final imgSize = Size(
                    _sample.width.toDouble(),
                    _sample.height.toDouble(),
                  );
                  final fitted = applyBoxFit(BoxFit.contain, imgSize, boxSize);
                  final dst = Alignment.center.inscribe(
                    fitted.destination,
                    Offset.zero & boxSize,
                  );
                  final target = Offset(
                    dst.left + _norm.dx * dst.width,
                    dst.top + _norm.dy * dst.height,
                  );
                  const loupeRadius = 42.0;
                  final loupeAbove = target.dy > loupeRadius * 2.5 + 12;
                  final minLoupeX = math.min(loupeRadius + 6, boxSize.width * 0.5);
                  final maxLoupeX = math.max(minLoupeX, boxSize.width - loupeRadius - 6);
                  final loupeCenter = Offset(
                    target.dx.clamp(minLoupeX, maxLoupeX),
                    loupeAbove
                        ? target.dy - loupeRadius - 22
                        : target.dy + loupeRadius + 22,
                  );
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanDown: (d) {
                      HapticFeedback.selectionClick();
                      _updateFromLocal(d.localPosition, dst);
                    },
                    onPanUpdate: (d) => _updateFromLocal(d.localPosition, dst),
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fromRect(
                          rect: dst,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(20),
                            child: RawImage(
                              image: _sample.image,
                              fit: BoxFit.fill,
                              filterQuality: FilterQuality.medium,
                            ),
                          ),
                        ),
                        Positioned(
                          left: target.dx - 13,
                          top: target.dy - 13,
                          child: IgnorePointer(
                            child: Container(
                              width: 26,
                              height: 26,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: Colors.white, width: 2.2),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black54, blurRadius: 6),
                                ],
                              ),
                              alignment: Alignment.center,
                              child: Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: _picked,
                                  shape: BoxShape.circle,
                                  border: Border.all(color: Colors.black87, width: 1),
                                ),
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          left: loupeCenter.dx - loupeRadius,
                          top: loupeCenter.dy - loupeRadius,
                          child: IgnorePointer(
                            child: CustomPaint(
                              size: const Size.square(loupeRadius * 2),
                              painter: _PipetteLoupePainter(
                                image: _sample.image,
                                norm: _norm,
                                sampledColor: _picked,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: _picked,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white24, width: 1.5),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.colorize_rounded,
                      size: 20,
                      color: contrastingOnColor(_picked),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      hex,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.6,
                        color: Colors.white,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: const Color(0xFF0E0D12),
                    ),
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      Navigator.of(context).pop(_picked);
                    },
                    icon: const Icon(Icons.check_rounded),
                    label: Text(tr('Выбрать')),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

class _PipetteLoupePainter extends CustomPainter {
  _PipetteLoupePainter({
    required this.image,
    required this.norm,
    required this.sampledColor,
  });

  final ui.Image image;
  final Offset norm;
  final Color sampledColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final clipPath = Path()
      ..addOval(Rect.fromCircle(center: center, radius: radius - 3));

    canvas.save();
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.45)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.clipPath(clipPath);
    canvas.drawColor(const Color(0xFF141318), BlendMode.src);

    final sx = norm.dx * image.width;
    final sy = norm.dy * image.height;
    const zoomRadiusPx = 14.0;
    final src = Rect.fromCenter(
      center: Offset(sx, sy),
      width: zoomRadiusPx * 2,
      height: zoomRadiusPx * 2,
    );
    final dst = Rect.fromCircle(center: center, radius: radius - 3);
    canvas.drawImageRect(
      image,
      src,
      dst,
      Paint()..filterQuality = FilterQuality.none,
    );

    final crossPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.85)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;
    canvas.drawRect(
      Rect.fromCenter(center: center, width: 8, height: 8),
      crossPaint,
    );
    canvas.restore();

    canvas.drawCircle(
      center,
      radius - 2.5,
      Paint()
        ..color = sampledColor
        ..strokeWidth = 5
        ..style = PaintingStyle.stroke,
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = Colors.white
        ..strokeWidth = 1.6
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _PipetteLoupePainter old) =>
      old.image != image || old.norm != norm || old.sampledColor != sampledColor;
}

/// Opens a full HSV spectrum + HEX custom colour dialog (with a shortcut to [openScreenOrImagePipette]).
Future<Color?> showCustomColorDialog(
  BuildContext context, {
  required Color initial,
}) {
  return showModalBottomSheet<Color>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 460),
    builder: (ctx) => _CustomColorSheet(initial: initial),
  );
}

class _CustomColorSheet extends StatefulWidget {
  const _CustomColorSheet({required this.initial});
  final Color initial;

  @override
  State<_CustomColorSheet> createState() => _CustomColorSheetState();
}

class _CustomColorSheetState extends State<_CustomColorSheet> {
  late HSVColor _hsv = HSVColor.fromColor(widget.initial);
  late final TextEditingController _hexCtrl = TextEditingController(
    text: colorToHex(widget.initial).toUpperCase(),
  );

  @override
  void dispose() {
    _hexCtrl.dispose();
    super.dispose();
  }

  void _setHsv(HSVColor next) {
    final hex = colorToHex(next.toColor()).toUpperCase();
    setState(() => _hsv = next);
    if (_hexCtrl.text.toUpperCase() != hex) {
      _hexCtrl.value = TextEditingValue(
        text: hex,
        selection: TextSelection.collapsed(offset: hex.length),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final cur = _hsv.toColor();
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr('Свой цвет'),
                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: () async {
                    final sampled = await openScreenOrImagePipette(
                      context,
                      initial: cur,
                    );
                    if (sampled != null && mounted) {
                      _setHsv(HSVColor.fromColor(sampled));
                    }
                  },
                  icon: const Icon(Icons.colorize_rounded, size: 18),
                  label: Text(tr('Пипетка')),
                ),
              ],
            ),
            const SizedBox(height: 14),
            SizedBox(
              height: 176,
              child: LayoutBuilder(
                builder: (context, c) {
                  final w = math.max(1.0, c.maxWidth);
                  final h = math.max(1.0, c.maxHeight);
                  void pickAt(Offset p) {
                    final s = (p.dx / w).clamp(0.0, 1.0);
                    final v = (1.0 - p.dy / h).clamp(0.0, 1.0);
                    _setHsv(_hsv.withSaturation(s).withValue(v));
                  }

                  final thumbX = _hsv.saturation * w;
                  final thumbY = (1.0 - _hsv.value) * h;
                  return GestureDetector(
                    onPanDown: (d) => pickAt(d.localPosition),
                    onPanUpdate: (d) => pickAt(d.localPosition),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(20),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                            ),
                          ),
                          const DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: [Colors.white, Color(0x00FFFFFF)],
                              ),
                            ),
                          ),
                          const DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [Color(0x00000000), Colors.black],
                              ),
                            ),
                          ),
                          Positioned(
                            left: (thumbX - 12).clamp(0.0, math.max(0.0, w - 24)),
                            top: (thumbY - 12).clamp(0.0, math.max(0.0, h - 24)),
                            child: IgnorePointer(
                              child: Container(
                                width: 24,
                                height: 24,
                                decoration: BoxDecoration(
                                  color: cur,
                                  shape: BoxShape.circle,
                                  border: Border.all(color: Colors.white, width: 2.5),
                                  boxShadow: const [
                                    BoxShadow(color: Colors.black54, blurRadius: 6),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              height: 28,
              child: LayoutBuilder(
                builder: (context, c) {
                  final w = math.max(1.0, c.maxWidth);
                  void setHueAt(Offset p) {
                    final hue = ((p.dx / w).clamp(0.0, 1.0)) * 360.0;
                    _setHsv(_hsv.withHue(hue >= 360 ? 359.9 : hue));
                  }

                  final hx = (_hsv.hue / 360.0).clamp(0.0, 1.0) * w;
                  return GestureDetector(
                    onPanDown: (d) => setHueAt(d.localPosition),
                    onPanUpdate: (d) => setHueAt(d.localPosition),
                    child: Stack(
                      alignment: Alignment.centerLeft,
                      children: [
                        Container(
                          height: 14,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            gradient: const LinearGradient(
                              colors: [
                                Color(0xFFFF0000),
                                Color(0xFFFFFF00),
                                Color(0xFF00FF00),
                                Color(0xFF00FFFF),
                                Color(0xFF0000FF),
                                Color(0xFFFF00FF),
                                Color(0xFFFF0000),
                              ],
                            ),
                          ),
                        ),
                        Positioned(
                          left: (hx - 12).clamp(0.0, math.max(0.0, w - 24)),
                          child: IgnorePointer(
                            child: Container(
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                color: HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                                shape: BoxShape.circle,
                                border: Border.all(color: Colors.white, width: 2.5),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black45, blurRadius: 4),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: cur,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _hexCtrl,
                    maxLength: 7,
                    textCapitalization: TextCapitalization.characters,
                    decoration: InputDecoration(
                      counterText: '',
                      labelText: 'HEX',
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onChanged: (v) {
                      final normalized = v.startsWith('#') ? v : '#$v';
                      final parsed = parseHexColor(normalized);
                      if (parsed != null) {
                        setState(() => _hsv = HSVColor.fromColor(parsed));
                      }
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(tr('Отмена')),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    Navigator.of(context).pop(cur);
                  },
                  child: Text(tr('Выбрать')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Shared pair of circular tools: Pipette («Пипетка») + Rainbow Custom Spectrum («Свой цвет»).
List<Widget> buildColorToolButtons({
  required BuildContext context,
  required Color currentColor,
  required bool isCustomSelected,
  required ValueChanged<Color> onColorPicked,
  double size = 38,
}) {
  final cs = Theme.of(context).colorScheme;
  return [
    Tooltip(
      message: tr('Пипетка'),
      child: Material(
        color: cs.surfaceContainerHighest,
        shape: CircleBorder(
          side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () async {
            HapticFeedback.selectionClick();
            final c = await openScreenOrImagePipette(
              context,
              initial: currentColor,
            );
            if (c != null && context.mounted) onColorPicked(c);
          },
          child: SizedBox.square(
            dimension: size,
            child: Icon(
              Icons.colorize_rounded,
              size: size * 0.48,
              color: cs.onSurface,
            ),
          ),
        ),
      ),
    ),
    Tooltip(
      message: tr('Свой цвет'),
      child: GestureDetector(
        onTap: () async {
          HapticFeedback.selectionClick();
          final c = await showCustomColorDialog(
            context,
            initial: currentColor,
          );
          if (c != null && context.mounted) onColorPicked(c);
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          width: size,
          height: size,
          padding: EdgeInsets.all(isCustomSelected ? 3 : 0),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: isCustomSelected
                ? Border.all(color: cs.onSurface, width: 2.2)
                : null,
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: isCustomSelected ? currentColor : null,
              gradient: isCustomSelected
                  ? null
                  : const SweepGradient(colors: _rainbowSweep),
              border: isCustomSelected
                  ? null
                  : Border.all(color: Colors.white24, width: 1),
            ),
            child: Center(
              child: Icon(
                isCustomSelected ? Icons.check_rounded : Icons.palette_rounded,
                size: size * 0.44,
                color: isCustomSelected
                    ? contrastingOnColor(currentColor)
                    : Colors.white,
              ),
            ),
          ),
        ),
      ),
    ),
  ];
}
