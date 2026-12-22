import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/api.dart' show ApiException;
import 'package:poly_music/maintenance.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final ctrl = MaintenanceController.instance;

  setUp(() {
    ctrl.resetForTest();
  });

  tearDown(() {
    ctrl.resetForTest();
  });

  group('MaintenanceController false-positive protection', () {
    test('10 consecutive client network errors NEVER activate maintenance', () async {
      for (var i = 0; i < 10; i++) {
        ctrl.recordServerNetworkError();
      }
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.state.serverUnreachable, isFalse);
      expect(ctrl.state.shouldShowBanner, isFalse);

      // Even repeated checkNow() hitting transport/network errors (offline, VPN toggle,
      // sleep wake, airplane mode) must NEVER flip serverUnreachable = true.
      ctrl.debugStatusProbe = () async => throw ApiException('network', const {'detail': 'socket'});
      for (var i = 0; i < 10; i++) {
        final ok = await ctrl.checkNow();
        expect(ok, isFalse);
        expect(ctrl.state.isActive, isFalse);
        expect(ctrl.state.serverUnreachable, isFalse);
      }
    });

    test('single HTTP 502/503/504/521 blip NEVER activates maintenance immediately', () async {
      // 504 slow-endpoint timeout is excluded completely (no probe, no banner).
      ctrl.recordServerHttpError(504);
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.hasPendingConfirmationProbe, isFalse);

      // Single 502/503/521 blip does NOT flip serverUnreachable immediately;
      // it schedules a debounced /api/app/status confirmation probe.
      ctrl.debugStatusProbe = () async => const {
            'ok': true,
            'maintenance': {'active': false, 'message': ''},
          };
      ctrl.recordServerHttpError(502);
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.state.serverUnreachable, isFalse);
      expect(ctrl.hasPendingConfirmationProbe, isTrue);

      ctrl.recordServerHttpError(503);
      ctrl.recordServerHttpError(521);
      expect(ctrl.state.isActive, isFalse);

      // A single 504 on /api/app/status itself also NEVER triggers maintenance.
      ctrl.resetForTest();
      var now = DateTime(2026, 12, 22, 12, 0, 0);
      ctrl.debugNow = () => now;
      ctrl.debugStatusProbe = () async => throw ApiException('http_504', const {}, 504);
      await ctrl.checkNow();
      now = now.add(const Duration(seconds: 12));
      await ctrl.checkNow();
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.state.serverUnreachable, isFalse);
    });

    test('2 consecutive /api/app/status origin-down probes >= 8s apart activate and 200 OK clears', () async {
      var now = DateTime(2026, 12, 22, 12, 0, 0);
      ctrl.debugNow = () => now;

      // Probe 1: 502 -> records first failure, schedules confirmation, banner stays OFF.
      ctrl.debugStatusProbe = () async => throw ApiException('http_502', const {}, 502);
      expect(await ctrl.checkNow(), isFalse);
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.firstOriginDownProbeAt, now);

      // Probe 2 too soon (+5s < 8s): still NOT active.
      now = now.add(const Duration(seconds: 5));
      ctrl.debugStatusProbe = () async => throw ApiException('http_521', const {}, 521);
      expect(await ctrl.checkNow(), isFalse);
      expect(ctrl.state.isActive, isFalse);

      // Probe 3 at +9s (>= 8s since probe 1): 521 confirms sustained origin outage!
      now = now.add(const Duration(seconds: 4));
      expect(await ctrl.checkNow(), isFalse);
      expect(ctrl.state.isActive, isTrue);
      expect(ctrl.state.serverUnreachable, isTrue);
      expect(ctrl.state.shouldShowBanner, isTrue);

      // First 200 OK clears serverUnreachable immediately.
      ctrl.debugStatusProbe = () async => const {
            'ok': true,
            'maintenance': {'active': false, 'message': ''},
          };
      expect(await ctrl.checkNow(), isTrue);
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.state.serverUnreachable, isFalse);
      expect(ctrl.firstOriginDownProbeAt, isNull);
    });

    test('intervening success or network loss resets pending origin-down confirmation', () async {
      var now = DateTime(2026, 12, 22, 12, 0, 0);
      ctrl.debugNow = () => now;

      ctrl.debugStatusProbe = () async => throw ApiException('http_503', const {}, 503);
      await ctrl.checkNow();
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.firstOriginDownProbeAt, isNotNull);

      // Any valid response clears the pending confirmation window.
      ctrl.recordServerSuccess();
      expect(ctrl.firstOriginDownProbeAt, isNull);

      // A later single 502 after >= 8s starts fresh as probe #1 (still not active).
      now = now.add(const Duration(seconds: 10));
      ctrl.debugStatusProbe = () async => throw ApiException('http_502', const {}, 502);
      await ctrl.checkNow();
      expect(ctrl.state.isActive, isFalse);

      // Local network loss breaks consecutive origin-down confirmation too.
      now = now.add(const Duration(seconds: 5));
      ctrl.debugStatusProbe = () async => throw ApiException('network');
      await ctrl.checkNow();
      expect(ctrl.firstOriginDownProbeAt, isNull);
      expect(ctrl.state.isActive, isFalse);
    });

    test('explicit maintenance.active == true shows immediately and false clears immediately', () {
      ctrl.recordServerSuccess(payload: const {
        'ok': true,
        'maintenance': {
          'active': true,
          'message': 'Плановое обновление сервера',
        },
      });
      expect(ctrl.state.isActive, isTrue);
      expect(ctrl.state.serverFlagActive, isTrue);
      expect(ctrl.state.serverUnreachable, isFalse);
      expect(ctrl.state.shouldShowBanner, isTrue);
      expect(ctrl.state.message, 'Плановое обновление сервера');

      ctrl.recordServerSuccess(payload: const {
        'ok': true,
        'maintenance': {'active': false, 'message': ''},
      });
      expect(ctrl.state.isActive, isFalse);
      expect(ctrl.state.serverFlagActive, isFalse);
      expect(ctrl.state.shouldShowBanner, isFalse);
    });

    testWidgets('MaintenanceBanner stays hidden on blips and renders only on confirmed outage or explicit flag', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                MaintenanceBanner(desktop: true),
                Expanded(child: SizedBox.shrink()),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Тех. работы'), findsNothing);

      // 10 network errors + single 502 + 504 -> banner remains completely hidden.
      for (var i = 0; i < 10; i++) {
        ctrl.recordServerNetworkError();
      }
      ctrl.recordServerHttpError(502);
      ctrl.recordServerHttpError(504);
      await tester.pump();
      expect(find.text('Тех. работы'), findsNothing);

      // Explicit flag activates immediately.
      ctrl.recordServerSuccess(payload: const {
        'ok': true,
        'maintenance': {'active': true, 'message': 'Обновляем базу'},
      });
      await tester.pump();
      expect(find.text('Тех. работы'), findsOneWidget);
      expect(find.textContaining('Обновляем базу'), findsOneWidget);
    });
  });
}
