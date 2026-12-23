// «Вход по QR»: this phone is already signed in. It scans the one-time QR
// code shown on another device's screen, the user types the 4-digit code
// from that screen and confirms — the other device then gets a session.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:mobile_scanner/mobile_scanner.dart';

import 'api.dart';
import 'confirm_dialog.dart';
import 'i18n.dart';
import 'responsive.dart';

class QrLoginPage extends StatefulWidget {
  const QrLoginPage({super.key, this.controller});

  /// Optional scanner controller (e.g. for widget tests).
  final MobileScannerController? controller;

  @override
  State<QrLoginPage> createState() => _QrLoginPageState();
}

class _QrLoginPageState extends State<QrLoginPage> with WidgetsBindingObserver {
  /// Manual-entry fallback: the code is base64url-ish, 8–32 chars.
  static final RegExp _codeRe = RegExp(r'^[A-Za-z0-9_\-]{8,32}$');

  late final bool _isDesktopNoCamera = !kIsWeb &&
      defaultTargetPlatform != TargetPlatform.android &&
      defaultTargetPlatform != TargetPlatform.iOS;
  late final bool _ownsController =
      widget.controller == null && !_isDesktopNoCamera;
  late final MobileScannerController? _controller = widget.controller ??
      (_isDesktopNoCamera
          ? null
          : MobileScannerController(formats: const [BarcodeFormat.qrCode]));
  final _digits = TextEditingController();
  final _codeCtrl = TextEditingController();

  /// 'scan' (camera or manual code) → 'confirm' (check the digits) → 'done'.
  String _phase = 'scan';
  late bool _manual = _isDesktopNoCamera && widget.controller == null;
  bool _busy = false;
  String? _error;
  String? _code; // the one-time code: scanned from the QR or typed in
  String? _device; // the device name from the server

