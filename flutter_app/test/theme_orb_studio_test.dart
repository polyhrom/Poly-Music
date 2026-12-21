import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/theme_orb_studio.dart';

Future<void> _dumpBoundary(
  WidgetTester tester,
  GlobalKey key,
  String? dir,
  String filename,
) async {
  if (dir == null || dir.isEmpty) return;
  final ro = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final img = await tester.runAsync(() => ro.toImage(pixelRatio: 2.0));
  final bytes = await tester.runAsync(
    () => img!.toByteData(format: ui.ImageByteFormat.png),
  );
  if (bytes != null) {
    final file = File('$dir/$filename');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes.buffer.asUint8List());
  }
  img?.dispose();
}

void main() {
  tearDown(() {
    themePreset.value = defaultThemePresetId;
  });

  testWidgets('MobileThemePresetLauncher opens ThemeOrbStudioPage', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    themePreset.value = lavaGlassPresetId;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildPresetTheme(presetById(lavaGlassPresetId)!),
        home: const Scaffold(
          body: MobileThemePresetLauncher(persist: false),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Lava Graphite'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('open_theme_orb_studio')));
    await tester.pumpAndSettle();

    expect(find.byType(ThemeOrbStudioPage), findsOneWidget);
    expect(find.byKey(const ValueKey('theme_studio_mode_toggle')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ThemeOrbStudioPage 3D Wheel & Liquid Constellation work cleanly', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final outDir = Platform.environment['STUDIO_PREVIEW_DIR'];
    final shotKey = GlobalKey();
    themePreset.value = lavaGlassPresetId;

    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildPresetTheme(presetById(lavaGlassPresetId)!),
          home: const ThemeOrbStudioPage(
            initialMode: ThemeStudioMode.wheel,
            persist: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Lava Graphite'), findsOneWidget);
    await _dumpBoundary(tester, shotKey, outDir, 'studio_wheel_render.png');

    // Step to next preset via bottom right skip-next button
    await tester.tap(find.byKey(const ValueKey('theme_studio_next_btn')));
    await tester.pumpAndSettle();
    expect(themePreset.value, polyThemePresets[0].id);

    // Toggle to Radial Liquid Constellation mode
    await tester.tap(find.byKey(const ValueKey('theme_studio_mode_toggle')));
    await tester.pumpAndSettle();

    // Tap Lava Graphite satellite orb to morph it into center hub
    await tester.tap(find.byKey(const ValueKey('constellation_orb_lava_glass')));
    await tester.pumpAndSettle();

    expect(themePreset.value, lavaGlassPresetId);
    expect(
      find.byKey(const ValueKey('constellation_hub_lava_glass')),
      findsOneWidget,
    );
    await _dumpBoundary(
      tester,
      shotKey,
      outDir,
      'studio_constellation_render.png',
    );
    expect(tester.takeException(), isNull);
  });
}
