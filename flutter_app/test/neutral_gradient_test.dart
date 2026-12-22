import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/desktop/desktop_motion.dart';

void _expectAchromatic(Color c, {required String label}) {
  final r = (c.r * 255.0).round();
  final g = (c.g * 255.0).round();
  final b = (c.b * 255.0).round();
  final spread = [r, g, b].reduce((a, x) => a > x ? a : x) -
      [r, g, b].reduce((a, x) => a < x ? a : x);
  final hsl = HSLColor.fromColor(c);
  expect(
    spread,
    lessThanOrEqualTo(4),
    reason: '$label must be neutral (no red/accent tint), got RGB($r,$g,$b) sat=${hsl.saturation}',
  );
  expect(
    hsl.saturation,
    lessThan(0.08),
    reason: '$label saturation must stay neutral, got ${hsl.saturation} for RGB($r,$g,$b)',
  );
}

void main() {
  final redCs = ColorScheme.fromSeed(
    seedColor: const Color(0xFFEF4444),
    brightness: Brightness.dark,
  );

  group('Ticket #15 — Neutral gradient backdrops & Black/Gray/White swatches', () {
    test('gradientColors includes dedicated Black, Gray, and White swatches', () {
      final hexes = gradientColors.map((c) => c.toARGB32()).toSet();
      expect(hexes.contains(0xFF0A0A0D), isTrue, reason: 'Black swatch missing');
      expect(hexes.contains(0xFF71717A), isTrue, reason: 'Gray swatch missing');
      expect(hexes.contains(0xFFF4F4F5), isTrue, reason: 'White swatch missing');
    });

    test('neutral gray/black/white never get red hue or accent tertiary bleed', () {
      const neutrals = <String, Color>{
        'Black (#0A0A0D)': Color(0xFF0A0A0D),
        'Pure Black (#000000)': Color(0xFF000000),
        'Gray (#71717A)': Color(0xFF71717A),
        'Mid Gray (#808080)': Color(0xFF808080),
        'White (#F4F4F5)': Color(0xFFF4F4F5),
        'Pure White (#FFFFFF)': Color(0xFFFFFFFF),
      };

      for (final entry in neutrals.entries) {
        final c = entry.value;
        expect(isNeutralGradientColor(c), isTrue, reason: '${entry.key} should be neutral');

        for (final vivid in [true, false]) {
          final pal = resolveGradientBackdropPalette(
            rawColor: c,
            themeSurface: redCs.surface,
            fallbackTertiary: redCs.tertiary,
            isColorMode: true,
            vivid: vivid,
          );
          expect(pal.neutral, isTrue, reason: '${entry.key} (vivid=$vivid) must be neutral');
          _expectAchromatic(pal.surface, label: '${entry.key} (vivid=$vivid) surface');
          _expectAchromatic(pal.primary, label: '${entry.key} (vivid=$vivid) primary');
          _expectAchromatic(pal.secondary, label: '${entry.key} (vivid=$vivid) secondary');
        }

        // Desktop ambient tone helpers must also preserve zero chroma (never clamp red hue=0°!)
        _expectAchromatic(vividAmbientTone(c), label: '${entry.key} vividAmbientTone');
        _expectAchromatic(smoothAmbientTone(c), label: '${entry.key} smoothAmbientTone');
      }
    });

    test('chromatic color mode derives secondary lobe from chosen color instead of primary red accent', () {
      const blue = Color(0xFF4F8DFF);
      expect(isNeutralGradientColor(blue), isFalse);

      final pal = resolveGradientBackdropPalette(
        rawColor: blue,
        themeSurface: redCs.surface,
        fallbackTertiary: redCs.tertiary,
        isColorMode: true,
        vivid: true,
      );
      expect(pal.neutral, isFalse);
      final hue1 = HSLColor.fromColor(pal.primary).hue;
      final hue2 = HSLColor.fromColor(pal.secondary).hue;
      // Blue is ~218°; red accent tertiary is warm (~0..45° or 330..360°).
      expect(hue1, inInclusiveRange(180.0, 260.0));
      expect(hue2, inInclusiveRange(170.0, 270.0));
    });

    testWidgets('GradientBackdrop renders neutral gray cleanly under a red primary theme', (tester) async {
      final prev = appGradient.value;
      addTearDown(() => appGradient.value = prev);
      appGradient.value = const AppGradient(
        mode: 'color',
        color: Color(0xFF71717A),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(colorScheme: redCs, useMaterial3: true),
          home: const Scaffold(
            body: GradientBackdrop(
              child: Center(child: Text('Neutral Preview')),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Neutral Preview'), findsOneWidget);
    });
  });
}
