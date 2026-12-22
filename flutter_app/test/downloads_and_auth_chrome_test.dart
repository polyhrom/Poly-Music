import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:poly_music/auth_page.dart';
import 'package:poly_music/avatar.dart' show PolyStarburstMark;
import 'package:poly_music/desktop/desktop_window_chrome.dart';
import 'package:poly_music/downloads_page.dart'
    show AutoDownloadControlPanel, DesktopDownloadsView, DownloadsPage;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/import_page.dart'
    show ImportPage, kAppleMusicBrandColor;
import 'package:poly_music/music_folder_io.dart';
import 'package:poly_music/offline_manager.dart' show OfflineManager;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/library.dart' show PlaylistInfo;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart'
    show
        defaultThemePresetId,
        flowDarkPresetId,
        flowLightPresetId,
        themePreset;
import 'package:poly_music/web_core.dart';

class _FakePathProviderPlatform extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProviderPlatform(this.basePath);

  final String basePath;

  @override
  Future<String?> getTemporaryPath() async => basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;

  @override
  Future<String?> getLibraryPath() async => basePath;

  @override
  Future<String?> getApplicationDocumentsPath() async => basePath;

  @override
  Future<String?> getApplicationCachePath() async => basePath;

  @override
  Future<String?> getDownloadsPath() async => basePath;
}

class _FakeDownloadsAndImportCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<Track> downloadedTracks = [];
  double downloadsMb = 5.5;
  double cacheMb = 254.0;
  int clearCacheCalls = 0;

  void reset() {
    settings.clear();
    downloadedTracks.clear();
    downloadsMb = 5.5;
    cacheMb = 254.0;
    clearCacheCalls = 0;
  }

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
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [];

  @override
  Future<String> crateApiLibraryDownloadsExport() async {
    final buf = StringBuffer();
    for (final t in downloadedTracks) {
      buf.writeln(
        '${t.source}\x1f${t.id}\x1f${t.title}\x1f${t.artist}\x1f${t.artwork ?? ''}\x1f${t.durationSec}',
      );
    }
    return buf.toString();
  }

  @override
  Future<Track> crateApiCoreTrackFromLink({
    required String source,
    required String id,
    required String title,
    required String artist,
    String? artwork,
  }) async =>
      Track(
        source: source,
        id: id,
        title: title,
        artist: artist,
        artwork: artwork,
        durationSec: 195,
        url: 'https://example.com/$source/$id',
      );

  @override
  Future<(int, double)> crateApiCoreDownloadsSize() async =>
      (downloadedTracks.length, downloadsMb);

  @override
  Future<(int, double)> crateApiCoreCacheSize() async =>
      (cacheMb > 0 ? 12 : 0, cacheMb);

  @override
  Future<void> crateApiCoreClearCache() async {
    clearCacheCalls++;
    cacheMb = 0.0;
  }
}

Track _dlTrack(String id, String title, String artist) => Track(
      source: 'soundcloud',
      id: id,
      title: title,
      artist: artist,
      artwork: null,
      durationSec: 195,
      url: 'https://example.com/soundcloud/$id',
    );

