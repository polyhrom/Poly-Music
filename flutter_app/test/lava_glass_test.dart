import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/lava_glass.dart';
import 'package:poly_music/settings_page.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart';

class _LavaFakeCore extends WebRustCore {
  final Map<String, String> settings = {};

  static const Track _sampleTrack = Track(
    source: 'soundcloud',
    id: 'lava-1',
    title: 'Afterglow',
    artist: 'Nocturne',
    artwork: null,
    durationSec: 214.0,
    url: 'http://127.0.0.1:0/lava-1',
  );

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async =>
      settings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    settings[key] = value;
  }

  @override
  Future<List<Track>> crateApiLibraryFavorites() async => const [_sampleTrack];

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async => const [];

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      true;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [
        PlaylistInfo(
          id: 'pl_lava_1',
          name: 'Night Drive',
          tracks: [_sampleTrack],
        ),
        PlaylistInfo(
          id: 'pl_lava_2',
          name: 'Vinyl Classics',
          tracks: [_sampleTrack],
        ),
      ];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [_sampleTrack];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => const [_sampleTrack];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 24, hours: 3.2);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Nocturne', 10)];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];
}

void main() {
  setUpAll(() {
    RustLib.initMock(api: _LavaFakeCore());
  });

  tearDown(() {
    themePreset.value = defaultThemePresetId;
    themeAccent.value = 'violet';
  });

  testWidgets('Lava Graphite special preset mounts cross-pane wave & panes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    themePreset.value = lavaGlassPresetId;
    final preset = presetById(lavaGlassPresetId)!;
    final shotKey = GlobalKey();

    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildPresetTheme(preset),
          home: const DesktopShell(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.byType(DesktopCrossPaneLavaBackdrop), findsOneWidget);
    expect(find.byType(LavaGlassPane), findsNWidgets(3));
    expect(find.text('Моя волна'), findsOneWidget);
    expect(find.text('Настроить'), findsNothing);
    expect(tester.takeException(), isNull);

    final outPath = Platform.environment['LAVA_PREVIEW_OUT'];
    if (outPath != null && outPath.isNotEmpty) {
      final ro =
          shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final img = await tester.runAsync(() => ro.toImage(pixelRatio: 1.0));
      final bytes = await tester.runAsync(
        () => img!.toByteData(format: ui.ImageByteFormat.png),
      );
      if (bytes != null) {
        final f = File(outPath);
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync(bytes.buffer.asUint8List());
      }
      img?.dispose();
    }
  });

  testWidgets('ThemePresetPicker displays Lava Graphite Special theme card', (
    tester,
  ) async {
    themePreset.value = defaultThemePresetId;
    final preset = presetById(defaultThemePresetId)!;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildPresetTheme(preset),
        home: const Scaffold(
          body: SingleChildScrollView(
            padding: EdgeInsets.all(24),
            child: ThemePresetPicker(desktop: true, persist: false),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Lava Graphite'), findsOneWidget);
    expect(find.text('Спец-тема'), findsOneWidget);

    await tester.tap(find.text('Lava Graphite'));
    await tester.pump();
    expect(themePreset.value, lavaGlassPresetId);
    expect(isLavaGlassPreset(), isTrue);
  });

  test('LavaGlassPalette dynamic accents switch from orange to red when tinted', () {
    final lava = presetById(lavaGlassPresetId)!;
    themePreset.value = lavaGlassPresetId;
    themeAccent.value = lava.accentHex;

    expect(LavaGlassPalette.accentPrimary(), LavaGlassPalette.emberAmber);
    expect(LavaGlassPalette.accentBright(), LavaGlassPalette.emberBright);
    expect(LavaGlassPalette.accentSecondary(), LavaGlassPalette.iceTeal);

    themeAccent.value = '#FF2D44';
    const red = Color(0xFFFF2D44);
    expect(LavaGlassPalette.accentPrimary(), red);
    expect(LavaGlassPalette.accentBright(), isNot(LavaGlassPalette.emberBright));
    expect(LavaGlassPalette.accentBright(), Color.lerp(red, Colors.white, 0.36));

    final secondary = LavaGlassPalette.accentSecondary();
    expect(secondary, isNot(LavaGlassPalette.iceTeal));
    final secHue = HSLColor.fromColor(secondary).hue;
    // Must stay in crimson/rose family, never drifting into orange (10°..50°).
    expect(secHue < 10.0 || secHue > 50.0, isTrue);

    final redTheme = buildPresetTheme(lava, accentOverride: red);
    expect(redTheme.colorScheme.primary, red);
    final tertiaryHue = HSLColor.fromColor(redTheme.colorScheme.tertiary).hue;
    expect(tertiaryHue < 10.0 || tertiaryHue > 50.0, isTrue);
  });
}
