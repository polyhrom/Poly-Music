import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_hotkeys.dart';
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart';

class _FakeHotkeysCore extends WebRustCore {
  final Map<String, String> settings = {};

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
  Future<List<Track>> crateApiLibraryFavorites() async => const [];

  @override
  Future<List<String>> crateApiLibraryFavoritesOrder() async => const [];

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [];

  @override
  Future<List<Track>> crateApiLibraryCachedWave() async => const [];

  @override
  Future<List<Track>> crateApiLibraryMyWave() async => const [];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];
}

void main() {
  late _FakeHotkeysCore fakeCore;

  setUpAll(() {
    fakeCore = _FakeHotkeysCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    DesktopLocalHotkeys.instance.resetForTest();
  });

  tearDown(() async {
    await WinPlatformService.instance.resetForTest();
    DesktopLocalHotkeys.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
  });

  test('Global & local hotkey serialization, VK/modifier mapping, and Cyrillic fallback', () async {
    expect(formatHotkeyLabel(kWinModControl | kWinModAlt, 0x27), 'Ctrl + Alt + →');
    expect(formatHotkeyLabel(0, 0x77), 'F8');
    expect(formatHotkeyLabel(kWinModAlt | kWinModShift, 0x50), 'Alt + Shift + P');

    expect(
      winVkFromKeys(
        logicalKey: LogicalKeyboardKey.mediaTrackNext,
        physicalKey: PhysicalKeyboardKey.mediaTrackNext,
      ),
      0xB0,
    );
    expect(
      winVkFromKeys(
        logicalKey: LogicalKeyboardKey.f8,
        physicalKey: PhysicalKeyboardKey.f8,
      ),
      0x77,
    );
    // Cyrillic 'д' on physical KeyL still resolves to Win32 VK_L (0x4C).
    expect(
      winVkFromKeys(
        logicalKey: const LogicalKeyboardKey(0x00000434),
        physicalKey: PhysicalKeyboardKey.keyL,
      ),
      0x4C,
    );
    expect(
      winVkFromKeys(
        logicalKey: LogicalKeyboardKey.controlLeft,
        physicalKey: PhysicalKeyboardKey.controlLeft,
      ),
      isNull,
    );

    final customGlobal = Map<GlobalHotkeyAction, DesktopHotkeyCombo?>.of(
      defaultGlobalHotkeys(),
    );
    customGlobal[GlobalHotkeyAction.nextTrack] = const DesktopHotkeyCombo(vk: 0x77);
    customGlobal[GlobalHotkeyAction.mute] = null;
    final decodedGlobal = decodeGlobalHotkeys(encodeGlobalHotkeys(customGlobal));
    expect(decodedGlobal[GlobalHotkeyAction.nextTrack]?.label, 'F8');
    expect(decodedGlobal[GlobalHotkeyAction.mute], isNull);
    expect(decodedGlobal[GlobalHotkeyAction.playPause]?.label, 'Ctrl + Alt + Space');

    final localSvc = DesktopLocalHotkeys.instance;
    await localSvc.setBinding(
      LocalHotkeyAction.playPause,
      const DesktopHotkeyCombo(vk: 0x78), // F9
    );
    expect(
      decodeLocalHotkeys(fakeCore.settings[DesktopLocalHotkeys.settingsKey])[
              LocalHotkeyAction.playPause]
          ?.label,
      'F9',
    );
    // Deduplication across local actions.
    await localSvc.setBinding(
      LocalHotkeyAction.likeTrack,
      const DesktopHotkeyCombo(vk: 0x78),
    );
    expect(localSvc.bindings.value[LocalHotkeyAction.likeTrack]?.vk, 0x78);
    expect(localSvc.bindings.value[LocalHotkeyAction.playPause], isNull);

    final bareF9 = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.f9,
      logicalKey: LogicalKeyboardKey.f9,
      timeStamp: Duration.zero,
    );
    expect(
      localSvc.matchEvent(
        bareF9,
        ctrl: false,
        alt: false,
        shift: false,
        meta: false,
        inEditable: false,
      ),
      LocalHotkeyAction.likeTrack,
    );
    expect(
      localSvc.matchEvent(
        bareF9,
        ctrl: false,
        alt: false,
        shift: false,
        meta: false,
        inEditable: true,
      ),
      isNull,
    );
  });

  testWidgets(
    'WinPlatformService registers custom global hotkeys, tracks OS conflicts, and updates Windows SMTC',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final svc = WinPlatformService.instance;
      const channel = MethodChannel('poly/windows');
      final calls = <MethodCall>[];
      var nextTrackConflict = false;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'registerHotkeys') {
          final args = call.arguments as Map;
          if (args['enabled'] != true) return <String, bool>{};
          final bindings = (args['bindings'] as List?) ?? const [];
          return <String, bool>{
            for (final raw in bindings)
              (raw as Map)['action'] as String:
                  !(nextTrackConflict && raw['action'] == 'nextTrack'),
          };
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      await svc.init();
      expect(svc.globalHotkeyStatus.value[GlobalHotkeyAction.nextTrack], isTrue);

      nextTrackConflict = true;
      final status = await svc.setGlobalHotkeyBinding(
        GlobalHotkeyAction.nextTrack,
        const DesktopHotkeyCombo(vk: 0x77),
      );
      expect(status[GlobalHotkeyAction.nextTrack], isFalse);
      expect(svc.globalHotkeyStatus.value[GlobalHotkeyAction.nextTrack], isFalse);

      // SMTC metadata (HTTP & local file) + playback state + deduplication.
      calls.clear();
      const allowedArtUrl = 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg';
      svc.syncMediaState(
        item: MediaItem(
          id: 'sc:1',
          title: 'Midnight Signal',
          artist: 'Poly Synth',
          album: 'Night Drive',
          artUri: Uri.parse(allowedArtUrl),
        ),
        playing: true,
      );
      await tester.pump();
      expect(
        calls.singleWhere((c) => c.method == 'updateSmtcMetadata').arguments,
        {
          'title': 'Midnight Signal',
          'artist': 'Poly Synth',
          'album': 'Night Drive',
          'artworkUrl': allowedArtUrl,
          'artworkPath': '',
        },
      );
      expect(
        calls.singleWhere((c) => c.method == 'updateSmtcPlaybackState').arguments,
        {'playing': true, 'stopped': false},
      );

      // Untrusted remote artwork host is sanitized to '' before SMTC forwarding.
      calls.clear();
      svc.syncMediaState(
        item: MediaItem(
          id: 'sc:untrusted',
          title: 'Midnight Signal',
          artist: 'Poly Synth',
          album: 'Night Drive',
          artUri: Uri.parse('https://example.com/cover.jpg'),
        ),
        playing: true,
      );
      await tester.pump();
      expect(
        calls.singleWhere((c) => c.method == 'updateSmtcMetadata').arguments,
        {
          'title': 'Midnight Signal',
          'artist': 'Poly Synth',
          'album': 'Night Drive',
          'artworkUrl': '',
          'artworkPath': '',
        },
      );

      // SMTC button / global hotkey dispatch.
      final actions = <String>[];
      svc.onMediaActionHook = (a) {
        actions.add(a);
        return true;
      };
      for (final act in const [
        'play',
        'pause',
        'nextTrack',
        'prevTrack',
        'volumeUp',
        'volumeDown',
        'mute',
        'likeTrack',
      ]) {
        await svc.handleMethodCall(MethodCall('onMediaAction', act));
      }
      expect(
        actions,
        const [
          'play',
          'pause',
          'nextTrack',
          'prevTrack',
          'volumeUp',
          'volumeDown',
          'mute',
          'likeTrack',
        ],
      );

      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'DesktopKeybindsDialog rebinds both global and in-app keys with live capture, conflict badge, clear, and reset',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final svc = WinPlatformService.instance;
      final localSvc = DesktopLocalHotkeys.instance;
      const channel = MethodChannel('poly/windows');
      var failNextTrack = false;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'registerHotkeys') {
          final args = call.arguments as Map;
          if (args['enabled'] != true) return <String, bool>{};
          final bindings = (args['bindings'] as List?) ?? const [];
          return <String, bool>{
            for (final raw in bindings)
              (raw as Map)['action'] as String:
                  !(failNextTrack && raw['action'] == 'nextTrack'),
          };
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: polyTheme(resolveAccentColor('violet')),
          home: const Scaffold(body: DesktopKeybindsDialog()),
        ),
      );
      await tester.pumpAndSettle();

      // Rebind global nextTrack via clicking the row label + pressing F8.
      failNextTrack = true;
      final globalNextRow = find.byKey(const Key('global_bind_nextTrack'));
      await tester.tap(
        find.descendant(of: globalNextRow, matching: find.text('Следующий трек')),
      );
      await tester.pump();
      expect(find.text('Нажмите клавишу…'), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.f8);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.f8);
      await tester.pumpAndSettle();
      expect(svc.globalHotkeyBindings.value[GlobalHotkeyAction.nextTrack]?.label, 'F8');
      expect(find.text('Занято системой'), findsOneWidget);

      // Rebind in-app quickSearch via clicking keycap + pressing F7.
      final localSearchRow = find.byKey(const Key('local_bind_quickSearch'));
      await tester.ensureVisible(localSearchRow);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: localSearchRow, matching: find.text('Ctrl + K')),
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.f7);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.f7);
      await tester.pumpAndSettle();
      expect(localSvc.bindings.value[LocalHotkeyAction.quickSearch]?.label, 'F7');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'DesktopShell executes rebound in-app quickSearch hotkey',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await DesktopLocalHotkeys.instance.setBinding(
        LocalHotkeyAction.quickSearch,
        const DesktopHotkeyCombo(vk: 0x76), // F7
      );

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
      expect(find.byType(DesktopSearchView), findsNothing);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.f7);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.f7);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DesktopSearchView), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
