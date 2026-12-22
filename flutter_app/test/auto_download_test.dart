import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/downloads_page.dart'
    show AutoDownloadControlPanel, AutoDownloadPlaque, AutoDownloadPlaqueScope;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/library_page.dart' show playlistsVersion;
import 'package:poly_music/offline_manager.dart' show OfflineManager;
import 'package:poly_music/player_extras.dart' show favoritesVersion;
import 'package:poly_music/settings_page.dart' show StorageSettingsPage;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/library.dart' show PlaylistInfo;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart'
    show flowDarkPresetId, flowLightPresetId, themePreset;
import 'package:poly_music/web_core.dart';

class _FakeAutoDownloadCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<Track> rawFavorites = [];
  final List<PlaylistInfo> storedPlaylists = [];
  final Map<String, Track> downloadedByKey = {};
  final List<String> downloadCalls = [];

  void resetState() {
    settings.clear();
    rawFavorites.clear();
    storedPlaylists.clear();
    downloadedByKey.clear();
    downloadCalls.clear();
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
  Future<List<Track>> crateApiLibraryFavorites() async =>
      List<Track>.of(rawFavorites);

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(storedPlaylists);

  @override
  Future<String> crateApiLibraryDownloadsExport() async {
    final buf = StringBuffer();
    for (final t in downloadedByKey.values) {
      buf.writeln(
        '${t.source}\x1f${t.id}\x1f${t.title}\x1f${t.artist}\x1f${t.artwork ?? ''}\x1f${t.durationSec}',
      );
    }
    return buf.toString();
  }

  @override
  Future<void> crateApiCoreDownload({
    required String source,
    required String id,
  }) async {
    final key = '$source:$id';
    downloadCalls.add(key);
    downloadedByKey.putIfAbsent(
      key,
      () => Track(
        source: source,
        id: id,
        title: id,
        artist: 'Artist',
        artwork: null,
        durationSec: 180,
        url: 'https://example.com/$source/$id',
      ),
    );
  }

  @override
  Future<void> crateApiLibraryRememberDownload({required Track track}) async {
    downloadedByKey['${track.source}:${track.id}'] = track;
  }

  @override
  Future<bool> crateApiCoreIsDownloaded({
    required String source,
    required String id,
  }) async =>
      downloadedByKey.containsKey('$source:$id');

  @override
  Future<(int, double)> crateApiCoreDownloadsSize() async =>
      (downloadedByKey.length, downloadedByKey.length * 3.5);

  @override
  Future<(int, double)> crateApiCoreCacheSize() async => (0, 0.0);
}