void main() {
  late _FakeDownloadsAndImportCore fakeCore;
  late PathProviderPlatform origPathProvider;
  Directory? tempDir;

  setUpAll(() {
    origPathProvider = PathProviderPlatform.instance;
    fakeCore = _FakeDownloadsAndImportCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('poly_dl_test_');
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir!.path);
    fakeCore.reset();
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
    OfflineManager.instance.resetForTests();
  });

  tearDown(() {
    PathProviderPlatform.instance = origPathProvider;
    try {
      tempDir?.deleteSync(recursive: true);
    } catch (_) {}
    tempDir = null;
  });

  group('music_folder_io helpers', () {
    test('offlineHexKey and decodeOfflineHexKey round-trip losslessly', () {
      expect(offlineHexKey('yt', 'ab'), '79743a6162');
      final dec = decodeOfflineHexKey(offlineHexKey('youtube', 'dQw4w9WgXcQ'));
      expect(dec, isNotNull);
      expect(dec!.source, 'youtube');
      expect(dec.id, 'dQw4w9WgXcQ');
      expect(decodeOfflineHexKey('not_hex!'), isNull);
    });

    test('detectAudioExtension identifies container headers accurately', () {
      expect(detectAudioExtension([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70]), 'm4a');
      expect(detectAudioExtension([0x49, 0x44, 0x33, 0x04, 0x00]), 'mp3');
      expect(detectAudioExtension([0xFF, 0xFB, 0x90, 0x00]), 'mp3');
      expect(detectAudioExtension([0x4F, 0x67, 0x67, 0x53, 0x00]), 'ogg');
      expect(detectAudioExtension([0x66, 0x4C, 0x61, 0x43, 0x00]), 'flac');
      expect(detectAudioExtension([0x1A, 0x45, 0xDF, 0xA3, 0x93]), 'webm');
      expect(detectAudioExtension([0x52, 0x49, 0x46, 0x46, 0x00]), 'wav');
      expect(detectAudioExtension([0x01, 0x02, 0x03]), 'm4a');
    });

    test('buildSafeTrackFilename sanitizes illegal characters and reserved names', () {
      expect(
        buildSafeTrackFilename(
          artist: 'AC/DC: Live?',
          title: 'Back * In "Black" <HD>',
          ext: 'mp3',
        ),
        'AC DC Live - Back In Black HD.mp3',
      );
      expect(
        buildSafeTrackFilename(artist: '', title: 'CON', ext: 'm4a'),
        'CON_track.m4a',
      );
      final longName = buildSafeTrackFilename(
        artist: 'Artist',
        title: 'A' * 200,
        ext: 'm4a',
      );
      expect(longName.length, lessThanOrEqualTo(114));
      expect(longName.endsWith('.m4a'), isTrue);
    });
  });

  group('DesktopWindowFrame on AuthPage', () {
    testWidgets(
      'renders minimize, maximize, and close buttons on Windows and invokes poly/windows channel',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final calls = <String>[];
        const ch = MethodChannel('poly/windows');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
          calls.add(call.method);
          return null;
        });
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
        });

        await tester.pumpWidget(const MaterialApp(home: AuthPage()));
        await tester.pump();

        expect(find.byType(DesktopWindowFrame), findsOneWidget);
        expect(find.byType(DesktopWindowControls), findsOneWidget);
        expect(find.byType(PolyStarburstMark), findsOneWidget);
        expect(find.byIcon(Icons.horizontal_rule_rounded), findsOneWidget);
        expect(find.byIcon(Icons.crop_square_rounded), findsOneWidget);
        expect(find.byIcon(Icons.close_rounded), findsOneWidget);

        await tester.tap(find.byIcon(Icons.horizontal_rule_rounded));
        await tester.tap(find.byIcon(Icons.crop_square_rounded));
        await tester.tap(find.byIcon(Icons.close_rounded));
        await tester.pump();

        expect(calls, containsAll(['minimizeWindow', 'toggleMaximizeWindow', 'quitApp']));
      },
    );
  });

  group('Downloads Flow Matrix & Flow Paper redesign (Desktop & Mobile)', () {
    testWidgets(
      'DesktopDownloadsView renders unboxed Flow Matrix header, 4px monochrome storage bar, and hairline buttons',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        themePreset.value = flowDarkPresetId;
        fakeCore.downloadedTracks.addAll([
          _dlTrack('t1', 'Midnight Echo', 'Poly Artist'),
          _dlTrack('t2', 'Paper Skies', 'Flow Band'),
        ]);
        final offDir = Directory('${tempDir!.path}${Platform.pathSeparator}offline')
          ..createSync(recursive: true);
        File('${offDir.path}${Platform.pathSeparator}${offlineHexKey('soundcloud', 't1')}.audio')
            .writeAsBytesSync(const [0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const Scaffold(
              backgroundColor: Color(0xFF000000),
              body: DesktopDownloadsView(),
            ),
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('flow_desktop_downloads_header')), findsOneWidget);
        expect(find.text('ОФЛАЙН-МЕДИАТЕКА · ФОРМАТ MP3'), findsOneWidget);
        expect(find.text('Скачанное'), findsOneWidget);
        expect(find.text('2 трека'), findsOneWidget);
        expect(find.byKey(const ValueKey('flow_downloads_play_btn')), findsOneWidget);
        expect(find.text('Слушать'), findsOneWidget);
        expect(find.byKey(const ValueKey('flow_downloads_shuffle_btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('flow_downloads_folder_btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('flow_downloads_redownload_btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('flow_downloads_clear_btn')), findsOneWidget);

        // Storage bar is 4px tall and strictly monochrome (white & muted white).
        final trackBox = tester.widget<Container>(
          find.byKey(const ValueKey('flow_storage_bar_track')),
        );
        expect(trackBox.constraints?.maxHeight, 4.0);
        final dlSeg = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('flow_storage_bar_dl_segment')),
        );
        final cacheSeg = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('flow_storage_bar_cache_segment')),
        );
        expect(dlSeg.color, const Color(0xFFFFFFFF));
        expect(cacheSeg.color, Colors.white.withValues(alpha: 0.34));

        expect(find.text('Скачано: 5,5 МБ'), findsOneWidget);
        expect(find.text('Кеш: 254 МБ'), findsOneWidget);
        expect(find.byKey(const ValueKey('flow_downloads_clear_cache')), findsOneWidget);
        expect(find.text('Очистить кеш'), findsOneWidget);
        expect(find.byType(AutoDownloadControlPanel), findsOneWidget);
        expect(find.text('Midnight Echo'), findsOneWidget);
        expect(find.text('Paper Skies'), findsOneWidget);

        // Tap quick clear-cache link and confirm clearing cache.
        await tester.tap(find.byKey(const ValueKey('flow_downloads_clear_cache')));
        await tester.pumpAndSettle();
        expect(find.text('Очистить кеш?'), findsOneWidget);
        await tester.tap(find.text('Да'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pumpAndSettle();
        expect(fakeCore.clearCacheCalls, 1);
        expect(find.text('Кеш: 0,0 МБ'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'DesktopDownloadsView renders Flow Paper (light) in EN with charcoal monochrome bar',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        themePreset.value = flowLightPresetId;
        appLang.value = 'en';
        fakeCore.downloadedTracks.add(_dlTrack('t1', 'Daylight', 'Artist'));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.light(useMaterial3: true),
            home: const Scaffold(
              backgroundColor: Color(0xFFF4F3EE),
              body: DesktopDownloadsView(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('OFFLINE LIBRARY ·'), findsOneWidget);
        expect(find.text('Downloaded'), findsOneWidget);
        expect(find.text('1 track'), findsOneWidget);
        expect(find.text('Play'), findsOneWidget);
        expect(find.text('Clear cache'), findsOneWidget);

        final dlSeg = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('flow_storage_bar_dl_segment')),
        );
        final cacheSeg = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('flow_storage_bar_cache_segment')),
        );
        expect(dlSeg.color, const Color(0xFF141416));
        expect(cacheSeg.color, const Color(0xFF141416).withValues(alpha: 0.28));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'DownloadsPage on Mobile Android renders unboxed Flow editorial header and monochrome bar (Dark & Light)',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        themePreset.value = flowDarkPresetId;
        fakeCore.downloadedTracks.addAll([
          _dlTrack('m1', 'Mobile Track', 'Artist'),
          _dlTrack('m2', 'Offline Tune', 'Band'),
        ]);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const DownloadsPage(),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('flow_mobile_downloads_header')), findsOneWidget);
        expect(find.textContaining('ОФЛАЙН-МЕДИАТЕКА · ФОРМАТ'), findsOneWidget);
        expect(find.text('Скачанное'), findsOneWidget);
        expect(find.text('2 трека'), findsOneWidget);
        expect(find.byKey(const ValueKey('flow_downloads_play_btn')), findsOneWidget);
        expect(find.byType(AutoDownloadControlPanel), findsOneWidget);

        final cacheSegDark = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('flow_storage_bar_cache_segment')),
        );
        expect(cacheSegDark.color, Colors.white.withValues(alpha: 0.34));

        // Switch to Flow Paper (light)
        themePreset.value = flowLightPresetId;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.light(useMaterial3: true),
            home: const DownloadsPage(),
          ),
        );
        await tester.pumpAndSettle();

        final cacheSegLight = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('flow_storage_bar_cache_segment')),
        );
        expect(cacheSegLight.color, const Color(0xFF141416).withValues(alpha: 0.28));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'DesktopDownloadsView preserves legacy non-Flow fallback cleanly',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        themePreset.value = defaultThemePresetId;
        fakeCore.downloadedTracks.add(_dlTrack('l1', 'Legacy Track', 'Artist'));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const Scaffold(body: DesktopDownloadsView()),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('flow_desktop_downloads_header')), findsNothing);
        expect(find.textContaining('Скачанное · 1 трек'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('ImportPage service brand icons visual consistency', () {
    testWidgets(
      'All 6 service tabs render crisp vector glyphs with uniform monochrome treatment (no screaming red Apple outlier)',
      (tester) async {
        themePreset.value = flowDarkPresetId;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const ImportPage(),
          ),
        );
        await tester.pumpAndSettle();

        const ids = ['vk', 'yandex', 'spotify', 'apple', 'youtube', 'soundcloud'];
        for (final id in ids) {
          expect(
            find.byKey(ValueKey('service_brand_glyph_$id')),
            findsOneWidget,
            reason: 'Expected custom vector glyph for $id',
          );
        }

        // Select Spotify so Apple Music is inactive; verify no widget paints Apple red.
        await tester.tap(find.byKey(const ValueKey('import_source_tab_spotify')));
        await tester.pumpAndSettle();

        final appleTabText = tester.widget<Text>(
          find.descendant(
            of: find.byKey(const ValueKey('import_source_tab_apple')),
            matching: find.text('Apple Music'),
          ),
        );
        final ytTabText = tester.widget<Text>(
          find.descendant(
            of: find.byKey(const ValueKey('import_source_tab_youtube')),
            matching: find.text('YouTube'),
          ),
        );
        expect(appleTabText.style?.color, equals(ytTabText.style?.color));
        expect(appleTabText.style?.color, isNot(equals(kAppleMusicBrandColor)));

        // Verify CustomPaint inside every tab uses monochrome ink, never red.
        for (final id in ids) {
          final paint = tester.widget<CustomPaint>(
            find.descendant(
              of: find.byKey(ValueKey('service_brand_glyph_$id')),
              matching: find.byType(CustomPaint),
            ),
          );
          expect(paint.painter, isNotNull);
        }

        // Verify Desktop modal viewport renders all 6 monochrome brand tabs cleanly too.
        tester.view.physicalSize = const Size(1100, 760);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.light(useMaterial3: true),
            home: const ImportPage(),
          ),
        );
        await tester.pumpAndSettle();
        for (final id in ids) {
          expect(
            find.byKey(ValueKey('service_brand_glyph_$id')),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
      },
    );
  });
}
