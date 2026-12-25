import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;

import '../i18n.dart';

Future<Directory> _cropCacheDir() async {
  Directory base;
  try {
    base = await getTemporaryDirectory();
  } catch (_) {
    base = Directory.systemTemp;
  }
  final dir = Directory('${base.path}${Platform.pathSeparator}poly_crop');
  if (!await dir.exists()) {
    await dir.create(recursive: true);
  }
  if (Platform.isLinux || Platform.isMacOS) {
    try {
      await Process.run('chmod', ['0700', dir.path]);
    } catch (_) {}
  }
  return dir;
}

/// Deletes a temporary cropped PNG created by [showDesktopCropDialog].
Future<void> cleanupTempCropFile(String? path) async {
  if (path == null || path.isEmpty) return;
  try {
    final f = File(path);
    final name = f.uri.pathSegments.isEmpty ? '' : f.uri.pathSegments.last;
    if (!name.startsWith('poly_crop_') || !name.endsWith('.png')) return;
    if (await f.exists()) {
      await f.delete();
    }
  } catch (_) {}
}

/// Opens a pure-Flutter desktop image crop dialog (pan, zoom, reset, circular or
/// rectangular mask) and returns the path to a cropped PNG in a private app cache
/// directory, or `null` if cancelled. Callers should call [cleanupTempCropFile]
/// after uploading or copying the cropped file.
Future<String?> showDesktopCropDialog(
  BuildContext context, {
  required String sourcePath,
  required bool circle,
  double aspectRatio = 1.0,
  int maxWidth = 512,
  int maxHeight = 512,
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _DesktopCropDialog(
      sourcePath: sourcePath,
      circle: circle,
      aspectRatio: aspectRatio,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
    ),
  );
}

class _CropMetrics {
  const _CropMetrics({
    required this.vpSize,
    required this.cropRect,
    required this.coverScale,
    required this.dispW,
    required this.dispH,
  });

  final Size vpSize;
  final Rect cropRect;
  final double coverScale;
  final double dispW;
  final double dispH;
}

class _DesktopCropDialog extends StatefulWidget {
  const _DesktopCropDialog({
    required this.sourcePath,
    required this.circle,
    required this.aspectRatio,
    required this.maxWidth,
    required this.maxHeight,
  });

  final String sourcePath;
  final bool circle;
  final double aspectRatio;
  final int maxWidth;
  final int maxHeight;

  @override
  State<_DesktopCropDialog> createState() => _DesktopCropDialogState();
}

class _DesktopCropDialogState extends State<_DesktopCropDialog> {
  static const double _minScale = 1.0;
  static const double _maxScale = 5.0;

