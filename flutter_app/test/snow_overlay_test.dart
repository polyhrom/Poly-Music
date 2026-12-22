import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/snow_overlay.dart';

void main() {
  setUp(() {
    snowEnabled.value = true;
    animQuality.value = AnimationQuality.smooth;
  });

  tearDown(() {
    snowEnabled.value = true;
    animQuality.value = AnimationQuality.smooth;
  });

  group('snowEnabled state & parseSnowEnabled', () {
    test('defaults to true and parses raw values properly', () {
      expect(snowEnabled.value, isTrue);
      expect(snowEnabledSettingKey, 'ui_ny_snow_v1');

      expect(parseSnowEnabled('0'), isFalse);
      expect(parseSnowEnabled('false'), isFalse);
      expect(parseSnowEnabled('  0  '), isFalse);
      expect(parseSnowEnabled('  false '), isFalse);

      expect(parseSnowEnabled('1'), isTrue);
      expect(parseSnowEnabled('true'), isTrue);
      expect(parseSnowEnabled(null), isTrue);
      expect(parseSnowEnabled(''), isTrue);
      expect(parseSnowEnabled('other'), isTrue);
    });
  });

  group('SnowOverlay widget', () {
    testWidgets(
      'builds cleanly when enabled, supports dark/light/reduced, and settles',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  Center(child: Text('Content')),
                  Positioned.fill(child: SnowOverlay()),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final overlayFinder = find.byType(SnowOverlay);
        expect(overlayFinder, findsOneWidget);
        expect(
          find.descendant(
            of: overlayFinder,
            matching: find.byType(IgnorePointer),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: overlayFinder,
            matching: find.byType(RepaintBoundary),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: overlayFinder,
            matching: find.byType(CustomPaint),
          ),
          findsOneWidget,
        );

        // Switch to reduced quality and dark theme, ensure it settles cleanly.
        animQuality.value = AnimationQuality.reduced;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            home: const Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(child: SnowOverlay()),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byType(SnowOverlay),
            matching: find.byType(CustomPaint),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'renders nothing when snowEnabled is false or AnimationQuality.off',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [Positioned.fill(child: SnowOverlay())],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final overlayFinder = find.byType(SnowOverlay);
        final paintInOverlay = find.descendant(
          of: overlayFinder,
          matching: find.byType(CustomPaint),
        );
        expect(paintInOverlay, findsOneWidget);

        // Disable via snowEnabled toggle
        snowEnabled.value = false;
        await tester.pumpAndSettle();
        expect(paintInOverlay, findsNothing);

        // Re-enable snow, disable via AnimationQuality.off
        snowEnabled.value = true;
        animQuality.value = AnimationQuality.off;
        await tester.pumpAndSettle();
        expect(paintInOverlay, findsNothing);

        // Re-enable smooth animations -> snow returns
        animQuality.value = AnimationQuality.smooth;
        await tester.pumpAndSettle();
        expect(paintInOverlay, findsOneWidget);
      },
    );

    testWidgets('never intercepts taps on underlying widgets', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                Center(
                  child: ElevatedButton(
                    onPressed: () => taps++,
                    child: const Text('Tap me'),
                  ),
                ),
                const Positioned.fill(child: SnowOverlay()),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Tap me'));
      await tester.pumpAndSettle();
      expect(taps, 1);
    });

    testWidgets('DesktopSettingsView shows New Year card and toggles snow', (
      tester,
    ) async {
      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: DesktopSettingsView(nav: nav),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('ny_snow_settings_card')), findsOneWidget);
      final switchFinder = find.byKey(const Key('ny_snow_switch'));
      expect(switchFinder, findsOneWidget);
      expect(tester.widget<Switch>(switchFinder).value, isTrue);

      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(snowEnabled.value, isFalse);
      expect(tester.widget<Switch>(switchFinder).value, isFalse);

      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(snowEnabled.value, isTrue);
      expect(tester.widget<Switch>(switchFinder).value, isTrue);
    });
  });
}
