import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopSearchView;
import 'package:poly_music/desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/search_source_preset.dart';
import 'package:poly_music/search_source_wheel.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/web_core.dart';

class _FakePresetCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<(String query, String source)> searchCalls = [];
  Map<String, List<Track>> resultsBySource = {};
  Set<String> failingSources = {};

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
  Future<List<Track>> crateApiCoreSearchIn({
    required String query,
    required String source,
  }) async {
    searchCalls.add((query, source));
    if (failingSources.contains(source)) {
      throw Exception('provider down: $source');
    }
    return resultsBySource[source] ?? const <Track>[];
  }
}

Track _track(String source, String id, String title) => Track(
      source: source,
      id: id,
      title: title,
      artist: 'Artist $id',
      artwork: null,
      durationSec: 180.0,
      url: 'https://example.com/$source/$id',
    );

void main() {
  late _FakePresetCore fakeCore;

  setUpAll(() {
    fakeCore = _FakePresetCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    appLang.value = 'ru';
    fakeCore.settings.clear();
    fakeCore.searchCalls.clear();
    fakeCore.resultsBySource = {};
    fakeCore.failingSources = {};
    resetSearchSourcePresetForTest();
  });

  group('CustomSearchPreset model & persistence', () {
    test('defaults use Своё 1 and real supported providers', () {
      const p = CustomSearchPreset.defaults;
      expect(p.name, 'Своё 1');
      expect(p.wheelLabel, 'Своё');
      expect(p.sources, ['soundcloud', 'youtube', 'spotify']);
    });

    test('renamed preset shows custom label in wheel and sanitizes unknown ids', () {
      final p = CustomSearchPreset.fromRawJson(
        jsonEncode({
          'name': 'Инди',
          'sources': ['spotify', 'yandex', 'bandcamp', 'bandcamp', 'vk'],
        }),
      );
      expect(p.name, 'Инди');
      expect(p.wheelLabel, 'Инди');
      expect(p.sources, ['bandcamp', 'spotify']);
      expect(p.tooltipText, 'Инди · Bandcamp, Spotify');
    });

    test('empty/unknown provider list falls back safely to defaults', () {
      final p = CustomSearchPreset.fromRawJson(
        jsonEncode({'name': '', 'sources': ['yandex', 'apple']}),
      );
      expect(p.name, 'Своё 1');
      expect(p.sources, kDefaultCustomSearchSources);
    });

    test('saveCustomSearchPreset persists JSON and activates custom source', () async {
      await saveCustomSearchPreset(
        const CustomSearchPreset(
          name: 'Фонк',
          sources: ['soundcloud', 'bandcamp'],
        ),
      );
      expect(activeSearchSource.value, kCustomSearchSourceId);
      expect(fakeCore.settings[kSearchSourceLastSettingKey], 'custom');

      // Reload from scratch
      resetSearchSourcePresetForTest();
      await ensureSearchSourcePrefsLoaded();
      expect(activeSearchSource.value, 'custom');
      expect(customSearchPreset.value.name, 'Фонк');
      expect(customSearchPreset.value.sources, ['soundcloud', 'bandcamp']);
    });
  });

  group('searchWithSelectedSource & helpers', () {
    test('single provider in custom preset calls searchIn directly', () async {
      customSearchPreset.value = const CustomSearchPreset(
        name: 'BC only',
        sources: ['bandcamp'],
      );
      fakeCore.resultsBySource = {
        'bandcamp': [_track('bandcamp', '1', 'Tape')],
      };
      final res = await searchWithSelectedSource(query: 'lofi', source: 'custom');
      expect(fakeCore.searchCalls, [('lofi', 'bandcamp')]);
      expect(res.map((t) => t.id).toList(), ['1']);
    });

    test('all 4 providers in custom preset delegates to source=all', () async {
      customSearchPreset.value = const CustomSearchPreset(
        name: 'All 4',
        sources: ['soundcloud', 'youtube', 'bandcamp', 'spotify'],
      );
      fakeCore.resultsBySource = {
        'all': [_track('soundcloud', '1', 'A')],
      };
      final res = await searchWithSelectedSource(query: 'rock', source: 'custom');
      expect(fakeCore.searchCalls, [('rock', 'all')]);
      expect(res.length, 1);
    });

    test('subset interleaves round-robin, deduplicates, and tolerates partial failure', () async {
      customSearchPreset.value = const CustomSearchPreset(
        name: 'Mix',
        sources: ['soundcloud', 'youtube', 'bandcamp'],
      );
      fakeCore.resultsBySource = {
        'soundcloud': [_track('soundcloud', '1', 'SC1'), _track('soundcloud', '2', 'SC2')],
        'bandcamp': [_track('bandcamp', '1', 'BC1'), _track('soundcloud', '1', 'SC1 dup')],
      };
      fakeCore.failingSources = {'youtube'};

      final res = await searchWithSelectedSource(query: 'synth', source: 'custom');
      expect(
        res.map((t) => '${t.source}:${t.id}').toList(),
        ['soundcloud:1', 'bandcamp:1', 'soundcloud:2'],
      );
    });

    test('throws if every selected provider fails', () async {
      customSearchPreset.value = const CustomSearchPreset(
        name: 'Fail',
        sources: ['soundcloud', 'bandcamp'],
      );
      fakeCore.failingSources = {'soundcloud', 'bandcamp'};
      expect(
        () => searchWithSelectedSource(query: 'boom', source: 'custom'),
        throwsException,
      );
    });

    test('resolveQuickSearchSources and artistSearchOrderForSource follow preset', () {
      customSearchPreset.value = const CustomSearchPreset(
        name: 'Custom',
        sources: ['bandcamp', 'spotify'],
      );
      expect(
        resolveQuickSearchSources('custom', includeSpotify: false),
        ['bandcamp'],
      );
      expect(
        resolveQuickSearchSources('custom', includeSpotify: true),
        ['bandcamp', 'spotify'],
      );
      expect(artistSearchOrderForSource('custom'), ['spotify']);
    });
  });

  group('Wheel picker & preset editor UI', () {
    testWidgets('mobile wheel shows Своё + Настроить and opens bottom sheet', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      String selected = 'custom';
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topRight,
              child: Padding(
                padding: const EdgeInsets.only(top: 80, right: 16),
                child: StatefulBuilder(
                  builder: (ctx, setState) => SearchSourceWheelPicker(
                    selectedId: selected,
                    inlineIconOnly: true,
                    enableCustomPreset: true,
                    customLabel: customSearchPreset.value.wheelLabel,
                    customTooltip: customSearchPreset.value.tooltipText,
                    onConfigureCustom: () => showCustomSearchPresetSheet(ctx),
                    onSelected: (id) => setState(() => selected = id),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Open the wheel
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(find.text('Bandcamp'), findsOneWidget);
      expect(find.text('Spotify'), findsOneWidget);
      expect(find.text('Своё'), findsOneWidget);
      expect(find.text('Настроить'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Tap Настроить -> opens bottom sheet «Свой пресет»
      await tester.tap(find.text('Настроить'));
      await tester.pumpAndSettle();

      expect(find.text('Свой пресет'), findsOneWidget);
      expect(find.text('Название:'), findsOneWidget);
      expect(find.text('Искать треки в выбранных сервисах:'), findsOneWidget);
      expect(find.text('SoundCloud'), findsOneWidget);
      expect(find.text('YouTube'), findsOneWidget);
      expect(find.text('Bandcamp'), findsOneWidget);
      expect(find.text('Spotify'), findsOneWidget);
      expect(find.text('Сохранить'), findsOneWidget);
      expect(find.text('Отмена'), findsOneWidget);

      // Uncheck all 3 default providers -> Save disabled with inline warning
      await tester.tap(find.text('SoundCloud'));
      await tester.tap(find.text('YouTube'));
      await tester.tap(find.text('Spotify'));
      await tester.pump();
      expect(find.text('Выберите хотя бы один сервис'), findsOneWidget);
      final saveBtnDisabled = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Сохранить'),
      );
      expect(saveBtnDisabled.onPressed, isNull);

      // Select Bandcamp & SoundCloud, rename to «Инди», and save
      await tester.tap(find.text('SoundCloud'));
      await tester.tap(find.text('Bandcamp'));
      await tester.enterText(find.byType(TextField), 'Инди');
      await tester.pump();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();

      expect(find.text('Свой пресет'), findsNothing);
      expect(customSearchPreset.value.name, 'Инди');
      expect(customSearchPreset.value.sources, ['soundcloud', 'bandcamp']);
      expect(activeSearchSource.value, 'custom');
    });

    testWidgets('desktop viewport opens centered dialog in dark theme without overflow', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showCustomSearchPresetSheet(ctx),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('Свой пресет'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(find.text('Свой пресет'), findsNothing);
    });

    testWidgets('wheel picker with enableCustomPreset=false hides Своё', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SearchSourceWheelPicker(
                selectedId: 'soundcloud',
                onSelected: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.text('Своё'), findsNothing);
      expect(find.text('Настроить'), findsNothing);
    });

    testWidgets('English locale renders Custom / Custom 1 / Configure / Save / Cancel', (tester) async {
      appLang.value = 'en';
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      expect(CustomSearchPreset.defaults.wheelLabel, 'Custom');
      expect(CustomSearchPreset.defaults.displayName, 'Custom 1');
      expect(
        CustomSearchPreset.defaults.tooltipText,
        'Custom 1 · SoundCloud, YouTube, Spotify',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => SearchSourceWheelPicker(
                  selectedId: 'custom',
                  enableCustomPreset: true,
                  customLabel: customSearchPreset.value.wheelLabel,
                  customTooltip: customSearchPreset.value.tooltipText,
                  onConfigureCustom: () => showCustomSearchPresetSheet(ctx),
                  onSelected: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(find.text('Configure'), findsOneWidget);
      await tester.tap(find.text('Configure'));
      await tester.pumpAndSettle();

      expect(find.text('Custom preset'), findsOneWidget);
      expect(find.text('Name:'), findsOneWidget);
      expect(find.text('Search tracks in selected services:'), findsOneWidget);
      expect(find.text('Save'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller?.text,
        'Custom 1',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('compact 360px phone handles long 24-char preset in Flow Paper light and Flow Matrix dark without overflow', (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      customSearchPreset.value = const CustomSearchPreset(
        name: 'Очень длинное название 24',
        sources: ['soundcloud', 'bandcamp'],
      );

      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: isDark
                ? ThemeData.dark(useMaterial3: true).copyWith(
                    scaffoldBackgroundColor: const Color(0xFF000000),
                  )
                : ThemeData.light(useMaterial3: true).copyWith(
                    scaffoldBackgroundColor: const Color(0xFFF4F3EE),
                  ),
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.fromLTRB(16, 48, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Expanded(child: SizedBox(height: 44)),
                        const SizedBox(width: 8),
                        Builder(
                          builder: (ctx) => SearchSourceWheelPicker(
                            key: ValueKey('inline_$isDark'),
                            selectedId: 'custom',
                            compact: true,
                            inlineIconOnly: true,
                            enableCustomPreset: true,
                            customLabel: customSearchPreset.value.wheelLabel,
                            customTooltip: customSearchPreset.value.tooltipText,
                            onConfigureCustom: () =>
                                showCustomSearchPresetSheet(ctx),
                            onSelected: (_) {},
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Builder(
                        builder: (ctx) => SearchSourceWheelPicker(
                          key: ValueKey('pill_$isDark'),
                          selectedId: 'custom',
                          compact: true,
                          enableCustomPreset: true,
                          resultCount: 42,
                          customLabel: customSearchPreset.value.wheelLabel,
                          customTooltip: customSearchPreset.value.tooltipText,
                          onConfigureCustom: () =>
                              showCustomSearchPresetSheet(ctx),
                          onSelected: (_) {},
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        // Open inline wheel -> long name ellipsizes while «Настроить» stays crisp
        await tester.tap(find.byKey(ValueKey('inline_$isDark')));
        for (var i = 0; i < 45; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(find.text('Настроить'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Tap Настроить -> bottom sheet renders cleanly on 360px
        await tester.tap(find.text('Настроить'));
        await tester.pumpAndSettle();
        expect(find.text('Свой пресет'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('Отмена'));
        await tester.pumpAndSettle();
      }
    });

    testWidgets('desktop wheel & dialog support keyboard ArrowUp/ArrowDown, Enter, and Escape', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      String selected = 'spotify';
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: StatefulBuilder(
                builder: (ctx, setState) => SearchSourceWheelPicker(
                  selectedId: selected,
                  enableCustomPreset: true,
                  customLabel: customSearchPreset.value.wheelLabel,
                  customTooltip: customSearchPreset.value.tooltipText,
                  onConfigureCustom: () => showCustomSearchPresetSheet(ctx),
                  onSelected: (id) => setState(() => selected = id),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Open wheel on 'spotify', press ArrowDown -> selects 'custom'
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      for (var i = 0; i < 35; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(selected, 'custom');
      expect(find.text('Настроить'), findsOneWidget);

      // Press Enter -> commits and closes wheel
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.text('Настроить'), findsNothing);

      // Re-open wheel, tap Настроить -> press Escape to cancel dialog
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.tap(find.text('Настроить'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'Отменить');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Свой пресет'), findsNothing);
      expect(customSearchPreset.value.name, 'Своё 1');

      // Open dialog again, toggle Bandcamp, press Enter -> saves & persists
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.tap(find.text('Настроить'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bandcamp'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Свой пресет'), findsNothing);
      expect(
        customSearchPreset.value.sources,
        ['soundcloud', 'youtube', 'bandcamp', 'spotify'],
      );

      // Open dialog again, focus TextField and submit via Enter -> must pop
      // ONLY the dialog (never double-popping the underlying route!)
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.tap(find.text('Настроить'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'Клавиатура');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.text('Свой пресет'), findsNothing);
      expect(find.byType(SearchSourceWheelPicker), findsOneWidget);
      expect(customSearchPreset.value.name, 'Клавиатура');
      expect(tester.takeException(), isNull);
    });

    testWidgets('DesktopSearchView loads persisted custom preset before cold search and re-runs immediately on save', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // Persist custom preset in fake KV store BEFORE prefs are loaded
      fakeCore.settings[kSearchCustomPresetSettingKey] = jsonEncode({
        'name': 'Андер',
        'sources': ['bandcamp', 'spotify'],
      });
      fakeCore.settings[kSearchSourceLastSettingKey] = 'custom';
      fakeCore.resultsBySource = {
        'bandcamp': [_track('bandcamp', 'bc1', 'Tape Echo')],
        'spotify': [_track('spotify', 'sp1', 'Night Drive')],
        'soundcloud': [_track('soundcloud', 'sc1', 'Cloud Beat')],
      };
      resetSearchSourcePresetForTest(); // simulate cold restart

      final nav = DesktopNavController();
      addTearDown(nav.dispose);
      nav.setSearchQuery('synth');

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: DesktopNavScope(
            nav: nav,
            child: Scaffold(
              body: DesktopSearchView(
                nav: nav,
                submitSeq: 1,
                onClearSearch: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Cold start waited for persisted custom preset instead of querying 'all'!
      expect(
        fakeCore.searchCalls.where((c) => c.$1 == 'synth').map((c) => c.$2).toSet(),
        {'bandcamp', 'spotify'},
      );
      expect(find.text('Андер'), findsOneWidget);

      // Edit preset via wheel -> switch to SoundCloud only -> saves & re-runs immediately
      fakeCore.searchCalls.clear();
      await tester.tap(find.byType(SearchSourceWheelPicker));
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.tap(find.text('Настроить'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Bandcamp'));
      await tester.tap(find.text('Spotify'));
      await tester.tap(find.text('SoundCloud'));
      await tester.enterText(find.byType(TextField), 'Только SC');
      await tester.pump();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();

      expect(
        fakeCore.searchCalls.where((c) => c.$1 == 'synth').toList(),
        [('synth', 'soundcloud')],
      );
      expect(find.text('Только SC'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