  @override
  void initState() {
    super.initState();
    // The MobileScanner widget only auto-pauses the camera when it owns the
    // controller; ours is page-owned, so the lifecycle is handled here.
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final ctrl = _controller;
    if (_ownsController && ctrl != null) {
      unawaited(_disposeOwnedController(ctrl));
    }
    _digits.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  Future<void> _disposeOwnedController(MobileScannerController ctrl) async {
    try {
      await ctrl.stop();
    } catch (_) {
    } finally {
      try {
        await ctrl.dispose();
      } catch (_) {}
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final ctrl = _controller;
    if (_phase != 'scan' || _manual || ctrl == null) return;
    if (state == AppLifecycleState.resumed) {
      if (!ctrl.value.isRunning) unawaited(ctrl.start());
    } else if (state == AppLifecycleState.inactive) {
      unawaited(ctrl.stop());
    }
  }

  void _onDetect(BarcodeCapture capture) {
    if (_phase != 'scan' || _busy) return;
    for (final b in capture.barcodes) {
      // The desktop encodes "POLYQR:" + the one-time code (24 chars).
      final raw = b.rawValue;
      if (raw == null || !raw.startsWith('POLYQR:')) continue;
      final code = raw.substring(7);
      if (_codeRe.hasMatch(code)) {
        _found(code);
        break;
      }
    }
  }

  /// Stop the camera and ask the server what is asking to sign in.
  Future<void> _found(String code) async {
    unawaited(_controller?.stop().catchError((_) {}));
    setState(() {
      _busy = true;
      _error = null;
      _code = code;
    });
    try {
      final r = await Api.instance.qrPeek(code);
      if (!mounted) return;
      setState(() {
        _device = r['device'] as String?;
        _phase = 'confirm';
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = tr('Не получилось — проверь интернет'));
    } finally {
      if (mounted && _busy) {
        setState(() => _busy = false);
      }
    }
  }

  void _checkManual() {
    final code = _codeCtrl.text.trim();
    if (!_codeRe.hasMatch(code)) {
      setState(() => _error = tr('Код: 8–32 символа, латиница, цифры, _ и -'));
      return;
    }
    _found(code);
  }

  Future<void> _confirmTap() async {
    final digits = _digits.text.trim();
    if (_busy || _code == null || digits.length != 4) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await Api.instance.qrConfirm(_code!, digits);
      if (!mounted) return;
      setState(() => _phase = 'done');
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = tr('Не получилось — проверь интернет'));
    } finally {
      if (mounted && _busy) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _denyTap() async {
    if (_busy || _code == null) return;
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Отклонить вход?'),
      message: tr('Запрос на вход с другого устройства будет отменён.'),
    )) {
      return;
    }
    if (!mounted || _busy || _code == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    var denied = false;
    try {
      await Api.instance.qrDeny(_code!);
      denied = true;
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = tr('Не получилось — проверь интернет'));
    } finally {
      if (mounted && _busy) {
        setState(() => _busy = false);
      }
    }
    if (!denied || !mounted) return;
    Navigator.of(context).pop();
  }

  void _rescan() {
    final wasScanning = _phase == 'scan';
    final forceManual = _isDesktopNoCamera && widget.controller == null;
    setState(() {
      _phase = 'scan';
      _manual = forceManual;
      _busy = false;
      _error = null;
      _code = null;
      _device = null;
      _digits.clear();
      _codeCtrl.clear();
    });
    // The scanner widget stays in the tree but is stopped after a detection
    // or an API error — start it again in place.
    if (wasScanning && !forceManual) unawaited(_controller?.start());
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: layout.isSplitOrShort ? 46 : null,
        title: Text(tr('Вход по QR')),
      ),
      body: SafeArea(
        child: switch (_phase) {
          'scan' => (_manual || _controller == null) ? _manualView(layout) : _scanView(cs, layout),
          'confirm' => _confirmView(cs, layout),
          _ => _doneView(cs, layout),
        },
      ),
    );
  }

  Widget _scanView(ColorScheme cs, ScreenLayout layout) {
    return LayoutBuilder(
      builder: (context, outer) {
        final short = outer.maxHeight < 480;
        final hPad = layout.horizontalPadding;
        return Stack(
          children: [
            Positioned.fill(
              child: MobileScanner(
                controller: _controller!,
                onDetect: _onDetect,
                overlayBuilder: (context, constraints) =>
                    QrScanFrameOverlay(constraints: constraints),
                placeholderBuilder: (_) => const ColoredBox(
                  color: Colors.black,
                  child: Center(child: PolyLiquidLoader(color: Colors.white)),
                ),
                errorBuilder: (context, error) => _cameraError(cs, layout),
              ),
            ),
            Positioned(
              bottom: short ? 8 : 20,
              left: hPad,
              right: hPad,
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 460,
                    maxHeight: math.max(96.0, outer.maxHeight * 0.52),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: EdgeInsets.symmetric(
                            horizontal: short ? 12 : 16,
                            vertical: short ? 6 : 10,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(24),
                          ),
                          child: Text(
                            tr('Наведи камеру на QR-код на экране другого устройства'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: short ? 12.5 : 14,
                            ),
                          ),
                        ),
                        if (_error != null) ...[
                          const SizedBox(height: 6),
                          Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.white, fontSize: short ? 12.5 : 14),
                          ),
                        ],
                        SizedBox(height: short ? 4 : 8),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          runSpacing: 2,
                          children: [
                            TextButton.icon(
                              onPressed: _manual
                                  ? null
                                  : () {
                                      unawaited(_controller.stop().catchError((_) {}));
                                      setState(() => _manual = true);
                                    },
                              style: TextButton.styleFrom(
                                foregroundColor: Colors.white,
                                visualDensity: short ? VisualDensity.compact : VisualDensity.standard,
                                tapTargetSize: short ? MaterialTapTargetSize.shrinkWrap : null,
                              ),
                              icon: const Icon(Icons.keyboard_rounded, size: 18),
                              label: Text(tr('Ввести код вручную')),
                            ),
                            if (_error != null)
                              TextButton(
                                onPressed: _rescan,
                                style: TextButton.styleFrom(
                                  foregroundColor: Colors.white,
                                  visualDensity: short ? VisualDensity.compact : VisualDensity.standard,
                                  tapTargetSize: short ? MaterialTapTargetSize.shrinkWrap : null,
                                ),
                                child: Text(tr('Сканировать ещё раз')),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _cameraError(ColorScheme cs, ScreenLayout layout) {
    final pad = layout.isSplitOrShort ? 16.0 : 24.0;
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: SingleChildScrollView(
            padding: EdgeInsets.symmetric(horizontal: layout.horizontalPadding, vertical: pad),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.videocam_off_rounded, size: layout.isSplitOrShort ? 36 : 48, color: Colors.white),
                SizedBox(height: layout.isSplitOrShort ? 10 : 16),
                Text(
                  tr('Камера недоступна'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(color: Colors.white),
                ),
                const SizedBox(height: 8),
                Text(
                  tr('Разреши доступ к камере и попробуй ещё раз'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70),
                ),
                SizedBox(height: layout.isSplitOrShort ? 14 : 24),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: Colors.black,
                      ),
                      onPressed: () => unawaited(_controller?.start().catchError((_) {})),
                      child: Text(tr('Повторить')),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(foregroundColor: Colors.white),
                      onPressed: () {
                        unawaited(_controller?.stop().catchError((_) {}));
                        setState(() => _manual = true);
                      },
                      icon: const Icon(Icons.keyboard_rounded, size: 18),
                      label: Text(tr('Ввести код вручную')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _manualView(ScreenLayout layout) {
    final cs = Theme.of(context).colorScheme;
    final valid = _codeRe.hasMatch(_codeCtrl.text.trim());
    final vPad = layout.isSplitOrShort ? 14.0 : 24.0;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(horizontal: layout.horizontalPadding, vertical: vPad),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(tr('Ввести код вручную'), style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 8),
              Text(
                tr('Код показан под QR-кодом на экране устройства'),
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
              SizedBox(height: layout.isSplitOrShort ? 14 : 24),
              TextField(
                controller: _codeCtrl,
                enabled: !_busy,
                maxLength: 32,
                onChanged: (_) => setState(() {}),
                style: const TextStyle(fontFamily: 'monospace'),
                decoration: InputDecoration(
                  labelText: tr('Код'),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                ),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: valid && !_busy ? _checkManual : null,
                style: FilledButton.styleFrom(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                ),
                child: Text(tr('Проверить')),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: TextStyle(color: cs.error), textAlign: TextAlign.center),
              ],
              if (!_isDesktopNoCamera || widget.controller != null) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _busy
                        ? null
                        : () {
                            setState(() => _manual = false);
                            unawaited(_controller?.start().catchError((_) {}));
                          },
                    child: Text(tr('К камере')),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _confirmView(ColorScheme cs, ScreenLayout layout) {
    final title = _device != null
        ? tr('Устройство «{name}» запрашивает вход').replaceAll('{name}', _device!)
        : tr('Устройство запрашивает вход');
    final compactV = layout.isSplitOrShort || layout.isVeryShort;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: layout.horizontalPadding,
            vertical: compactV ? 12 : 24,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!compactV) const SizedBox(height: 12),
              Center(child: Icon(Icons.qr_code_scanner_rounded, size: compactV ? 40 : 56)),
              SizedBox(height: compactV ? 10 : 16),
              Center(
                child: Text(
                  title,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              SizedBox(height: compactV ? 12 : 24),
              Text(
                tr('Введи 4 цифры с экрана другого устройства'),
                textAlign: TextAlign.center,
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
              SizedBox(height: compactV ? 12 : 16),
              Center(
                child: SizedBox(
                  width: math.min(168, layout.width - layout.horizontalPadding * 2),
                  child: TextField(
                    controller: _digits,
                    autofocus: true,
                    enabled: !_busy,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    maxLength: 4,
                    onChanged: (_) => setState(() {}),
                    style: TextStyle(fontSize: compactV ? 20 : 24, letterSpacing: 8),
                    decoration: InputDecoration(
                      contentPadding: EdgeInsets.symmetric(vertical: compactV ? 10 : 14, horizontal: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                      counterText: '',
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (_busy)
                const Center(child: Padding(padding: EdgeInsets.all(8), child: PolyLiquidLoader()))
              else if (_error != null)
                Center(child: Text(_error!, style: TextStyle(color: cs.error), textAlign: TextAlign.center)),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: _digits.text.trim().length == 4 ? _confirmTap : null,
                style: FilledButton.styleFrom(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                  padding: EdgeInsets.symmetric(vertical: compactV ? 11 : 14),
                ),
                child: Text(_busy ? tr('Проверяем…') : tr('Подтвердить')),
              ),
              const SizedBox(height: 6),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: _busy ? null : _denyTap,
                    child: Text(tr('Отклонить')),
                  ),
                  TextButton(
                    onPressed: _busy ? null : _rescan,
                    child: Text(tr('Сканировать ещё раз')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _doneView(ColorScheme cs, ScreenLayout layout) {
    final compactV = layout.isSplitOrShort || layout.isVeryShort;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: layout.horizontalPadding,
            vertical: compactV ? 16 : 24,
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(child: Icon(Icons.check_circle_rounded, size: compactV ? 48 : 64)),
              SizedBox(height: compactV ? 10 : 16),
              Center(
                child: Text(
                  tr('Вход подтверждён'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              const SizedBox(height: 8),
              Center(
                child: Text(
                  tr('Устройство вошло в аккаунт'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
              SizedBox(height: compactV ? 16 : 24),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                style: FilledButton.styleFrom(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                  padding: EdgeInsets.symmetric(vertical: compactV ? 11 : 14),
                ),
                child: Text(tr('Готово')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Scan cutout overlay used inside `MobileScanner.overlayBuilder` (which mounts
/// children inside a centered `Stack` with loose `BoxConstraints`).
/// Explicitly passes `size: constraints.biggest` to [CustomPaint] so the canvas
/// never collapses to `Size.zero` at `(W/2, H/2)`!
class QrScanFrameOverlay extends StatelessWidget {
  const QrScanFrameOverlay({super.key, required this.constraints});

  final BoxConstraints constraints;

  @override
  Widget build(BuildContext context) {
    final size = constraints.biggest;
    final short = size.height < 480;
    final bottomReserve = short ? 92.0 : 128.0;
    final availH = math.max(120.0, size.height - bottomReserve);
    final side = (math.min(size.width, availH) * 0.72).clamp(96.0, 280.0);
    final cy = short
        ? (availH * 0.5).clamp(side / 2 + 8, size.height - side / 2 - 8)
        : (size.height >= 640
            ? size.height * 0.46
            : (availH * 0.52).clamp(side / 2 + 8, size.height - side / 2 - 8));
    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, cy),
      width: side,
      height: side,
    );
    return IgnorePointer(
      child: CustomPaint(
        size: size,
        painter: ScanFramePainter(rect, short ? 16 : 20),
      ),
    );
  }
}

/// Dimmed frame around the scan area. Painted in the overlay canvas's own
/// (layout) coordinates, so the rect is layout-relative.
class ScanFramePainter extends CustomPainter {
  const ScanFramePainter(this.cutout, this.radius);

  final Rect cutout;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(cutout, Radius.circular(radius));
    canvas
      ..saveLayer(Offset.zero & size, Paint())
      ..drawRect(
        Offset.zero & size,
        Paint()..color = const Color(0x99000000),
      )
      ..drawRRect(rrect, Paint()..blendMode = BlendMode.clear)
      ..restore();
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(covariant ScanFramePainter old) =>
      old.cutout != cutout || old.radius != radius;
}
