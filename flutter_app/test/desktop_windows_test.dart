import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/art.dart';
import 'package:poly_music/desktop/desktop_account_view.dart';
import 'package:poly_music/desktop/desktop_fullscreen_player.dart';
import 'package:poly_music/desktop/desktop_history_view.dart';
import 'package:poly_music/desktop/desktop_home_view.dart';
import 'package:poly_music/desktop/desktop_library_view.dart';
import 'package:poly_music/desktop/desktop_motion.dart';
import 'package:poly_music/desktop/desktop_player_bar.dart';
import 'package:poly_music/desktop/desktop_profile_view.dart';
import 'package:poly_music/desktop/desktop_qr_login_dialog.dart';
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_side_panel.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/desktop/desktop_week_view.dart';
import 'package:poly_music/desktop/poly_connect.dart';
import 'package:poly_music/desktop/win_just_audio.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/sync.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/web_core.dart';
import 'package:poly_music/ws_client.dart';

class _FakeDesktopCore extends WebRustCore {
  final Map<String, String> settings = {};
  List<PlaylistInfo>? playlistsOverride;

  static const Track _sampleTrack = Track(
    source: 'soundcloud',
    id: 'win-smoke-1',
    title: 'Midnight Signal',
    artist: 'Poly Synth',
    artwork: null,
    durationSec: 195.0,
    url: 'http://127.0.0.1:0/win-smoke-1',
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
      source == _sampleTrack.source && id == _sampleTrack.id;

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      playlistsOverride ??
      const [
        PlaylistInfo(
          id: 'pl_win_1',
          name: 'Night Drive',
          tracks: [_sampleTrack],
        ),
      ];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => const [_sampleTrack];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<Stats> crateApiLibraryStats() async =>
      const Stats(plays: 12, hours: 1.5);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      const [('Poly Synth', 12)];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];
}

class _RecordingWinAudioBridge implements WinAudioBridge {
  final List<(int, double, double, double)> eqCalls = [];
  final List<(int, String, double)> loadCalls = [];
  final List<int> playCalls = [];
  final List<int> stopCalls = [];

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) async {
    loadCalls.add((deck, urlOrPath, initialPosSec));
    return 180.0;
  }

  @override
  Future<void> play(int deck) async {
    playCalls.add(deck);
  }

  @override
  Future<void> pause(int deck) async {}

  @override
  Future<void> stop(int deck) async {
    stopCalls.add(deck);
  }

  @override
  Future<void> seek(int deck, double positionSec) async {}

  @override
  Future<void> setVolume(int deck, double volume) async {}

  @override
  Future<void> setSpeed(int deck, double speed) async {}

  @override
  Future<void> setEq(
    int deck,
    double bassDb,
    double midDb,
    double trebleDb,
  ) async {
    eqCalls.add((deck, bassDb, midDb, trebleDb));
  }

  @override
  Future<WinAudioDeckSnapshot> poll(int deck) async =>
      const WinAudioDeckSnapshot(
        playing: false,
        completed: false,
        loading: false,
        positionSec: 0.0,
        durationSec: 180.0,
      );
}

