import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart'
    show DesktopNavController;
import 'package:poly_music/desktop/discord_rpc_service.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/i18n.dart' show appLang, tr;
import 'package:poly_music/poly_settings_controls.dart'
    show PolySettingsSwitch;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart'
    show flowDarkPresetId, flowLightPresetId, resolveAppTheme, themePreset;
import 'package:poly_music/web_core.dart';

class _FakeDiscordRpcCore extends WebRustCore {
  final Map<String, String> settings = <String, String>{};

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
}

class _RealLoopbackHttpOverrides extends HttpOverrides {}

class _RecordedPost {
  const _RecordedPost({
    required this.uri,
    required this.headers,
    required this.payload,
  });

  final Uri uri;
  final Map<String, String> headers;
  final Map<String, dynamic> payload;
}

void main() {
  late _FakeDiscordRpcCore fakeCore;
  late List<_RecordedPost> posts;
  late DateTime clock;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    fakeCore = _FakeDiscordRpcCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() async {
    fakeCore.settings.clear();
    posts = <_RecordedPost>[];
    clock = DateTime.utc(2026, 12, 23, 18, 0, 0);
    await WinPlatformService.instance.resetForTest();
    final rpc = DiscordRpcService.instance;
    rpc.resetForTest();
    rpc.debugPlatformSupportedOverride = true;
    rpc.debugClock = () => clock;
    rpc.debugTransport = (uri, headers, payload) async {
      posts.add(_RecordedPost(uri: uri, headers: headers, payload: payload));
    };
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
  });

  tearDown(() async {
    await WinPlatformService.instance.resetForTest();
    DiscordRpcService.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
  });

  group('DiscordRpcService payload, sanitization & proxy extraction', () {
    test('builds exact /rpc payload, sanitizes artwork, and extracts proxy URL', () async {
      final rpc = DiscordRpcService.instance;
      const proxyUrl =
          'http://127.0.0.1:45123/t/0123456789abcdef0123456789abcdef/soundcloud/68747470';

      rpc.syncTrackState(
        title: 'Sex With My Ex',
        artist: 'Lil Peep',
        source: 'soundcloud',
        id: 'https://soundcloud.com/lil_peep/sex-with-my-ex',
        artwork: 'https://i1.sndcdn.com/artworks-00012345-t500x500.jpg',
        playing: true,
        position: const Duration(milliseconds: 42000),
        duration: const Duration(milliseconds: 180000),
        proxyUrlHint: proxyUrl,
      );
      await rpc.flushForTest();

      expect(posts, hasLength(1));
      final p = posts.single;
      expect(p.uri.toString(), 'http://127.0.0.1:45123/rpc');
      expect(p.headers['Content-Type'], 'application/json');
      expect(p.headers['X-Poly-Token'], '0123456789abcdef0123456789abcdef');
      expect(p.payload, <String, dynamic>{
        'enabled': true,
        'hide_on_pause': false,
        'playing': true,
        'title': 'Sex With My Ex',
        'artist': 'Lil Peep',
        'artwork': 'https://i1.sndcdn.com/artworks-00012345-t500x500.jpg',
        'source': 'soundcloud',
        'id': 'https://soundcloud.com/lil_peep/sex-with-my-ex',
        'position_ms': 42000,
        'duration_ms': 180000,
      });
    });

    test('strips file://, local:, http://, and untrusted artwork URLs', () async {
      final rpc = DiscordRpcService.instance;
      final badUrls = <String>[
        'file:///C:/Users/alice/cover.jpg',
        r'file://C:\Users\alice\cover.jpg',
        'local:cover_123',
        'http://i.ytimg.com/vi/abc/hqdefault.jpg',
        'https://evil.example.com/tracker.png',
        'https://127.0.0.1/secret.png',
      ];

      for (var i = 0; i < badUrls.length; i++) {
        rpc.syncTrackState(
          title: 'Track $i',
          artist: 'Artist $i',
          source: 'youtube',
          id: 'vid0000000$i',
          artwork: badUrls[i],
          playing: true,
          position: const Duration(seconds: 5),
          duration: const Duration(seconds: 200),
        );
        await rpc.flushForTest();
      }

      expect(posts, hasLength(badUrls.length));
      for (final post in posts) {
        expect(post.payload['artwork'], isNull);
      }

      // Spotify i.scdn.co artwork is normalized to spotifycdn.com HTTPS.
      posts.clear();
      rpc.syncTrackState(
        title: 'Starlight',
        artist: 'Muse',
        source: 'spotify',
        id: '3skn2lauGk7Dx6bVIt5DVj',
        artwork: 'https://i.scdn.co/image/ab67616d0000b273abcdef',
        playing: true,
        position: Duration.zero,
        duration: const Duration(seconds: 240),
      );
      await rpc.flushForTest();
      expect(
        posts.single.payload['artwork'],
        'https://image-cdn-ak.spotifycdn.com/image/ab67616d0000b273abcdef',
      );
    });

    test('handles local tracks safely without leaking paths or artwork', () async {
      final rpc = DiscordRpcService.instance;
      rpc.syncTrackState(
        title: 'My Demo Mix',
        artist: 'Local Artist',
        source: 'local',
        id: r'C:\Users\alice\Music\secret_demo.flac',
        artwork: 'file:///C:/Users/alice/Music/cover.png',
        playing: true,
        position: const Duration(seconds: 12),
        duration: const Duration(seconds: 195),
      );
      await rpc.flushForTest();

      expect(posts, hasLength(1));
      expect(posts.single.payload['source'], 'local');
      expect(posts.single.payload['id'], isEmpty);
      expect(posts.single.payload['artwork'], isNull);
      expect(posts.single.payload['title'], 'My Demo Mix');
      expect(posts.single.payload['artist'], 'Local Artist');
    });
  });

  group('DiscordRpcService deduplication, seek drift & settings toggles', () {
    test('deduplicates normal playback ticks and sends updates on >2.5s seek drift', () async {
      final rpc = DiscordRpcService.instance;
      void tickSync(Duration pos, {bool playing = true}) {
        rpc.syncTrackState(
          title: 'Nightcall',
          artist: 'Kavinsky',
          source: 'youtube',
          id: 'MV_3Dpw-BRY',
          artwork: 'https://i.ytimg.com/vi/MV_3Dpw-BRY/hqdefault.jpg',
          playing: playing,
          position: pos,
          duration: const Duration(seconds: 258),
        );
      }

      // Initial playback at t=0, pos=10s -> POST #1.
      tickSync(const Duration(seconds: 10));
      await rpc.flushForTest();
      expect(posts, hasLength(1));
      expect(posts.last.payload['position_ms'], 10000);

      // Normal tick at t+1s, pos=11s (drift=0ms) -> deduplicated.
      clock = clock.add(const Duration(seconds: 1));
      tickSync(const Duration(seconds: 11));
      await rpc.flushForTest();
      expect(posts, hasLength(1));

      // Slight jitter at t+2s, expected=12s, actual=14.4s (drift=2.4s <= 2.5s) -> deduplicated.
      clock = clock.add(const Duration(seconds: 1));
      tickSync(const Duration(milliseconds: 14400));
      await rpc.flushForTest();
      expect(posts, hasLength(1));

      // Forward seek at t+3s, expected=13s, actual=90s (drift=77s > 2.5s) -> POST #2.
      clock = clock.add(const Duration(seconds: 1));
      tickSync(const Duration(seconds: 90));
      await rpc.flushForTest();
      expect(posts, hasLength(2));
      expect(posts.last.payload['position_ms'], 90000);

      // Normal tick after seek at t+4s, pos=91s (drift=0ms) -> deduplicated.
      clock = clock.add(const Duration(seconds: 1));
      tickSync(const Duration(seconds: 91));
      await rpc.flushForTest();
      expect(posts, hasLength(2));

      // Backward seek at t+5s, expected=92s, actual=85s (drift=7s > 2.5s) -> POST #3.
      clock = clock.add(const Duration(seconds: 1));
      tickSync(const Duration(seconds: 85));
      await rpc.flushForTest();
      expect(posts, hasLength(3));
      expect(posts.last.payload['position_ms'], 85000);

      // Pausing triggers POST #4.
      tickSync(const Duration(seconds: 85), playing: false);
      await rpc.flushForTest();
      expect(posts, hasLength(4));
      expect(posts.last.payload['playing'], isFalse);
    });

    test('setEnabled(false) persists 0 and sends clear; setEnabled(true) resumes with live position', () async {
      final rpc = DiscordRpcService.instance;
      rpc.syncTrackState(
        title: 'Save Your Tears',
        artist: 'The Weeknd',
        source: 'youtube',
        id: 'XXYlFuWEuKI',
        artwork: 'https://i.ytimg.com/vi/XXYlFuWEuKI/hqdefault.jpg',
        playing: true,
        position: const Duration(seconds: 30),
        duration: const Duration(seconds: 215),
      );
      await rpc.flushForTest();
      expect(posts, hasLength(1));
      expect(posts.last.payload['enabled'], isTrue);

      // Disable -> persists '0' and sends clear payload immediately.
      await rpc.setEnabled(false);
      expect(fakeCore.settings[DiscordRpcService.enabledSettingKey], '0');
      expect(rpc.enabled.value, isFalse);
      expect(posts, hasLength(2));
      expect(posts.last.payload['enabled'], isFalse);
      expect(posts.last.payload['playing'], isFalse);
      expect(posts.last.payload['title'], isEmpty);
      expect(posts.last.payload['artwork'], isNull);

      // While disabled, syncTrackState sends nothing.
      clock = clock.add(const Duration(seconds: 10));
      rpc.syncTrackState(
        title: 'Save Your Tears',
        artist: 'The Weeknd',
        source: 'youtube',
        id: 'XXYlFuWEuKI',
        artwork: 'https://i.ytimg.com/vi/XXYlFuWEuKI/hqdefault.jpg',
        playing: true,
        position: const Duration(seconds: 40),
        duration: const Duration(seconds: 215),
      );
      await rpc.flushForTest();
      expect(posts, hasLength(2));

      // Re-enable 5 seconds later -> persists '1' and resends live position (45s).
      clock = clock.add(const Duration(seconds: 5));
      await rpc.setEnabled(true);
      expect(fakeCore.settings[DiscordRpcService.enabledSettingKey], '1');
      expect(posts, hasLength(3));
      expect(posts.last.payload['enabled'], isTrue);
      expect(posts.last.payload['title'], 'Save Your Tears');
      expect(posts.last.payload['position_ms'], 45000);
    });

    test('setHideOnPause persists and immediately propagates hide_on_pause flag', () async {
      final rpc = DiscordRpcService.instance;
      rpc.syncTrackState(
        title: 'Resonance',
        artist: 'HOME',
        source: 'soundcloud',
        id: 'https://soundcloud.com/home-2001/resonance',
        artwork: 'https://i1.sndcdn.com/artworks-000099-t500x500.jpg',
        playing: false,
        position: const Duration(seconds: 60),
        duration: const Duration(seconds: 212),
      );
      await rpc.flushForTest();
      expect(posts, hasLength(1));
      expect(posts.last.payload['hide_on_pause'], isFalse);

      await rpc.setHideOnPause(true);
      expect(fakeCore.settings[DiscordRpcService.hideOnPauseSettingKey], '1');
      expect(rpc.hideOnPause.value, isTrue);
      expect(posts, hasLength(2));
      expect(posts.last.payload['hide_on_pause'], isTrue);
      expect(posts.last.payload['playing'], isFalse);
      expect(posts.last.payload['enabled'], isTrue);
    });

    test('init() shows idle Poly Music card by default when enabled and hideOnPause is false', () async {
      final rpc = DiscordRpcService.instance;
      await rpc.init();
      await rpc.flushForTest();
      expect(rpc.enabled.value, isTrue);
      expect(rpc.hideOnPause.value, isFalse);
      expect(posts, hasLength(1));
      expect(posts.single.payload['enabled'], isTrue);
      expect(posts.single.payload['hide_on_pause'], isFalse);
      expect(posts.single.payload['playing'], isFalse);
      expect(posts.single.payload['title'], isEmpty);
    });

    test('init() restores persisted disabled/hideOnPause settings from store', () async {
      fakeCore.settings[DiscordRpcService.enabledSettingKey] = '0';
      fakeCore.settings[DiscordRpcService.hideOnPauseSettingKey] = '1';
      final rpc = DiscordRpcService.instance;

      await rpc.init();
      expect(rpc.enabled.value, isFalse);
      expect(rpc.hideOnPause.value, isTrue);

      // Track updates stay muted when persisted disabled.
      rpc.syncTrackState(
        title: 'Muted Track',
        artist: 'Silent',
        source: 'youtube',
        id: 'abc12345678',
        playing: true,
        position: Duration.zero,
        duration: const Duration(seconds: 120),
      );
      await rpc.flushForTest();
      expect(posts, isEmpty);
    });

    test('real loopback HttpClient POSTs valid JSON with X-Poly-Token and swallows errors', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final rpc = DiscordRpcService.instance;
        rpc.debugTransport = null;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async => server.close(force: true));

        final received = <({String method, String path, String? token, String? contentType, Map<String, dynamic> body})>[];
        final firstReq = Completer<void>();

        server.listen((req) async {
          final rawBody = await utf8.decoder.bind(req).join();
          received.add((
            method: req.method,
            path: req.uri.path,
            token: req.headers.value('x-poly-token'),
            contentType: req.headers.contentType?.mimeType,
            body: jsonDecode(rawBody) as Map<String, dynamic>,
          ));
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write('{"ok":true}');
          await req.response.close();
          if (!firstReq.isCompleted) firstReq.complete();
        });

        const tok = 'fedcba9876543210fedcba9876543210';
        rpc.debugSetProxyEndpoint(port: server.port, token: tok);

        rpc.syncTrackState(
          title: 'Loopback Track',
          artist: 'Tester',
          source: 'youtube',
          id: 'dQw4w9WgXcQ',
          artwork: 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
          playing: true,
          position: const Duration(seconds: 15),
          duration: const Duration(seconds: 212),
        );
        await firstReq.future.timeout(const Duration(seconds: 3));
        await rpc.flushForTest();

        expect(received, hasLength(1));
        expect(received.single.method, 'POST');
        expect(received.single.path, '/rpc');
        expect(received.single.token, tok);
        expect(received.single.contentType, 'application/json');
        expect(received.single.body['title'], 'Loopback Track');
        expect(received.single.body['position_ms'], 15000);

        // Closing server causes connection refused; service must swallow silently.
        await server.close(force: true);
        await expectLater(rpc.clear(), completes);
      }, _RealLoopbackHttpOverrides());
    });

    test('no-ops cleanly on unsupported platforms', () async {
      final rpc = DiscordRpcService.instance;
      rpc.debugPlatformSupportedOverride = false;

      rpc.syncTrackState(
        title: 'Mobile Track',
        artist: 'Artist',
        source: 'youtube',
        id: 'dQw4w9WgXcQ',
        playing: true,
        position: Duration.zero,
        duration: const Duration(seconds: 120),
      );
      await rpc.clear();
      await rpc.flushForTest();
      expect(posts, isEmpty);
    });
  });

  group('WinPlatformService & DesktopSettingsView integration', () {
    test('WinPlatformService.syncMediaState forwards to DiscordRpcService and dispose() clears', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final win = WinPlatformService.instance;

      win.syncMediaState(
        item: MediaItem(
          id: 'http://127.0.0.1:49999/t/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/youtube/3132',
          title: 'Starboy',
          artist: 'The Weeknd',
          artUri: Uri.parse('https://i.ytimg.com/vi/34Na4j8AVgA/hqdefault.jpg'),
          duration: const Duration(seconds: 230),
          extras: const {'source': 'youtube', 'id': '34Na4j8AVgA'},
        ),
        playing: true,
        position: const Duration(seconds: 25),
      );
      await DiscordRpcService.instance.flushForTest();

      expect(posts, hasLength(1));
      expect(posts.single.uri.toString(), 'http://127.0.0.1:49999/rpc');
      expect(posts.single.headers['X-Poly-Token'], 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
      expect(posts.single.payload['source'], 'youtube');
      expect(posts.single.payload['id'], '34Na4j8AVgA');
      expect(posts.single.payload['title'], 'Starboy');
      expect(posts.single.payload['position_ms'], 25000);
      expect(posts.single.payload['duration_ms'], 230000);

      win.dispose();
      await DiscordRpcService.instance.flushForTest();
      expect(posts, hasLength(2));
      expect(posts.last.payload['enabled'], isFalse);
    });

    testWidgets(
      'DesktopSettingsView shows Flow Discord RPC toggles on Windows/Linux, hides sub-toggle when off, and translates RU/EN',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final nav = DesktopNavController();
        nav.settingsTab = 4; // Данные и система
        addTearDown(nav.dispose);

        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: resolveAppTheme(
                presetId: flowDarkPresetId,
                accentId: 'violet',
              ),
              home: Scaffold(body: DesktopSettingsView(nav: nav)),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final rpcSwitchFinder = find.byKey(
            const ValueKey('desktop_settings_discord_rpc_switch'),
          );
          final hidePauseSwitchFinder = find.byKey(
            const ValueKey('desktop_settings_discord_hide_pause_switch'),
          );

          expect(find.text('Статус в Discord'), findsOneWidget);
          expect(find.text('Скрывать статус на паузе'), findsOneWidget);
          expect(rpcSwitchFinder, findsOneWidget);
          expect(hidePauseSwitchFinder, findsOneWidget);
          expect(
            tester.widget<PolySettingsSwitch>(rpcSwitchFinder).value,
            isTrue,
          );
          expect(
            tester.widget<PolySettingsSwitch>(hidePauseSwitchFinder).value,
            isFalse,
          );

          // Toggle "Скрывать статус на паузе" ON.
          await tester.ensureVisible(hidePauseSwitchFinder);
          await tester.pump();
          await tester.tap(hidePauseSwitchFinder);
          await tester.pump();
          expect(DiscordRpcService.instance.hideOnPause.value, isTrue);
          expect(
            fakeCore.settings[DiscordRpcService.hideOnPauseSettingKey],
            '1',
          );

          // Toggle "Статус в Discord" OFF -> persists '0', clears RPC, hides sub-toggle.
          await tester.ensureVisible(rpcSwitchFinder);
          await tester.pump();
          await tester.tap(rpcSwitchFinder);
          await tester.pump();
          await DiscordRpcService.instance.flushForTest();
          expect(DiscordRpcService.instance.enabled.value, isFalse);
          expect(fakeCore.settings[DiscordRpcService.enabledSettingKey], '0');
          expect(hidePauseSwitchFinder, findsNothing);
          expect(posts.last.payload['enabled'], isFalse);

          // Re-enable and switch to EN + Flow Paper to verify i18n & light theme.
          await tester.tap(rpcSwitchFinder);
          await tester.pump();
          expect(hidePauseSwitchFinder, findsOneWidget);

          appLang.value = 'en';
          themePreset.value = flowLightPresetId;
          await tester.pumpWidget(
            MaterialApp(
              theme: resolveAppTheme(
                presetId: flowLightPresetId,
                accentId: 'violet',
              ),
              home: Scaffold(body: DesktopSettingsView(nav: nav)),
            ),
          );
          await tester.pump();
          expect(tr('Статус в Discord'), 'Discord status');
          expect(tr('Скрывать статус на паузе'), 'Hide status when paused');
          expect(find.text('Discord status'), findsOneWidget);
          expect(find.text('Hide status when paused'), findsOneWidget);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'DesktopSettingsView hides Discord RPC toggles on non-desktop platforms',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final nav = DesktopNavController();
        nav.settingsTab = 4;
        addTearDown(nav.dispose);

        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: resolveAppTheme(
                presetId: flowDarkPresetId,
                accentId: 'violet',
              ),
              home: Scaffold(body: DesktopSettingsView(nav: nav)),
            ),
          );
          await tester.pump();
          expect(
            find.byKey(const ValueKey('desktop_settings_discord_rpc_switch')),
            findsNothing,
          );
          expect(find.text('Статус в Discord'), findsNothing);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
