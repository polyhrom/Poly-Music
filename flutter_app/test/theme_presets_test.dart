import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/settings_page.dart';
import 'package:poly_music/silk_wave.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart';

class _TestRustCore extends WebRustCore {
  final Map<String, String> store = {};

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async =>
      store[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    store[key] = value;
  }
}

void main() {
  late _TestRustCore testCore;

  setUpAll(() {
    testCore = _TestRustCore();
    RustLib.initMock(api: testCore);
    appLang.value = 'ru';
    appGradient.value = const AppGradient(mode: 'off');
  });

  tearDown(() {
    testCore.store.clear();
    themePreset.value = defaultThemePresetId;
    themeAccent.value = '#00D2FF';
    appGradient.value = const AppGradient(mode: 'off');
  });

  group('Curated dark theme presets', () {
    test('default flagship preset is Flow Matrix (flow_dark)', () {
      expect(defaultThemePresetId, flowDarkPresetId);
      final flagship = presetById(defaultThemePresetId);
      expect(flagship, isNotNull);
      expect(flagship!.flagship, isTrue);
      expect(flagship.name, 'Flow Matrix');
      expect(polyThemePresets.length, 9);
      expect(presetById(lavaGlassPresetId)?.special, isTrue);
      expect(presetById(flowDarkPresetId)?.special, isTrue);
      expect(presetById(flowLightPresetId)?.brightness, Brightness.light);
      expect(
        polyThemePresets.map((p) => p.id).toSet().length,
        polyThemePresets.length,
      );
    });

    test('loadSettings defaults fresh installs and migrates legacy updaters to Flow Matrix once', () async {
      // 1. Fresh install: empty settings store -> Flow Matrix + rollout flag set.
      testCore.store.clear();
      await loadSettings();
      expect(themePreset.value, flowDarkPresetId);
      expect(testCore.store['ui_theme_preset'], flowDarkPresetId);
      expect(testCore.store['flow_theme_rollout_v1'], '1');

      // 2. Updater from legacy obsidian_violet + old color gradient -> migrated once to Flow Matrix & gradient off.
      testCore.store
        ..clear()
        ..['ui_theme_preset'] = 'obsidian_violet'
        ..['ui_accent'] = '#9B7BFF'
        ..[gradientKey] = const AppGradient(mode: 'color', color: Color(0xFF8B6CFF), vivid: true).encode();
      await loadSettings();
      expect(themePreset.value, flowDarkPresetId);
      expect(appGradient.value.mode, 'off');
      expect(appGradient.value.vivid, isFalse);
      expect(testCore.store['flow_theme_rollout_v1'], '1');

      // 3. Updater already on Flow Paper keeps Flow Paper untouched.
      testCore.store
        ..clear()
        ..['ui_theme_preset'] = flowLightPresetId;
      await loadSettings();
      expect(themePreset.value, flowLightPresetId);
      expect(testCore.store['flow_theme_rollout_v1'], '1');

      // 4. After rollout, user manually choosing another theme (e.g. Lava Graphite) keeps their choice!
      testCore.store['ui_theme_preset'] = lavaGlassPresetId;
      await loadSettings();
      expect(themePreset.value, lavaGlassPresetId);
    });

    test('Poly Noir OLED enables dualAccent studio red without affecting other presets', () {
      final noir = presetById('amoled_mono')!;
      expect(noir.dualAccent, isTrue);
      expect(noir.surface, const Color(0xFF000000));
      expect(noir.tertiary, const Color(0xFFFF3648));

      themePreset.value = 'amoled_mono';
      themeAccent.value = noir.accentHex;
      expect(isDualAccentPreset(), isTrue);
      final noirScheme = buildPresetTheme(noir).colorScheme;
      final wavePal = calmHomeWavePalette(noirScheme);
      expect(wavePal.deepGlow, noir.tertiaryContainer);

      // Overriding color on Poly Noir OLED keeps OLED black surfaces & yields dualAccent
      themeAccent.value = 'blue';
      expect(isDualAccentPreset(), isFalse);
      final tintedNoir = resolveAppTheme(presetId: 'amoled_mono', accentId: 'blue');
      expect(tintedNoir.scaffoldBackgroundColor, const Color(0xFF000000));
      expect(tintedNoir.colorScheme.primary, accents['blue']);

      themePreset.value = 'obsidian_violet';
      themeAccent.value = 'violet';
      expect(isDualAccentPreset(), isFalse);

      themePreset.value = 'obsidian_gold';
      themeAccent.value = presetById('obsidian_gold')!.accentHex;
      expect(isDualAccentPreset(), isFalse);
    });

    test('color tinting preserves active theme preset (Lava Graphite & silk waves)', () {
      // 1. Tinting Lava Graphite to crimson keeps Lava Graphite active + obsidian surfaces + plasma tint
      final lava = presetById(lavaGlassPresetId)!;
      themePreset.value = lavaGlassPresetId;
      themeAccent.value = lava.accentHex;
      expect(activeLavaTintColor(), isNull);

      themeAccent.value = 'crimson';
      expect(isLavaGlassPreset(), isTrue);
      expect(activeLavaTintColor(), accents['crimson']);
      final redLava = resolveAppTheme(
        presetId: lavaGlassPresetId,
        accentId: 'crimson',
      );
      expect(redLava.scaffoldBackgroundColor, lava.surface);
      expect(redLava.colorScheme.surfaceContainer, lava.surfaceContainer);
      expect(redLava.colorScheme.primary, accents['crimson']);

      // 2. Tinting Poly Obsidian to crimson keeps Obsidian surfaces & crimson waves
      final obs = presetById('obsidian_violet')!;
      themePreset.value = 'obsidian_violet';
      themeAccent.value = 'crimson';
      expect(isLavaGlassPreset(), isFalse);
      final redObs = resolveAppTheme(
        presetId: 'obsidian_violet',
        accentId: 'crimson',
      );
      expect(redObs.scaffoldBackgroundColor, obs.surface);
      expect(redObs.colorScheme.surfaceContainer, obs.surfaceContainer);
      expect(redObs.colorScheme.primary, accents['crimson']);
    });

    test('resolveAppTheme uses preset surfaces and falls back cleanly for custom', () {
      for (final p in polyThemePresets) {
        final theme = resolveAppTheme(presetId: p.id, accentId: p.accentHex);
        expect(theme.brightness, p.brightness);
        expect(theme.scaffoldBackgroundColor, p.surface);
        expect(theme.colorScheme.primary, p.primary);
        expect(theme.colorScheme.surfaceContainer, p.surfaceContainer);
      }

      final custom = resolveAppTheme(
        presetId: customThemePresetId,
        accentId: '#2EC4B6',
      );
      expect(custom.brightness, Brightness.dark);
      expect(custom.colorScheme.primary, const Color(0xFF2EC4B6));
    });

    testWidgets('ThemePresetPicker renders all 6 presets and switches selection', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(
            presetId: defaultThemePresetId,
            accentId: '#9B7BFF',
          ),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: ThemePresetPicker(persist: false),
            ),
          ),
        ),
      );
      await tester.pump();

      for (final p in polyThemePresets) {
        expect(find.byKey(ValueKey('theme_preset_${p.id}')), findsOneWidget);
        expect(find.text(p.name), findsOneWidget);
      }

      await tester.tap(find.byKey(const ValueKey('theme_preset_amoled_mono')));
      await tester.pump();
      expect(themePreset.value, 'amoled_mono');
      expect(isDualAccentPreset(), isTrue);

      await tester.tap(find.byKey(const ValueKey('theme_preset_obsidian_gold')));
      await tester.pump();
      expect(themePreset.value, 'obsidian_gold');
      expect(isDualAccentPreset(), isFalse);
    });

    testWidgets('DesktopTokens preserves exact OLED surface ladder for active presets', (tester) async {
      themePreset.value = 'amoled_mono';
      final noir = presetById('amoled_mono')!;
      Color? capturedLow;
      Color? capturedCard;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPresetTheme(noir),
          home: Builder(
            builder: (ctx) {
              capturedLow = DesktopTokens.solidSurfaceLow(ctx);
              capturedCard = DesktopTokens.solidSurface(ctx);
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(capturedLow, noir.surfaceLow);
      expect(capturedCard, noir.surfaceContainer);
    });

    testWidgets('DesktopSettingsView navigates Оформление -> Библиотека тем and tints active theme', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      themePreset.value = lavaGlassPresetId;
      themeAccent.value = presetById(lavaGlassPresetId)!.accentHex;
      final nav = DesktopNavController();

      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(
            presetId: themePreset.value,
            accentId: themeAccent.value,
          ),
          home: Scaffold(body: DesktopSettingsView(nav: nav)),
        ),
      );
      await tester.pumpAndSettle();

      // Root interface tab shows clean «Оформление» button, NOT the raw theme cards.
      expect(find.byKey(const Key('desktop_appearance_entry_card')), findsOneWidget);
      expect(find.byType(ThemePresetPicker), findsNothing);

      // Tap «Оформление» -> opens appearance subpage with «Библиотека тем» button & color swatches.
      await tester.tap(find.byKey(const Key('desktop_appearance_entry_card')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('desktop_theme_library_entry_card')), findsOneWidget);
      expect(find.byType(ThemePresetPicker), findsNothing);

      // Tap «Библиотека тем» -> opens full ThemePresetPicker gallery.
      await tester.tap(find.byKey(const Key('desktop_theme_library_entry_card')));
      await tester.pumpAndSettle();
      expect(find.byType(ThemePresetPicker), findsOneWidget);
      expect(find.text('Lava Graphite'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('DesktopSettingsView hides Цвета и фон on Flow Matrix and Flow Paper presets', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final presetId in [flowDarkPresetId, flowLightPresetId]) {
        themePreset.value = presetId;
        final nav = DesktopNavController();
        addTearDown(nav.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: resolveAppTheme(
              presetId: themePreset.value,
              accentId: themeAccent.value,
            ),
            home: Scaffold(body: DesktopSettingsView(nav: nav)),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('desktop_appearance_entry_card')),
          findsNothing,
          reason: 'Цвета и фон must stay hidden on $presetId',
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      }
    });
  });
}
