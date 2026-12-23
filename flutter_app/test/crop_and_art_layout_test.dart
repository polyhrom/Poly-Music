import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/art.dart';

Uint8List _encodeRgbaPng(int width, int height, List<int> rgba) {
  final raw = BytesBuilder(copy: false);
  for (var y = 0; y < height; y++) {
    raw.addByte(0); // filter type 0 (None)
    final rowStart = y * width * 4;
    raw.add(rgba.sublist(rowStart, rowStart + width * 4));
  }
  final compressed = zlib.encode(raw.toBytes());

  int crc32(List<int> data) {
    var crc = 0xFFFFFFFF;
    for (final b in data) {
      crc ^= b;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : (crc >>> 1);
      }
    }
    return crc ^ 0xFFFFFFFF;
  }

  Uint8List chunk(String type, List<int> data) {
    final len = data.length;
    final out = BytesBuilder(copy: false);
    final header = ByteData(8);
    header.setUint32(0, len);
    for (var i = 0; i < 4; i++) {
      header.setUint8(4 + i, type.codeUnitAt(i));
    }
    final typeAndData = <int>[...type.codeUnits, ...data];
    final crcBytes = ByteData(4)..setUint32(0, crc32(typeAndData));
    out.add(header.buffer.asUint8List());
    out.add(data);
    out.add(crcBytes.buffer.asUint8List());
    return out.toBytes();
  }

  final ihdr = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, 6) // RGBA
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);

  return (BytesBuilder(copy: false)
        ..add([137, 80, 78, 71, 13, 10, 26, 10])
        ..add(chunk('IHDR', ihdr.buffer.asUint8List()))
        ..add(chunk('IDAT', compressed))
        ..add(chunk('IEND', const [])))
      .toBytes();
}

String _writeSolidPng(Directory dir, String name, int w, int h) {
  final rgba = List<int>.filled(w * h * 4, 0xFF);
  for (var i = 0; i < w * h; i++) {
    rgba[i * 4] = 0x7C;
    rgba[i * 4 + 1] = 0x4D;
    rgba[i * 4 + 2] = 0xFF;
    rgba[i * 4 + 3] = 0xFF;
  }
  final f = File('${dir.path}${Platform.pathSeparator}$name');
  f.writeAsBytesSync(_encodeRgbaPng(w, h, rgba), flush: true);
  return Uri.file(f.path).toString();
}

Future<void> _pumpDecodedImage(WidgetTester tester) async {
  for (var i = 0; i < 25; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    final raw = tester.widgetList<RawImage>(find.byType(RawImage));
    if (raw.isNotEmpty && raw.first.image != null) break;
  }
  await tester.pump(const Duration(milliseconds: 220));
}

void main() {
  late Directory tmpDir;
  late String landscapeUrl;
  late String portraitUrl;

  setUpAll(() {
    tmpDir = Directory.systemTemp.createTempSync('poly_crop_art_test_');
    debugAllowedFileRootsOverride = [tmpDir.path];
    landscapeUrl = _writeSolidPng(tmpDir, 'landscape_16x9.png', 32, 18);
    portraitUrl = _writeSolidPng(tmpDir, 'portrait_9x16.png', 18, 32);
  });

  tearDownAll(() {
    debugAllowedFileRootsOverride = null;
    if (tmpDir.existsSync()) {
      tmpDir.deleteSync(recursive: true);
    }
  });

  group('artImage loose bounded constraints', () {
    testWidgets('fills Center inside fixed square box for 16:9 image', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox.square(
              dimension: 200,
              child: Center(
                child: artImage(landscapeUrl),
              ),
            ),
          ),
        ),
      );

      await _pumpDecodedImage(tester);

      final img = tester.widget<Image>(find.byType(Image));
      final raw = tester.widget<RawImage>(find.byType(RawImage));
      expect(raw.image, isNotNull);
      expect(raw.image!.width, greaterThan(raw.image!.height));
      expect(img.fit, BoxFit.cover);
      expect(img.width, 200);
      expect(img.height, 200);
      expect(tester.getSize(find.byType(Image)), const Size(200, 200));
      expect(tester.getSize(find.byType(RawImage)), const Size(200, 200));
    });

    testWidgets('fills AnimatedSwitcher inside fixed square box for portrait image', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox.square(
              dimension: 180,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 150),
                child: KeyedSubtree(
                  key: const ValueKey('portrait_art'),
                  child: artImage(portraitUrl, size: 180),
                ),
              ),
            ),
          ),
        ),
      );

      await _pumpDecodedImage(tester);

      final img = tester.widget<Image>(find.byType(Image));
      final raw = tester.widget<RawImage>(find.byType(RawImage));
      expect(raw.image, isNotNull);
      expect(raw.image!.height, greaterThan(raw.image!.width));
      expect(img.fit, BoxFit.cover);
      expect(img.width, 180);
      expect(img.height, 180);
      expect(tester.getSize(find.byType(Image)), const Size(180, 180));
      expect(tester.getSize(find.byType(RawImage)), const Size(180, 180));
    });

    testWidgets('fills ConstrainedBox + Stack loose parent even with size: double.infinity', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160, maxHeight: 160),
              child: Stack(
                children: [
                  artImage(landscapeUrl, size: double.infinity),
                ],
              ),
            ),
          ),
        ),
      );

      await _pumpDecodedImage(tester);

      final img = tester.widget<Image>(find.byType(Image));
      final raw = tester.widget<RawImage>(find.byType(RawImage));
      expect(raw.image, isNotNull);
      expect(raw.image!.width, greaterThan(raw.image!.height));
      expect(img.width, 160);
      expect(img.height, 160);
      expect(tester.getSize(find.byType(Image)), const Size(160, 160));
      expect(tester.getSize(find.byType(RawImage)), const Size(160, 160));
    });
  });

  group('artImage unbounded scroll axes', () {
    testWidgets('renders cleanly inside horizontal ListView without layout errors', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 54,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  artImage(landscapeUrl, size: 54),
                ],
              ),
            ),
          ),
        ),
      );

      await _pumpDecodedImage(tester);

      expect(tester.takeException(), isNull);
      final img = tester.widget<Image>(find.byType(Image));
      expect(img.width, isNull);
      expect(img.height, 54);
      final sz = tester.getSize(find.byType(Image));
      expect(sz.height, 54);
      expect(sz.width, greaterThan(0));
    });

    testWidgets('renders cleanly inside vertical ListView without layout errors', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 240,
              child: ListView(
                scrollDirection: Axis.vertical,
                children: [
                  artImage(portraitUrl, size: 240),
                ],
              ),
            ),
          ),
        ),
      );

      await _pumpDecodedImage(tester);

      expect(tester.takeException(), isNull);
      final img = tester.widget<Image>(find.byType(Image));
      expect(img.width, 240);
      expect(img.height, isNull);
      final sz = tester.getSize(find.byType(Image));
      expect(sz.width, 240);
      expect(sz.height, greaterThan(0));
    });
  });
}