void main() {
  late _FakeDesktopCore fakeCore;

  setUpAll(() {
    fakeCore = _FakeDesktopCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    fakeCore.playlistsOverride = null;
    TileOrder.instance.resetForTest();
  });

  tearDown(() {
    Api.instance.account.value = null;
    desktopUiZoom.value = 1.0;
    debugDefaultTargetPlatformOverride = null;
    TileOrder.instance.resetForTest();
  });

  group('DesktopNavController', () {
    test('transitions tabs, playlists, search queries, side panel, and fullscreen',
        () {
      final nav = DesktopNavController();
      var notifications = 0;
      nav.addListener(() => notifications++);

      expect(nav.tab, DesktopNavTab.home);
      expect(nav.activePlaylistId, isNull);
      expect(nav.isPlaylistOpen, isFalse);
      expect(nav.searchQuery, '');
      expect(nav.sideMode, DesktopSideMode.none);
      expect(nav.fullscreenPlayer, isFalse);

      // Selecting the already-active tab without a playlist open does not fire.
      nav.selectTab(DesktopNavTab.home);
      expect(notifications, 0);

      nav.selectTab(DesktopNavTab.favorites);
      expect(nav.tab, DesktopNavTab.favorites);
      expect(nav.activePlaylistId, isNull);
      expect(notifications, 1);

      nav.openPlaylist('pl_win_1');
      expect(nav.tab, DesktopNavTab.library);
      expect(nav.activePlaylistId, 'pl_win_1');
      expect(nav.isPlaylistOpen, isTrue);
      expect(notifications, 2);

      // Opening the same playlist again is a no-op.
      nav.openPlaylist('pl_win_1');
      expect(notifications, 2);

      // Selecting library clears activePlaylistId back to library overview.
      nav.selectTab(DesktopNavTab.library);
      expect(nav.tab, DesktopNavTab.library);
      expect(nav.activePlaylistId, isNull);
      expect(nav.isPlaylistOpen, isFalse);
      expect(notifications, 3);

      nav.setSearchQuery('synthwave');
      expect(nav.searchQuery, 'synthwave');
      nav.setSearchQuery('synthwave');
      expect(notifications, 4);

      nav.toggleSide(DesktopSideMode.queue);
      expect(nav.sideMode, DesktopSideMode.queue);
      nav.toggleSide(DesktopSideMode.lyrics);
      expect(nav.sideMode, DesktopSideMode.lyrics);
      nav.toggleSide(DesktopSideMode.related);
      expect(nav.sideMode, DesktopSideMode.related);
      // Toggling the active mode closes the side panel.
      nav.toggleSide(DesktopSideMode.related);
      expect(nav.sideMode, DesktopSideMode.none);
      expect(notifications, 8);

      // Extended desktop tabs (week, history, notifications, account, profile).
      nav.selectTab(DesktopNavTab.week);
      expect(nav.tab, DesktopNavTab.week);
      nav.selectTab(DesktopNavTab.history);
      expect(nav.tab, DesktopNavTab.history);
      nav.selectTab(DesktopNavTab.notifications);
      expect(nav.tab, DesktopNavTab.notifications);
      nav.selectTab(DesktopNavTab.account);
      expect(nav.tab, DesktopNavTab.account);
      nav.selectTab(DesktopNavTab.profile);
      expect(nav.tab, DesktopNavTab.profile);

      nav.setFullscreenPlayer(true);
      expect(nav.fullscreenPlayer, isTrue);
      expect(nav.tab, DesktopNavTab.player);
      expect(nav.previousTab, DesktopNavTab.profile);
      nav.setFullscreenPlayer(true);
      nav.setFullscreenPlayer(false);
      expect(nav.fullscreenPlayer, isFalse);
      expect(nav.tab, DesktopNavTab.profile);
      expect(notifications, 15);

      nav.dispose();
    });

    test('supports expanded player toggle, detail routes, goBack, and computeUiScale',
        () {
      final nav = DesktopNavController();

      nav.selectTab(DesktopNavTab.week);
      nav.toggleExpandedPlayer();
      expect(nav.fullscreenPlayer, isTrue);
      expect(nav.tab, DesktopNavTab.player);
      expect(nav.previousTab, DesktopNavTab.week);

      nav.toggleExpandedPlayer();
      expect(nav.fullscreenPlayer, isFalse);
      expect(nav.tab, DesktopNavTab.week);

      nav.openUserProfileView('alice');
      expect(nav.tab, DesktopNavTab.userProfile);
      expect(nav.activeUserHandle, 'alice');
      expect(nav.fullscreenPlayer, isFalse);
      expect(nav.previousTab, DesktopNavTab.week);
      nav.goBack();
      expect(nav.tab, DesktopNavTab.week);

      nav.openArtistView('Poly Synth', source: 'soundcloud');
      expect(nav.tab, DesktopNavTab.artist);
      expect(nav.activeArtistName, 'Poly Synth');
      expect(nav.activeArtistSource, 'soundcloud');
      expect(nav.fullscreenPlayer, isFalse);
      nav.goBack();
      expect(nav.tab, DesktopNavTab.week);

      nav.openSharedPlaylistView('code42');
      expect(nav.tab, DesktopNavTab.sharedPlaylist);
      expect(nav.activeSharedCode, 'code42');
      expect(nav.fullscreenPlayer, isFalse);
      nav.goBack();
      expect(nav.tab, DesktopNavTab.week);

      nav.setFullscreenPlayer(true);
      expect(nav.tab, DesktopNavTab.player);
      nav.goBack();
      expect(nav.fullscreenPlayer, isFalse);
      expect(nav.tab, DesktopNavTab.week);

      expect(
        DesktopTokens.computeUiScale(const Size(1280, 820), 1.0),
        1.0,
      );
      expect(
        DesktopTokens.computeUiScale(const Size(2560, 1440), 1.0),
        1.12,
      );
      expect(
        DesktopTokens.computeUiScale(const Size(3840, 2160), 1.0),
        1.28,
      );
      expect(
        DesktopTokens.computeUiScale(const Size(1280, 820), 1.25),
        1.25,
      );
      expect(
        DesktopTokens.computeUiScale(const Size(1280, 820), 0.9),
        0.9,
      );
      expect(
        DesktopTokens.computeUiScale(const Size(3840, 2160), 1.25),
        closeTo(1.6, 0.001),
      );
      expect(
        DesktopTokens.computeUiScale(const Size(3840, 2160), 2.0),
        1.65,
      );
      expect(
        DesktopTokens.computeUiScale(const Size(1280, 820), 0.5),
        0.85,
      );

      nav.dispose();
    });
  });

  group('encodeQrMatrix', () {
    void assertFinderPattern(List<List<bool>> m, int top, int left) {
      for (var r = 0; r < 7; r++) {
        for (var c = 0; c < 7; c++) {
          final isOuter = r == 0 || r == 6 || c == 0 || c == 6;
          final isCenter = r >= 2 && r <= 4 && c >= 2 && c <= 4;
          final expected = isOuter || isCenter;
          expect(
            m[top + r][left + c],
            expected,
            reason: 'Finder ($top,$left) mismatch at ($r,$c)',
          );
        }
      }
    }

    test('produces valid square QR matrix with finder, separator, timing, and dark module invariants',
        () {
      final v1 = encodeQrMatrix('POLYQR:123456');
      expect(v1.length, 21);
      for (final row in v1) {
        expect(row.length, 21);
      }

      // Deterministic output.
      expect(encodeQrMatrix('POLYQR:123456'), equals(v1));

      // Longer payload scales cleanly to a larger standard version size (17 + 4*V).
      final longer = encodeQrMatrix(
        'POLYQR:https://music.polyhrome.online/qr/auth/0123456789abcdef0123456789abcdef',
      );
      final n = longer.length;
      expect(n, greaterThan(21));
      expect((n - 17) % 4, 0);
      for (final row in longer) {
        expect(row.length, n);
      }

      for (final matrix in [v1, longer]) {
        final size = matrix.length;

        // 3 standard 7x7 finder patterns.
        assertFinderPattern(matrix, 0, 0);
        assertFinderPattern(matrix, 0, size - 7);
        assertFinderPattern(matrix, size - 7, 0);

        // 1-module white separator rings around all 3 finders.
        for (var i = 0; i < 8; i++) {
          expect(matrix[7][i], isFalse);
          expect(matrix[i][7], isFalse);
          expect(matrix[7][size - 8 + i], isFalse);
          expect(matrix[i][size - 8], isFalse);
          expect(matrix[size - 8][i], isFalse);
          expect(matrix[size - 8 + i][7], isFalse);
        }

        // Timing patterns along row 6 and column 6.
        for (var i = 8; i < size - 8; i++) {
          expect(matrix[6][i], i.isEven);
          expect(matrix[i][6], i.isEven);
        }

        // Fixed dark module at (4*V + 9, 8) == (size - 8, 8).
        expect(matrix[size - 8][8], isTrue);
      }

      // Oversized payload > 271 bytes throws ArgumentError.
      expect(
        () => encodeQrMatrix('A' * 300),
        throwsArgumentError,
      );
    });

    testWidgets('DesktopQrCodeWidget paints with quiet zone without errors',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: DesktopQrCodeWidget(
                data: 'POLYQR:widget-smoke',
                size: 200,
                quietZone: 4,
              ),
            ),
          ),
        ),
      );
      expect(find.byType(DesktopQrCodeWidget), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('WindowsRustJustAudioPlatform', () {
    test('registers platform, initializes players, and exposes 3-band EQ metadata',
        () async {
      final prevPlatform = JustAudioPlatform.instance;
      addTearDown(() => JustAudioPlatform.instance = prevPlatform);

      final bridge = _RecordingWinAudioBridge();
      registerWindowsJustAudio(bridge: bridge);
      expect(
        JustAudioPlatform.instance,
        isA<WindowsRustJustAudioPlatform>(),
      );

      final platform =
          JustAudioPlatform.instance as WindowsRustJustAudioPlatform;
      final player = await platform.init(
        InitRequest(
          id: 'win-player-0',
          androidAudioEffects: [
            AndroidEqualizerMessage(enabled: true, parameters: null),
            AndroidLoudnessEnhancerMessage(enabled: false, targetGain: 0.0),
          ],
        ),
      );

      final params = await player.androidEqualizerGetParameters(
        AndroidEqualizerGetParametersRequest(),
      );
      expect(params.parameters.minDecibels, -12.0);
      expect(params.parameters.maxDecibels, 12.0);
      expect(params.parameters.bands.length, 3);

      expect(params.parameters.bands[0].centerFrequency, 100.0);
      expect(params.parameters.bands[0].lowerFrequency, 80.0);
      expect(params.parameters.bands[0].upperFrequency, 250.0);
      expect(params.parameters.bands[0].gain, 0.0);

      expect(params.parameters.bands[1].centerFrequency, 1000.0);
      expect(params.parameters.bands[1].lowerFrequency, 500.0);
      expect(params.parameters.bands[1].upperFrequency, 2000.0);
      expect(params.parameters.bands[1].gain, 0.0);

      expect(params.parameters.bands[2].centerFrequency, 8000.0);
      expect(params.parameters.bands[2].lowerFrequency, 4000.0);
      expect(params.parameters.bands[2].upperFrequency, 12000.0);
      expect(params.parameters.bands[2].gain, 0.0);

      // Band gains clamp to [-12, 12] dB and forward to bridge.
      await player.androidEqualizerBandSetGain(
        AndroidEqualizerBandSetGainRequest(bandIndex: 0, gain: 20.0),
      );
      await player.androidEqualizerBandSetGain(
        AndroidEqualizerBandSetGainRequest(bandIndex: 2, gain: -6.5),
      );
      final updated = await player.androidEqualizerGetParameters(
        AndroidEqualizerGetParametersRequest(),
      );
      expect(updated.parameters.bands[0].gain, 12.0);
      expect(updated.parameters.bands[1].gain, 0.0);
      expect(updated.parameters.bands[2].gain, -6.5);
      expect(bridge.eqCalls.last, (0, 12.0, 0.0, -6.5));

      await player.load(
        LoadRequest(
          audioSourceMessage: ProgressiveAudioSourceMessage(
            id: 'src-0',
            uri: 'http://127.0.0.1:8080/track.mp3',
          ),
        ),
      );
      expect(bridge.loadCalls, hasLength(1));
      await player.play(PlayRequest());
      expect(bridge.playCalls, [0]);

      await platform.disposePlayer(DisposePlayerRequest(id: 'win-player-0'));
      expect(bridge.stopCalls, [0]);
    });

    test('dryRun mode initializes and disposes without Rust FFI', () async {
      final prevPlatform = JustAudioPlatform.instance;
      addTearDown(() => JustAudioPlatform.instance = prevPlatform);

      registerWindowsJustAudio(dryRun: true);
      final platform =
          JustAudioPlatform.instance as WindowsRustJustAudioPlatform;
      final player = await platform.init(InitRequest(id: 'dry-0'));
      final eq = await player.androidEqualizerGetParameters(
        AndroidEqualizerGetParametersRequest(),
      );
      expect(eq.parameters.bands, hasLength(3));
      await platform.disposeAllPlayers(DisposeAllPlayersRequest());
    });
  });

  group('DesktopShell smoke render', () {
    testWidgets('renders cleanly at 1280x820 without overflow or exceptions',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      Api.instance.account.value = Account({
        'id': 1,
        'username': 'win_user',
        'display_name': 'Win User',
      });

      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        errors.add(details);
      };
      try {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byType(DesktopShell), findsOneWidget);
        expect(find.text('Poly Music'), findsOneWidget);
        expect(find.text('Night Drive'), findsOneWidget);
        expect(find.text('Моя волна'), findsOneWidget);
        expect(find.text('Моя неделя'), findsOneWidget);
        expect(find.text('История'), findsOneWidget);
        expect(find.text('Обратная связь'), findsOneWidget);
        expect(find.byTooltip('Свернуть в трей'), findsNothing);
        // Wide screen (>= 1240px) opens the 3-tab side panel by default.
        expect(find.text('Далее'), findsOneWidget);
        expect(find.text('Текст'), findsOneWidget);
        expect(find.text('Похожие'), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(
          errors,
          isEmpty,
          reason: errors.map((e) => e.exceptionAsString()).join('\n'),
        );

        // Exercise 3-tab side panel switcher, toggle, and desktop views.
        await tester.tap(find.text('Похожие'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await tester.tap(find.text('Текст'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await tester.tap(find.byTooltip('Очередь'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        await tester.tap(find.text('Моя неделя').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('История').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byTooltip('Уведомления'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('Поиск').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(DesktopSearchView), findsOneWidget);

        await tester.tap(find.text('Профиль').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(DesktopProfileView), findsOneWidget);

        await tester.tap(find.text('Настройки').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(DesktopSettingsView), findsOneWidget);
        for (final tabLabel in const [
          'Интерфейс',
          'Моя волна',
          'Воспроизведение',
          'Приватность',
          'Память и данные',
        ]) {
          expect(
            find.descendant(
              of: find.byType(DesktopSettingsView),
              matching: find.text(tabLabel),
            ),
            findsOneWidget,
          );
        }
        expect(find.text('Сворачивать в трей при закрытии'), findsNothing);
        expect(find.text('Глобальные медиа-клавиши Windows'), findsNothing);
        expect(find.text('Always-On Display (AOD)'), findsNothing);
        expect(find.text('Вибрация при нажатиях'), findsNothing);

        // Tapping Развернуть opens DesktopPlayerView inside .main, hides the
        // bottom DesktopPlayerBar (no duplicate toolbar), auto-hides the right
        // DesktopSidePanel, and exposes Свернуть in the top bar.
        await tester.tap(
          find.descendant(
            of: find.byType(DesktopPlayerBar),
            matching: find.byTooltip('Развернуть'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(DesktopPlayerView), findsOneWidget);
        expect(find.byType(DesktopPlayerBar), findsNothing);
        expect(find.byType(DesktopSidePanel), findsNothing);
        expect(find.byTooltip('Свернуть'), findsOneWidget);

        await tester.tap(find.byTooltip('Свернуть'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(DesktopPlayerView), findsNothing);
        expect(find.byType(DesktopPlayerBar), findsOneWidget);
        expect(find.byType(DesktopSidePanel), findsOneWidget);

        await tester.tap(find.text('@win_user'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(DesktopAccountView), findsOneWidget);

        expect(tester.takeException(), isNull);
        expect(
          errors,
          isEmpty,
          reason: errors.map((e) => e.exceptionAsString()).join('\n'),
        );

        // Tear down widget tree while platform override matches, then restore.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
      } finally {
        FlutterError.onError = prevOnError;
      }
    });

    testWidgets('Poly Connect handoff pill is shelved by default',
        (tester) async {
      expect(PolyConnectService.enabled, isFalse);

      WsClient.instance.lastRemotePlaybackEvent.value = {
        'type': 'remote_playback',
        'device_id': 'linux-dev-1',
        'device_name': 'Linux',
        'playing': true,
        'position_ms': 42000,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
        'track': {
          'source': 'soundcloud',
          'id': 't1',
          'title': 'Никотин',
          'artist': 'FACE',
          'duration_sec': 180,
        },
      };
      addTearDown(() {
        WsClient.instance.lastRemotePlaybackEvent.value = null;
        PolyConnectService.instance.resetForTest();
      });

      await PolyConnectService.instance.init();
      expect(PolyConnectService.instance.remoteSession.value, isNull);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        errors.add(details);
      };
      addTearDown(() {
        FlutterError.onError = prevOnError;
      });

      tester.view.physicalSize = const Size(1280, 120);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: Scaffold(
            body: DesktopPlayerBar(nav: nav),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byType(DesktopPlayerBar), findsOneWidget);
      expect(find.textContaining('Продолжить с'), findsNothing);
      expect(tester.takeException(), isNull);
      expect(
        errors,
        isEmpty,
        reason: errors.map((e) => e.exceptionAsString()).join('\n'),
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
        'sidebar renders custom playlist cover over track artwork and fresh arrange skips sync key',
        (tester) async {
      // Fresh TileOrder.arrange() must persist only locally and never seed
      // tilesLayoutSyncKey before the first remote sync completes.
      await TileOrder.instance.load();
      TileOrder.instance.arrange({favTileId: 1, 'pl_win_1': 1});
      await tester.pump();
      expect(fakeCore.settings.containsKey(tilesLayoutSyncKey), isFalse);
      expect(fakeCore.settings.containsKey('tiles_order'), isTrue);

      // Re-loading from local-only tiles_order must also leave sync key unset.
      TileOrder.instance.resetForTest();
      await TileOrder.instance.load();
      expect(fakeCore.settings.containsKey(tilesLayoutSyncKey), isFalse);

      // Persist a custom playlist cover and reset in-memory cache so DesktopShell
      // must load TileOrder unconditionally even under widget tests.
      const customCover = 'https://music.polyhrome.online/avatars/1-cov-custom.jpg';
      const fallbackTrackArt =
          'https://i1.sndcdn.com/artworks-fallback-t500x500.jpg';
      await TileOrder.instance.setPlaylistCover('pl_win_1', customCover);
      TileOrder.instance.resetForTest();

      fakeCore.playlistsOverride = const [
        PlaylistInfo(
          id: 'pl_win_1',
          name: 'Night Drive',
          tracks: [
            Track(
              source: 'soundcloud',
              id: 'win-cover-1',
              title: 'Midnight Signal',
              artist: 'Poly Synth',
              artwork: fallbackTrackArt,
              durationSec: 195.0,
              url: 'http://127.0.0.1:0/win-cover-1',
            ),
          ],
        ),
      ];

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        errors.add(details);
      };
      try {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final rowInkWell = find.ancestor(
          of: find.text('Night Drive'),
          matching: find.byType(InkWell),
        );
        expect(rowInkWell, findsOneWidget);
        final coverImageFinder = find.descendant(
          of: rowInkWell,
          matching: find.byType(Image),
        );
        expect(coverImageFinder, findsOneWidget);
        final img = tester.widget<Image>(coverImageFinder);
        expect(img.image, isA<CachedCover>());
        expect((img.image as CachedCover).url, customCover);
        expect((img.image as CachedCover).url, isNot(fallbackTrackArt));

        // Remote sync cover update via syncVersion refreshes the sidebar cover.
        const syncedCover =
            'https://music.polyhrome.online/avatars/1-cov-synced.jpg';
        await TileOrder.instance.importSyncJson(
          jsonEncode({
            'covers': {'pl_win_1': syncedCover},
          }),
        );
        syncVersion.value++;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final syncedImg = tester.widget<Image>(coverImageFinder);
        expect(syncedImg.image, isA<CachedCover>());
        expect((syncedImg.image as CachedCover).url, syncedCover);

        expect(tester.takeException(), isNull);
        expect(
          errors,
          isEmpty,
          reason: errors.map((e) => e.exceptionAsString()).join('\n'),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
      } finally {
        FlutterError.onError = prevOnError;
      }
    });

    testWidgets(
        'DesktopCascadeItem, DesktopViewTransition, and DesktopHorizontalTabTransition settle cleanly with zero pending timers',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        errors.add(details);
      };
      try {
        // 1. DesktopCascadeItem remains hit-testable at t=0ms, settles cleanly at opacity 1.0,
        //    and never cancels an InkWell gesture across animation completion.
        var tapCount = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DesktopCascadeItem(
                index: 5,
                child: InkWell(
                  onTap: () => tapCount++,
                  child: const SizedBox(
                    width: 200,
                    height: 48,
                    child: Center(child: Text('Cascade Item')),
                  ),
                ),
              ),
            ),
          ),
        );
        // Immediate tap at t = 0ms (during stagger delay) succeeds.
        await tester.tap(find.text('Cascade Item'));
        await tester.pump();
        expect(tapCount, 1);

        // Pointer down before completion + release after completion also succeeds.
        final gesture = await tester.startGesture(
          tester.getCenter(find.text('Cascade Item')),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.descendant(
            of: find.byType(DesktopCascadeItem),
            matching: find.byType(FadeTransition),
          ),
          findsOneWidget,
        );
        await tester.pump(const Duration(milliseconds: 400));
        await gesture.up();
        await tester.pump();
        expect(tapCount, 2);
        expect(find.text('Cascade Item'), findsOneWidget);
        final settledFade = tester.widget<FadeTransition>(
          find.descendant(
            of: find.byType(DesktopCascadeItem),
            matching: find.byType(FadeTransition),
          ),
        );
        expect(settledFade.opacity.value, 1.0);

        // 2. DesktopSidePanel switches tabs cleanly through DesktopHorizontalTabTransition.
        final sideNav = DesktopNavController()..setSideMode(DesktopSideMode.queue);
        addTearDown(sideNav.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: Scaffold(
              body: SizedBox(
                width: DesktopTokens.sideWidth,
                height: 640,
                child: DesktopSidePanel(nav: sideNav),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(DesktopHorizontalTabTransition), findsOneWidget);
        expect(find.byKey(const ValueKey('side_queue')), findsOneWidget);

        await tester.tap(find.text('Текст'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.byKey(const ValueKey('side_lyrics')), findsOneWidget);
        expect(find.byKey(const ValueKey('side_queue')), findsNothing);

        await tester.tap(find.text('Похожие'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.byKey(const ValueKey('side_related')), findsOneWidget);
        expect(find.byKey(const ValueKey('side_lyrics')), findsNothing);

        await tester.tap(find.text('Далее'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.byKey(const ValueKey('side_queue')), findsOneWidget);
        expect(find.byKey(const ValueKey('side_related')), findsNothing);

        // 3. DesktopShell directional DesktopViewTransition + DesktopSettingsView tabs.
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(DesktopViewTransition), findsOneWidget);

        await tester.tap(find.text('Медиатека').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('Night Drive').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('Настройки').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(DesktopSettingsView), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(DesktopSettingsView),
            matching: find.byType(DesktopHorizontalTabTransition),
          ),
          findsOneWidget,
        );

        for (final tabLabel in const [
          'Моя волна',
          'Воспроизведение',
          'Приватность',
          'Память и данные',
          'Интерфейс',
        ]) {
          await tester.tap(
            find.descendant(
              of: find.byType(DesktopSettingsView),
              matching: find.text(tabLabel),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));
        }

        await tester.tap(find.text('Главная').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(tester.takeException(), isNull);
        expect(
          errors,
          isEmpty,
          reason: errors.map((e) => e.exceptionAsString()).join('\n'),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // 4. Unfocused-but-visible DesktopShell startup still settles cascades and accepts clicks.
        final winSvc = WinPlatformService.instance;
        winSvc.debugResetWindowState();
        winSvc.windowFocused.value = false;
        addTearDown(winSvc.debugResetWindowState);
        expect(winSvc.isWindowVisible, isTrue);
        expect(winSvc.isWindowForeground, isFalse);

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));

        final unfocusedCascades = tester.widgetList<FadeTransition>(
          find.descendant(
            of: find.byType(DesktopCascadeItem),
            matching: find.byType(FadeTransition),
          ),
        );
        expect(unfocusedCascades, isNotEmpty);
        for (final fade in unfocusedCascades) {
          expect(fade.opacity.value, 1.0);
        }

        await tester.tap(find.text('Медиатека').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(DesktopLibraryView), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(DesktopLibraryView),
            matching: find.text('Новый плейлист'),
          ),
          findsOneWidget,
        );

        await tester.tap(find.text('Night Drive').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        await tester.tap(find.text('Настройки').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(DesktopSettingsView), findsOneWidget);

        await tester.tap(find.text('Главная').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(tester.takeException(), isNull);
        expect(
          errors,
          isEmpty,
          reason: errors.map((e) => e.exceptionAsString()).join('\n'),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
      } finally {
        FlutterError.onError = prevOnError;
      }
    });

    testWidgets(
        'Rapid sidebar clicks never co-mount ghost views or throw errors',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        errors.add(details);
      };
      try {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: const DesktopShell(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        for (final label in const [
          'Поиск',
          'Медиатека',
          'Профиль',
          'Настройки',
          'Моя неделя',
          'История',
        ]) {
          await tester.tap(find.text(label).first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 16));
        }

        // Single-child transitions immediately unmount outgoing views (zero ghost overlap).
        expect(find.byType(DesktopHistoryView), findsOneWidget);
        expect(find.byType(DesktopWeekView), findsNothing);
        expect(find.byType(DesktopSettingsView), findsNothing);

        await tester.tap(find.text('Главная').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        expect(find.byType(DesktopHomeView), findsOneWidget);
        expect(find.byType(DesktopHistoryView), findsNothing);

        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.takeException(), isNull);
        expect(
          errors,
          isEmpty,
          reason: errors.map((e) => e.exceptionAsString()).join('\n'),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
      } finally {
        FlutterError.onError = prevOnError;
      }
    });

    testWidgets(
        'DesktopAccountView and DesktopProfileView banners use BlendMode.dstIn ShaderMask fade',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final prevAcc = Api.instance.account.value;
      try {
        final banAccount = Account({
          'id': 777,
          'username': 'poly',
          'display_name': 'Poly',
          'banner': '/avatars/banner.webp',
        });
        Api.instance.account.value = banAccount;
        fakeCore.settings['cached_own_profile_v1'] = jsonEncode({
          'id': 777,
          'name': 'Poly',
          'username': 'poly',
          'banner_url': 'https://example.com/banner.webp',
        });

        final nav = DesktopNavController();
        addTearDown(nav.dispose);

        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: Scaffold(body: DesktopAccountView(nav: nav)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        final accMasks = tester
            .widgetList<ShaderMask>(
              find.descendant(
                of: find.byType(DesktopAccountView),
                matching: find.byType(ShaderMask),
              ),
            )
            .where((m) => m.blendMode == BlendMode.dstIn)
            .toList();
        expect(accMasks, isNotEmpty);

        await tester.pumpWidget(
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: Scaffold(body: DesktopProfileView(nav: nav)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        final profMasks = tester
            .widgetList<ShaderMask>(
              find.descendant(
                of: find.byType(DesktopProfileView),
                matching: find.byType(ShaderMask),
              ),
            )
            .where((m) => m.blendMode == BlendMode.dstIn)
            .toList();
        expect(profMasks, isNotEmpty);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      } finally {
        Api.instance.account.value = prevAcc;
        fakeCore.settings.clear();
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets(
        'DesktopViewTransition rapid switches skip cascade stagger and DesktopNavGlider tracks live sidebar resize',
        (tester) async {
      DesktopViewTransition.resetRapidSwitchState();
      addTearDown(DesktopViewTransition.resetRapidSwitchState);

      final k0 = GlobalKey();
      final k1 = GlobalKey();

      Widget harness({
        required int tab,
        required double sidebarWidth,
      }) =>
          MaterialApp(
            theme: polyTheme(resolveAccentColor('violet')),
            home: Scaffold(
              body: Row(
                children: [
                  SizedBox(
                    width: sidebarWidth,
                    child: DesktopNavGlider(
                      activeKey: tab == 0 ? k0 : k1,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(key: k0, height: 40, child: const Text('A')),
                          SizedBox(key: k1, height: 40, child: const Text('B')),
                        ],
                      ),
                    ),
                  ),
                  Expanded(
                    child: DesktopViewTransition(
                      viewKey: tab,
                      orderIndex: tab,
                      child: DesktopCascadeItem(
                        key: ValueKey('cascade_$tab'),
                        index: 4,
                        child: Text('Tab $tab'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );

      await tester.pumpWidget(harness(tab: 0, sidebarWidth: 240));
      await tester.pump(const Duration(milliseconds: 250));

      // First switch + rapid second switch activate rapid-burst mode.
      await tester.pumpWidget(harness(tab: 1, sidebarWidth: 240));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpWidget(harness(tab: 2, sidebarWidth: 190));
      await tester.pump();

      expect(DesktopViewTransition.isRapidSwitch, isTrue);
      final cascadeFade = tester.widget<FadeTransition>(
        find
            .descendant(
              of: find.byKey(const ValueKey('cascade_2')),
              matching: find.byType(FadeTransition),
            )
            .first,
      );
      expect(cascadeFade.opacity.value, closeTo(1.0, 0.001));

      // Resizing the sidebar live during/after settle paints with zero errors.
      await tester.pumpWidget(harness(tab: 2, sidebarWidth: 280));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