  final TransformationController _controller = TransformationController();
  ui.Image? _image;
  String? _error;
  bool _loading = true;
  bool _saving = false;
  bool _clamping = false;
  Size _vpSize = const Size(420, 320);
  _CropMetrics? _metrics;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTransformChanged);
    _loadImage();
  }

  @override
  void dispose() {
    _controller.removeListener(_onTransformChanged);
    _controller.dispose();
    _image?.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final vpSize = _computeVpSize(MediaQuery.sizeOf(context));
    _vpSize = vpSize;
    final img = _image;
    if (img == null) return;
    if (_metrics?.vpSize != vpSize) {
      final nextMetrics = _computeMetrics(vpSize, img);
      _metrics = nextMetrics;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _metrics != nextMetrics) return;
        _clamping = true;
        _controller.value = _clampMatrix(_controller.value, nextMetrics);
        _clamping = false;
      });
    }
  }

  Size _computeVpSize(Size screen) => Size(
        math.min(460.0, math.max(240.0, screen.width - 112.0)),
        math.min(360.0, math.max(200.0, screen.height - 260.0)),
      );

  Future<void> _loadImage() async {
    try {
      final bytes = await File(widget.sourcePath).readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        final frame = await codec.getNextFrame();
        if (!mounted) {
          frame.image.dispose();
          return;
        }
        final nextMetrics = _computeMetrics(_vpSize, frame.image);
        _clamping = true;
        _controller.value = _centeredMatrix(nextMetrics);
        _clamping = false;
        setState(() {
          _image = frame.image;
          _metrics = nextMetrics;
          _loading = false;
        });
      } finally {
        codec.dispose();
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = tr('Не получилось открыть картинку');
      });
    }
  }

  _CropMetrics _computeMetrics(Size vpSize, ui.Image image) {
    final imgW = image.width.toDouble();
    final imgH = image.height.toDouble();
    final ar = widget.circle
        ? 1.0
        : (widget.aspectRatio > 0 ? widget.aspectRatio : imgW / imgH);
    const pad = 24.0;
    final availW = math.max(80.0, vpSize.width - pad * 2);
    final availH = math.max(80.0, vpSize.height - pad * 2);
    final double cropW;
    final double cropH;
    if (availW / availH > ar) {
      cropH = availH;
      cropW = cropH * ar;
    } else {
      cropW = availW;
      cropH = cropW / ar;
    }
    final cropRect = Rect.fromCenter(
      center: Offset(vpSize.width / 2, vpSize.height / 2),
      width: cropW,
      height: cropH,
    );
    final coverScale = math.max(cropW / imgW, cropH / imgH);
    return _CropMetrics(
      vpSize: vpSize,
      cropRect: cropRect,
      coverScale: coverScale,
      dispW: imgW * coverScale,
      dispH: imgH * coverScale,
    );
  }

  Matrix4 _centeredMatrix(_CropMetrics m) {
    final tx = (m.vpSize.width - m.dispW) / 2;
    final ty = (m.vpSize.height - m.dispH) / 2;
    return Matrix4.identity()..translateByDouble(tx, ty, 0.0, 1.0);
  }

  Matrix4 _clampMatrix(Matrix4 raw, _CropMetrics m) {
    var s = raw.storage[0];
    var tx = raw.storage[12];
    var ty = raw.storage[13];
    if (!s.isFinite || s <= 0) s = _minScale;
    final clampedS = s.clamp(_minScale, _maxScale);
    if ((clampedS - s).abs() > 1e-6) {
      final ratio = clampedS / s;
      final cx = m.cropRect.center.dx;
      final cy = m.cropRect.center.dy;
      tx = cx - (cx - tx) * ratio;
      ty = cy - (cy - ty) * ratio;
      s = clampedS;
    }
    final rawMinTx = m.cropRect.right - s * m.dispW;
    final rawMaxTx = m.cropRect.left;
    final minTx = math.min(rawMinTx, rawMaxTx);
    final maxTx = math.max(rawMinTx, rawMaxTx);
    final rawMinTy = m.cropRect.bottom - s * m.dispH;
    final rawMaxTy = m.cropRect.top;
    final minTy = math.min(rawMinTy, rawMaxTy);
    final maxTy = math.max(rawMinTy, rawMaxTy);
    final clampedTx = (tx.isFinite ? tx : minTx).clamp(minTx, maxTx);
    final clampedTy = (ty.isFinite ? ty : minTy).clamp(minTy, maxTy);
    return Matrix4.identity()
      ..translateByDouble(clampedTx, clampedTy, 0.0, 1.0)
      ..scaleByDouble(s, s, 1.0, 1.0);
  }

  void _onTransformChanged() {
    if (_clamping) return;
    final m = _metrics;
    if (m == null) return;
    final cur = _controller.value;
    final clamped = _clampMatrix(cur, m);
    if ((clamped.storage[0] - cur.storage[0]).abs() > 1e-4 ||
        (clamped.storage[12] - cur.storage[12]).abs() > 1e-3 ||
        (clamped.storage[13] - cur.storage[13]).abs() > 1e-3) {
      _clamping = true;
      _controller.value = clamped;
      _clamping = false;
    }
  }

  void _setZoomScale(double nextScale) {
    final m = _metrics;
    if (m == null) return;
    final cur = _controller.value;
    final oldS = cur.storage[0].clamp(_minScale, _maxScale);
    final newS = nextScale.clamp(_minScale, _maxScale);
    final cx = m.cropRect.center.dx;
    final cy = m.cropRect.center.dy;
    final px = (cx - cur.storage[12]) / oldS;
    final py = (cy - cur.storage[13]) / oldS;
    final raw = Matrix4.identity()
      ..translateByDouble(cx - newS * px, cy - newS * py, 0.0, 1.0)
      ..scaleByDouble(newS, newS, 1.0, 1.0);
    _clamping = true;
    _controller.value = _clampMatrix(raw, m);
    _clamping = false;
  }

  void _resetTransform() {
    final m = _metrics;
    if (m == null) return;
    _clamping = true;
    _controller.value = _centeredMatrix(m);
    _clamping = false;
  }

  Future<Uint8List?> _renderCropPng(
    ui.Image image,
    Rect srcRect,
    int outW,
    int outH,
  ) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final dstRect = Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble());
    canvas.drawImageRect(
      image,
      srcRect,
      dstRect,
      Paint()
        ..filterQuality = FilterQuality.high
        ..isAntiAlias = true,
    );
    final picture = recorder.endRecording();
    final outImage = await picture.toImage(outW, outH);
    try {
      final byteData = await outImage.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } finally {
      outImage.dispose();
      picture.dispose();
    }
  }

  Future<void> _onSave() async {
    final img = _image;
    final m = _metrics;
    if (_saving || img == null || m == null) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final clamped = _clampMatrix(_controller.value, m);
      final s = clamped.storage[0];
      final tx = clamped.storage[12];
      final ty = clamped.storage[13];
      final totalScale = s * m.coverScale;
      final imgW = img.width.toDouble();
      final imgH = img.height.toDouble();
      final srcRect = Rect.fromLTRB(
        ((m.cropRect.left - tx) / totalScale).clamp(0.0, imgW),
        ((m.cropRect.top - ty) / totalScale).clamp(0.0, imgH),
        ((m.cropRect.right - tx) / totalScale).clamp(0.0, imgW),
        ((m.cropRect.bottom - ty) / totalScale).clamp(0.0, imgH),
      );

      final targetAr = widget.circle
          ? 1.0
          : (widget.aspectRatio > 0 ? widget.aspectRatio : imgW / imgH);
      final maxW = math.max(1, widget.maxWidth);
      final maxH = math.max(1, widget.maxHeight);
      final int outW;
      final int outH;
      if (maxW / maxH > targetAr) {
        outH = maxH;
        outW = math.max(1, (maxH * targetAr).round());
      } else {
        outW = maxW;
        outH = math.max(1, (maxW / targetAr).round());
      }

      // Server caps avatars at 512 KB and banners/covers at 2 MB.
      final maxBytes = (widget.circle || (maxW <= 512 && maxH <= 512))
          ? 490 * 1024
          : 1900 * 1024;

      var curW = outW;
      var curH = outH;
      var pngBytes = await _renderCropPng(img, srcRect, curW, curH);
      while (pngBytes != null &&
          pngBytes.length > maxBytes &&
          curW > 192 &&
          curH > 192) {
        curW = math.max(192, (curW * 0.78).round());
        curH = math.max(192, (curH * 0.78).round());
        pngBytes = await _renderCropPng(img, srcRect, curW, curH);
      }

      if (pngBytes == null) {
        if (mounted) Navigator.of(context).pop(null);
        return;
      }

      if (!mounted) return;
      final cropDir = await _cropCacheDir();
      if (!mounted) return;
      final outFile = File(
        '${cropDir.path}${Platform.pathSeparator}'
        'poly_crop_${DateTime.now().microsecondsSinceEpoch}.png',
      );
      await outFile.writeAsBytes(pngBytes, flush: true);
      if (Platform.isLinux || Platform.isMacOS) {
        try {
          await Process.run('chmod', ['0600', outFile.path]);
        } catch (_) {}
      }
      if (!mounted) {
        await cleanupTempCropFile(outFile.path);
        return;
      }
      Navigator.of(context).pop(outFile.path);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = tr('Не получилось сохранить');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final vpSize = _metrics?.vpSize ?? _computeVpSize(MediaQuery.sizeOf(context));
    final vpW = vpSize.width;
    final vpH = vpSize.height;
    final bg = Color.alphaBlend(
      cs.surfaceContainerHigh.withValues(alpha: 0.96),
      cs.surface,
    );

    final title = widget.circle ? tr('Обрезать аватар') : tr('Обрезать обложку');

    return Dialog(
      backgroundColor: bg,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(28),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: vpW + 40),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                    ),
                  ),
                  IconButton(
                    tooltip: tr('Отмена'),
                    onPressed: _saving ? null : () => Navigator.of(context).pop(null),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_loading)
                SizedBox(
                  width: vpW,
                  height: vpH,
                  child: const Center(child: PolyLiquidLoader()),
                )
              else if (_error != null && _image == null)
                SizedBox(
                  width: vpW,
                  height: 160,
                  child: Center(
                    child: Text(
                      _error!,
                      style: TextStyle(color: cs.error),
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              else if (_image != null && _metrics != null) ...[
                _buildCropViewport(_image!, _metrics!),
                const SizedBox(height: 12),
                ValueListenableBuilder<Matrix4>(
                  valueListenable: _controller,
                  builder: (context, matrix, _) {
                    final scale = matrix.storage[0].clamp(_minScale, _maxScale);
                    return Row(
                      children: [
                        Icon(Icons.zoom_out_rounded, size: 18, color: cs.onSurfaceVariant),
                        Expanded(
                          child: Slider(
                            value: scale,
                            min: _minScale,
                            max: _maxScale,
                            onChanged: _saving ? null : _setZoomScale,
                          ),
                        ),
                        Icon(Icons.zoom_in_rounded, size: 18, color: cs.onSurfaceVariant),
                        const SizedBox(width: 4),
                        TextButton.icon(
                          onPressed: _saving ? null : _resetTransform,
                          icon: const Icon(Icons.refresh_rounded, size: 18),
                          label: Text(tr('Сбросить')),
                        ),
                      ],
                    );
                  },
                ),
              ],
              if (_error != null && _image != null) ...[
                const SizedBox(height: 6),
                Text(
                  _error!,
                  style: TextStyle(color: cs.error, fontSize: 13),
                  textAlign: TextAlign.center,
                ),
              ],
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving ? null : () => Navigator.of(context).pop(null),
                    style: TextButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                    ),
                    child: Text(tr('Отмена')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: (_loading || _image == null || _saving) ? null : _onSave,
                    style: FilledButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 10),
                    ),
                    child: _saving
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: PolyLiquidLoader(strokeWidth: 2),
                          )
                        : Text(tr('Сохранить')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCropViewport(ui.Image image, _CropMetrics m) {
    final margin = math.max(m.vpSize.width, m.vpSize.height);
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
        width: m.vpSize.width,
        height: m.vpSize.height,
        child: ColoredBox(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              InteractiveViewer(
                transformationController: _controller,
                minScale: _minScale,
                maxScale: _maxScale,
                constrained: false,
                boundaryMargin: EdgeInsets.all(margin),
                clipBehavior: Clip.none,
                child: SizedBox(
                  width: m.dispW,
                  height: m.dispH,
                  child: RawImage(
                    image: image,
                    width: m.dispW,
                    height: m.dispH,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.medium,
                  ),
                ),
              ),
              IgnorePointer(
                child: CustomPaint(
                  size: m.vpSize,
                  painter: _CropOverlayPainter(
                    cropRect: m.cropRect,
                    circle: widget.circle,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CropOverlayPainter extends CustomPainter {
  const _CropOverlayPainter({
    required this.cropRect,
    required this.circle,
  });

  final Rect cropRect;
  final bool circle;

  @override
  void paint(Canvas canvas, Size size) {
    final scrimPath = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size);
    if (circle) {
      scrimPath.addOval(cropRect);
    } else {
      scrimPath.addRect(cropRect);
    }
    canvas.drawPath(
      scrimPath,
      Paint()..color = const Color(0xA6000000),
    );

    // Subtle rule-of-thirds grid inside the crop cutout.
    canvas.save();
    if (circle) {
      canvas.clipPath(Path()..addOval(cropRect));
    } else {
      canvas.clipRect(cropRect);
    }
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.28)
      ..strokeWidth = 1.0;
    for (var i = 1; i <= 2; i++) {
      final dx = cropRect.left + cropRect.width * (i / 3);
      final dy = cropRect.top + cropRect.height * (i / 3);
      canvas.drawLine(Offset(dx, cropRect.top), Offset(dx, cropRect.bottom), gridPaint);
      canvas.drawLine(Offset(cropRect.left, dy), Offset(cropRect.right, dy), gridPaint);
    }
    canvas.restore();

    final borderPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.75
      ..color = Colors.white.withValues(alpha: 0.92);
    if (circle) {
      canvas.drawOval(cropRect, borderPaint);
    } else {
      canvas.drawRect(cropRect, borderPaint);
      // Corner ticks for crisp rectangular framing.
      final cornerLen = math.min(16.0, math.min(cropRect.width, cropRect.height) * 0.22);
      final cornerPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.0
        ..strokeCap = StrokeCap.round
        ..color = Colors.white;
      final l = cropRect.left;
      final r = cropRect.right;
      final t = cropRect.top;
      final b = cropRect.bottom;
      canvas.drawLine(Offset(l, t), Offset(l + cornerLen, t), cornerPaint);
      canvas.drawLine(Offset(l, t), Offset(l, t + cornerLen), cornerPaint);
      canvas.drawLine(Offset(r, t), Offset(r - cornerLen, t), cornerPaint);
      canvas.drawLine(Offset(r, t), Offset(r, t + cornerLen), cornerPaint);
      canvas.drawLine(Offset(l, b), Offset(l + cornerLen, b), cornerPaint);
      canvas.drawLine(Offset(l, b), Offset(l, b - cornerLen), cornerPaint);
      canvas.drawLine(Offset(r, b), Offset(r - cornerLen, b), cornerPaint);
      canvas.drawLine(Offset(r, b), Offset(r, b - cornerLen), cornerPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _CropOverlayPainter old) =>
      old.cropRect != cropRect || old.circle != circle;
}
