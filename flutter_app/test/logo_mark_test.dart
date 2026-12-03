import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/avatar.dart' show PolyStarburstMark;

void main() {
  group('PolyStarburstMark crisp 2x physical SSAA & geometry', () {
    test('rasterSizeFor returns exact 2x physical pixels across Windows/Linux DPIs', () {
      // 28 logical px inside 30x30 sidebar tile:
      expect(PolyStarburstMark.rasterSizeFor(28, 1.0), 56);
      expect(PolyStarburstMark.rasterSizeFor(28, 1.25), 70);
      expect(PolyStarburstMark.rasterSizeFor(28, 1.5), 84);
      expect(PolyStarburstMark.rasterSizeFor(28, 2.0), 112);
      // Compact BetaBadge (22 logical px):
      expect(PolyStarburstMark.rasterSizeFor(22, 1.0), 44);
      // Clamping guards:
      expect(PolyStarburstMark.rasterSizeFor(4, 1.0), 32);
      expect(PolyStarburstMark.rasterSizeFor(400, 2.0), 512);
      expect(PolyStarburstMark.rasterSizeFor(28, 0.0), 56);
    });

    testWidgets('renders 28px starburst cleanly inside fixed 30x30 container', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: Container(
                key: const Key('logo_tile'),
                width: 30,
                height: 30,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: const Color(0xFF6B72F2),
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: const PolyStarburstMark(
                  size: 28,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final tileSize = tester.getSize(find.byKey(const Key('logo_tile')));
      final markSize = tester.getSize(find.byType(PolyStarburstMark));
      expect(tileSize, const Size(30, 30));
      expect(markSize, const Size(28, 28));
    });
  });
}
