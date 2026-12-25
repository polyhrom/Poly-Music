import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_hotkeys.dart';
import 'package:poly_music/desktop/desktop_mini_player.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/updater.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Ticket #54 — ExpandableReleaseNotes & ChangelogReleaseEntry', () {
    test('ChangelogReleaseEntry parses valid entries and rejects empty notes', () {
      final parsed = ChangelogReleaseEntry.fromJson({
        'version': '1.5.73',
        'channel': 'beta',
        'published_at': '2026-12-24T14:00:00Z',
        'notes': '- Fix A\n- Fix B',
      });
      expect(parsed, isNotNull);
      expect(parsed!.version, '1.5.73');
      expect(parsed.isBeta, isTrue);
      expect(parsed.notes, '- Fix A\n- Fix B');

      expect(
        ChangelogReleaseEntry.fromJson({'version': '1.5.73', 'notes': '   '}),
        isNull,
      );
      expect(
        ChangelogReleaseEntry.fromJson({'version': '', 'notes': 'something'}),
        isNull,
      );
    });

    testWidgets('ExpandableReleaseNotes expands/collapses long notes and opens history', (tester) async {
      var openedHistory = false;
      final longNotes = List.generate(
        8,
        (i) => '• Исправление #${i + 1}: подробное описание изменений.',
      ).join('\n');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 320,
                child: ExpandableReleaseNotes(
                  notes: longNotes,
                  collapsedMaxLines: 3,
                  onOpenHistory: () => openedHistory = true,
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.text('Показать полностью'), findsOneWidget);
      expect(find.text('История обновлений'), findsOneWidget);

      await tester.tap(find.text('Показать полностью'));
      await tester.pumpAndSettle();
      expect(find.text('Свернуть'), findsOneWidget);

      await tester.ensureVisible(find.text('История обновлений'));
      await tester.tap(find.text('История обновлений'));
      await tester.pump();
      expect(openedHistory, isTrue);
    });
  });

  group('Ticket #53 — Desktop Mini-Player, Game Overlay & Close Action', () {
    const channel = MethodChannel('poly/windows');
    final log = <MethodCall>[];

    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      log.clear();
      await WinPlatformService.instance.resetForTest();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        log.add(call);
        return null;
      });
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await WinPlatformService.instance.resetForTest();
      debugDefaultTargetPlatformOverride = null;
    });

    test('DesktopCloseAction parses wire values with legacy fallback', () {
      expect(DesktopCloseAction.fromWire('miniPlayer'), DesktopCloseAction.miniPlayer);
      expect(DesktopCloseAction.fromWire('tray'), DesktopCloseAction.tray);
      expect(DesktopCloseAction.fromWire('quit'), DesktopCloseAction.quit);
      expect(DesktopCloseAction.fromWire(null, fallbackTray: true), DesktopCloseAction.tray);
      expect(DesktopCloseAction.fromWire(null, fallbackTray: false), DesktopCloseAction.quit);
    });

    test('defaultGlobalHotkeys includes mini-player and click-through shortcuts', () {
      final defaults = defaultGlobalHotkeys();
      expect(defaults[GlobalHotkeyAction.toggleMiniPlayer]?.label, 'Ctrl + Alt + P');
      expect(
        defaults[GlobalHotkeyAction.toggleMiniPlayerClickThrough]?.label,
        'Ctrl + Alt + O',
      );
    });

    test('setMiniPlayerMode, game mode, click-through, and native callbacks stay in sync', () async {
      final svc = WinPlatformService.instance;

      await svc.setCloseAction(DesktopCloseAction.miniPlayer);
      expect(svc.closeAction.value, DesktopCloseAction.miniPlayer);
      expect(svc.closeToTray.value, isTrue);
      expect(
        log.any((c) =>
            c.method == 'setCloseAction' &&
            (c.arguments as Map)['action'] == 'miniPlayer'),
        isTrue,
      );

      await svc.setMiniPlayerMode(true);
      expect(svc.miniPlayerActive.value, isTrue);
      final enterCall = log.lastWhere((c) => c.method == 'setMiniPlayerMode');
      final enterArgs = enterCall.arguments as Map;
      expect(enterArgs['enabled'], isTrue);
      expect(enterArgs['alwaysOnTop'], isTrue);
      expect(enterArgs['clickThrough'], isFalse);
      expect(enterArgs['width'], 364);
      expect(enterArgs['height'], 104);

      await svc.setMiniPlayerGameMode(true);
      await svc.setMiniPlayerOpacity(0.75);
      await svc.setMiniPlayerClickThrough(true);
      expect(svc.miniPlayerGameMode.value, isTrue);
      expect(svc.miniPlayerClickThrough.value, isTrue);
      final gameArgs = log.lastWhere((c) => c.method == 'setMiniPlayerMode').arguments as Map;
      expect(gameArgs['clickThrough'], isTrue);
      expect(gameArgs['opacity'], 0.75);
      expect(gameArgs['width'], 332);
      expect(gameArgs['height'], 76);

      // Native exit callback resets both active and clickThrough
      await svc.debugHandleMethodCall(const MethodCall('onMiniPlayerChanged', false));
      expect(svc.miniPlayerActive.value, isFalse);
      expect(svc.miniPlayerClickThrough.value, isFalse);

      // Native close-to-mini-player callback re-activates mini-player
      await svc.debugHandleMethodCall(const MethodCall('onCloseToMiniPlayer'));
      await Future<void>.delayed(Duration.zero);
      expect(svc.miniPlayerActive.value, isTrue);
    });

    testWidgets('DesktopMiniPlayerView renders without overflow in standard (364x104) and game HUD (332x76)', (tester) async {
      debugDefaultTargetPlatformOverride = null;
      final svc = WinPlatformService.instance;
      svc.miniPlayerGameMode.value = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: const Center(
            child: SizedBox(
              width: 364,
              height: 104,
              child: DesktopMiniPlayerView(),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      svc.miniPlayerGameMode.value = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: const Center(
            child: SizedBox(
              width: 332,
              height: 76,
              child: DesktopMiniPlayerView(),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });
}