Track _track(String source, String id, {String title = 'Song'}) => Track(
      source: source,
      id: id,
      title: title,
      artist: 'Artist',
      artwork: null,
      durationSec: 200,
      url: 'https://example.com/$source/$id',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeAutoDownloadCore fakeCore;

  setUpAll(() {
    fakeCore = _FakeAutoDownloadCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.resetState();
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
    OfflineManager.instance.resetForTests();
    OfflineManager.instance.autoDebounceDuration =
        const Duration(milliseconds: 25);
    OfflineManager.instance.startupSyncDelay = const Duration(milliseconds: 50);
  });

  tearDown(() {
    OfflineManager.instance.resetForTests();
  });

  group('OfflineManager auto-download persistence & network policy', () {
    test('persists autoOfflineFavs, autoOfflinePlaylists, and autoOfflineWifiOnly', () async {
      final mgr = OfflineManager.instance;
      expect(mgr.autoOfflineFavs.value, isFalse);
      expect(mgr.autoOfflinePlaylists.value, isFalse);
      expect(mgr.autoOfflineWifiOnly.value, isFalse);

      await mgr.setAutoOfflineFavs(true);
      await mgr.setAutoOfflinePlaylists(true);
      await mgr.setAutoOfflineWifiOnly(true);

      expect(fakeCore.settings[OfflineManager.autoFavSettingKey], '1');
      expect(fakeCore.settings[OfflineManager.autoPlaylistsSettingKey], '1');
      expect(fakeCore.settings[OfflineManager.autoWifiOnlySettingKey], '1');

      // Re-initialize from persisted settings (simulating cold restart).
      mgr.resetForTests();
      mgr.startupSyncDelay = const Duration(hours: 1);
      await mgr.init();

      expect(mgr.autoOfflineFavs.value, isTrue);
      expect(mgr.autoOfflinePlaylists.value, isTrue);
      expect(mgr.autoOfflineWifiOnly.value, isTrue);

      // Flipping back to false persists '0'.
      await mgr.setAutoOfflineFavs(false);
      await mgr.setAutoOfflinePlaylists(false);
      await mgr.setAutoOfflineWifiOnly(false);
      expect(fakeCore.settings[OfflineManager.autoFavSettingKey], '0');
      expect(fakeCore.settings[OfflineManager.autoPlaylistsSettingKey], '0');
      expect(fakeCore.settings[OfflineManager.autoWifiOnlySettingKey], '0');
    });

    test('defaults autoOfflineWifiOnly to false when unset', () async {
      final mgr = OfflineManager.instance;
      mgr.startupSyncDelay = const Duration(hours: 1);
      await mgr.init();
      expect(mgr.autoOfflineWifiOnly.value, isFalse);
      mgr.unmeteredWifiOverride = () async => false;
      expect(await mgr.canAutoDownloadNow(), isTrue);
    });
  });

  group('OfflineManager auto-download triggers, deduplication & gating', () {
    test('no-op when both auto-download toggles are OFF', () async {
      final mgr = OfflineManager.instance;
      mgr.startupSyncDelay = const Duration(hours: 1);
      await mgr.init();

      final t1 = _track('soundcloud', 'sc_off_1');
      final t2 = _track('youtube', 'yt_off_2');
      fakeCore.rawFavorites.add(t1);
      fakeCore.storedPlaylists.add(
        PlaylistInfo(id: 'pl1', name: 'Chill', tracks: [t2]),
      );

      await mgr.onTrackAddedToFavorites(t1);
      await mgr.onTrackAddedToPlaylist(t2, playlistName: 'Chill');
      favoritesVersion.value++;
      playlistsVersion.value++;
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(fakeCore.downloadCalls, isEmpty);
    });

    test('downloads on favorite add when autoOfflineFavs is ON, skips local & already-downloaded', () async {
      final mgr = OfflineManager.instance;
      mgr.unmeteredWifiOverride = () async => false; // mobile data allowed when wifiOnly == false
      await mgr.setAutoOfflineFavs(true);

      final already = _track('soundcloud', 'sc_already');
      fakeCore.downloadedByKey['soundcloud:sc_already'] = already;
      final localTrack = _track('local', 'local_1');
      final fresh = _track('youtube', 'yt_fresh_fav');

      await mgr.onTrackAddedToFavorites(already);
      await mgr.onTrackAddedToFavorites(localTrack);
      await mgr.onTrackAddedToFavorites(fresh);

      expect(fakeCore.downloadCalls, ['youtube:yt_fresh_fav']);
      // Calling again for same track is deduplicated via updated cache.
      await mgr.onTrackAddedToFavorites(fresh);
      expect(fakeCore.downloadCalls, ['youtube:yt_fresh_fav']);
    });

    test('downloads on playlist add when autoOfflinePlaylists is ON, skips local & already-downloaded', () async {
      final mgr = OfflineManager.instance;
      mgr.unmeteredWifiOverride = () async => false;
      await mgr.setAutoOfflinePlaylists(true);

      final already = _track('youtube', 'yt_done');
      fakeCore.downloadedByKey['youtube:yt_done'] = already;
      final localTrack = _track('local', 'local_pl');
      final t1 = _track('soundcloud', 'sc_pl_1');
      final t2 = _track('youtube', 'yt_pl_2');

      await mgr.onTrackAddedToPlaylist(t1, playlistName: 'Road');
      await mgr.onTracksAddedToPlaylist(
        [already, localTrack, t2],
        playlistName: 'Road',
      );

      expect(fakeCore.downloadCalls, ['soundcloud:sc_pl_1', 'youtube:yt_pl_2']);
    });

    test('favoritesVersion & playlistsVersion listeners trigger debounced syncs', () async {
      final mgr = OfflineManager.instance;
      mgr.startupSyncDelay = const Duration(hours: 1);
      mgr.unmeteredWifiOverride = () async => true;
      await mgr.init();
      await mgr.setAutoOfflineFavs(true);
      await mgr.setAutoOfflinePlaylists(true);

      fakeCore.rawFavorites.add(_track('soundcloud', 'fav_v1'));
      favoritesVersion.value++;
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(fakeCore.downloadCalls, contains('soundcloud:fav_v1'));

      fakeCore.storedPlaylists.add(
        PlaylistInfo(
          id: 'p_sync',
          name: 'Night',
          tracks: [
            _track('youtube', 'pl_v1'),
            _track('local', 'skip_local'),
          ],
        ),
      );
      playlistsVersion.value++;
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(fakeCore.downloadCalls, contains('youtube:pl_v1'));
      expect(fakeCore.downloadCalls, isNot(contains('local:skip_local')));
    });

    test('Wi-Fi-only gating blocks mobile data and resumes on Wi-Fi or when disabled', () async {
      final mgr = OfflineManager.instance;
      var onWifi = false;
      mgr.unmeteredWifiOverride = () async => onWifi;

      await mgr.setAutoOfflineWifiOnly(true);
      await mgr.setAutoOfflineFavs(true);
      await mgr.setAutoOfflinePlaylists(true);

      final favTrack = _track('soundcloud', 'wifi_fav');
      final plTrack = _track('youtube', 'wifi_pl');
      fakeCore.rawFavorites.add(favTrack);
      fakeCore.storedPlaylists.add(
        PlaylistInfo(id: 'pw', name: 'WifiMix', tracks: [plTrack]),
      );

      // Blocked while on mobile data with Wi-Fi-only enabled.
      await mgr.onTrackAddedToFavorites(favTrack);
      await mgr.onTrackAddedToPlaylist(plTrack, playlistName: 'WifiMix');
      await mgr.syncAutoOfflineFavorites();
      await mgr.syncAutoOfflinePlaylists();
      expect(fakeCore.downloadCalls, isEmpty);

      // Allowed once connected to unmetered Wi-Fi.
      onWifi = true;
      await mgr.onTrackAddedToFavorites(favTrack);
      expect(fakeCore.downloadCalls, ['soundcloud:wifi_fav']);

      // Back to mobile data, disabling Wi-Fi-only resumes playlist sync.
      onWifi = false;
      await mgr.setAutoOfflineWifiOnly(false);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(fakeCore.downloadCalls, contains('youtube:wifi_pl'));
    });

    test('resetForAccountSwitch cancels pending debounced auto-downloads', () async {
      final mgr = OfflineManager.instance;
      mgr.startupSyncDelay = const Duration(hours: 1);
      mgr.autoDebounceDuration = const Duration(milliseconds: 60);
      await mgr.init();
      await mgr.setAutoOfflineFavs(true);
      await mgr.setAutoOfflinePlaylists(true);

      fakeCore.rawFavorites.add(_track('soundcloud', 'pending_fav'));
      fakeCore.storedPlaylists.add(
        PlaylistInfo(id: 'p_cancel', name: 'CancelMe', tracks: [_track('youtube', 'pending_pl')]),
      );
      favoritesVersion.value++;
      playlistsVersion.value++;

      mgr.resetForAccountSwitch();
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(fakeCore.downloadCalls, isEmpty);
    });
  });

  group('Auto-download UI plaques & settings controls', () {
    testWidgets('AutoDownloadPlaque renders & toggles cleanly in Flow Matrix (dark)', (tester) async {
      themePreset.value = flowDarkPresetId;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const Scaffold(
            backgroundColor: Color(0xFF000000),
            body: Padding(
              padding: EdgeInsets.all(16),
              child: Column(
                children: [
                  AutoDownloadPlaque(scope: AutoDownloadPlaqueScope.favorites),
                  SizedBox(height: 12),
                  AutoDownloadPlaque(scope: AutoDownloadPlaqueScope.playlists),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Автоскачивание Любимого'), findsOneWidget);
      expect(find.text('Автоскачивание плейлистов'), findsOneWidget);
      expect(OfflineManager.instance.autoOfflineFavs.value, isFalse);
      expect(OfflineManager.instance.autoOfflinePlaylists.value, isFalse);

      await tester.tap(find.byKey(const ValueKey('auto_download_switch_favorites')));
      await tester.pumpAndSettle();
      expect(OfflineManager.instance.autoOfflineFavs.value, isTrue);
      expect(fakeCore.settings[OfflineManager.autoFavSettingKey], '1');

      await tester.tap(find.byKey(const ValueKey('auto_download_plaque_playlists')));
      await tester.pumpAndSettle();
      expect(OfflineManager.instance.autoOfflinePlaylists.value, isTrue);
      expect(fakeCore.settings[OfflineManager.autoPlaylistsSettingKey], '1');
    });

    testWidgets('AutoDownloadPlaque renders cleanly in Flow Paper (light) and EN locale', (tester) async {
      themePreset.value = flowLightPresetId;
      appLang.value = 'en';
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: const Scaffold(
            backgroundColor: Color(0xFFF4F3EE),
            body: Padding(
              padding: EdgeInsets.all(16),
              child: Column(
                children: [
                  AutoDownloadPlaque(scope: AutoDownloadPlaqueScope.favorites),
                  SizedBox(height: 12),
                  AutoDownloadPlaque(scope: AutoDownloadPlaqueScope.playlists),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Auto-download Favorites'), findsOneWidget);
      expect(find.text('Auto-download playlists'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'AutoDownloadControlPanel reveals Wi-Fi-only switch on Android when either toggle is ON',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        themePreset.value = flowDarkPresetId;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const Scaffold(
              body: Padding(
                padding: EdgeInsets.all(16),
                child: AutoDownloadControlPanel(),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Автоскачивание Любимого'), findsOneWidget);
        expect(find.text('Автоскачивание плейлистов'), findsOneWidget);
        expect(find.text('Только по Wi-Fi'), findsNothing);

        await tester.tap(find.byKey(const ValueKey('auto_download_panel_playlists_switch')));
        await tester.pumpAndSettle();

        expect(OfflineManager.instance.autoOfflinePlaylists.value, isTrue);
        expect(find.text('Только по Wi-Fi'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('auto_download_panel_wifi_switch')));
        await tester.pumpAndSettle();

        expect(OfflineManager.instance.autoOfflineWifiOnly.value, isTrue);
        expect(fakeCore.settings[OfflineManager.autoWifiOnlySettingKey], '1');
      },
    );

    testWidgets(
      'AutoDownloadControlPanel hides Wi-Fi-only switch on Desktop Windows',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        await OfflineManager.instance.setAutoOfflineFavs(true);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const Scaffold(
              body: Padding(
                padding: EdgeInsets.all(16),
                child: AutoDownloadControlPanel(),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Автоскачивание Любимого'), findsOneWidget);
        expect(find.text('Автоскачивание плейлистов'), findsOneWidget);
        expect(find.text('Только по Wi-Fi'), findsNothing);
      },
    );

    testWidgets(
      'StorageSettingsPage exposes all 3 switches on Android and persists toggles',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        themePreset.value = flowLightPresetId;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.light(useMaterial3: true),
            home: const StorageSettingsPage(),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Автоскачивание Любимого'), findsOneWidget);
        expect(find.text('Автоскачивание плейлистов'), findsOneWidget);
        expect(find.text('Только по Wi-Fi'), findsNothing);

        await tester.tap(find.byKey(const ValueKey('settings_storage_auto_fav_switch')));
        await tester.pumpAndSettle();

        expect(OfflineManager.instance.autoOfflineFavs.value, isTrue);
        expect(find.text('Только по Wi-Fi'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('settings_storage_auto_wifi_switch')));
        await tester.pumpAndSettle();

        expect(OfflineManager.instance.autoOfflineWifiOnly.value, isTrue);
        expect(fakeCore.settings[OfflineManager.autoWifiOnlySettingKey], '1');
      },
    );
  });
}
