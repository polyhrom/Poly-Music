import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/platform_power_net.dart';

class _RealLoopbackHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(PlatformPowerNet.channelName);

  Future<void> clearMockChannel() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  List<MethodCall> installPowerNetChannelSpy() {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'setPlaybackLocks') return true;
      if (call.method == 'isIgnoringBatteryOptimizations') return false;
      if (call.method == 'requestIgnoreBatteryOptimizations') return true;
      return null;
    });
    return calls;
  }

  tearDown(() async {
    await PlatformPowerNet.instance.resetForTest();
    await clearMockChannel();
    debugDefaultTargetPlatformOverride = null;
  });

  group('PlatformPowerNet playback lock state machine', () {
    test('isActivePlaybackState treats playing, buffering, and loading as active', () {
      expect(
        PlatformPowerNet.isActivePlaybackState(
          PlaybackState(playing: true, processingState: AudioProcessingState.ready),
        ),
        isTrue,
      );
      expect(
        PlatformPowerNet.isActivePlaybackState(
          PlaybackState(playing: false, processingState: AudioProcessingState.buffering),
        ),
        isTrue,
      );
      expect(
        PlatformPowerNet.isActivePlaybackState(
          PlaybackState(playing: false, processingState: AudioProcessingState.loading),
        ),
        isTrue,
      );
      expect(
        PlatformPowerNet.isActivePlaybackState(
          PlaybackState(playing: false, processingState: AudioProcessingState.ready),
        ),
        isFalse,
      );
      expect(
        PlatformPowerNet.isActivePlaybackState(
          PlaybackState(playing: false, processingState: AudioProcessingState.idle),
        ),
        isFalse,
      );
      expect(
        PlatformPowerNet.isActivePlaybackState(
          PlaybackState(playing: false, processingState: AudioProcessingState.completed),
        ),
        isFalse,
      );
      expect(
        PlatformPowerNet.isActivePlaybackState(
          PlaybackState(playing: false, processingState: AudioProcessingState.error),
        ),
        isFalse,
      );
    });

    for (final platform in const [
      TargetPlatform.android,
      TargetPlatform.windows,
      TargetPlatform.linux,
    ]) {
      test(
        'subscribes to playbackState and deduplicates setPlaybackLocks on $platform',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          final calls = installPowerNetChannelSpy();
          final ctrl = StreamController<PlaybackState>.broadcast();
          addTearDown(ctrl.close);

          await PlatformPowerNet.init(
            playbackStateStream: ctrl.stream,
            initialPlaybackState: PlaybackState(
              playing: false,
              processingState: AudioProcessingState.idle,
            ),
          );

          expect(calls, hasLength(1));
          expect(calls.last.method, 'setPlaybackLocks');
          expect(calls.last.arguments, {'active': false});

          // Transition to loading -> buffering -> playing keeps lock active with 1 call.
          ctrl.add(PlaybackState(
            playing: false,
            processingState: AudioProcessingState.loading,
          ));
          ctrl.add(PlaybackState(
            playing: false,
            processingState: AudioProcessingState.buffering,
          ));
          ctrl.add(PlaybackState(
            playing: true,
            processingState: AudioProcessingState.ready,
          ));
          await Future<void>.delayed(Duration.zero);

          final lockCalls =
              calls.where((c) => c.method == 'setPlaybackLocks').toList();
          expect(lockCalls, hasLength(2));
          expect(lockCalls[1].arguments, {'active': true});

          // Pause -> releases lock immediately.
          ctrl.add(PlaybackState(
            playing: false,
            processingState: AudioProcessingState.ready,
          ));
          await Future<void>.delayed(Duration.zero);

          final afterPause =
              calls.where((c) => c.method == 'setPlaybackLocks').toList();
          expect(afterPause, hasLength(3));
          expect(afterPause[2].arguments, {'active': false});

          // Duplicate paused/idle events do not spam the channel.
          ctrl.add(PlaybackState(
            playing: false,
            processingState: AudioProcessingState.idle,
          ));
          await Future<void>.delayed(Duration.zero);
          expect(
            calls.where((c) => c.method == 'setPlaybackLocks'),
            hasLength(3),
          );
        },
      );
    }

    test('is a safe no-op on Web and unsupported platforms without crashing', () async {
      final calls = installPowerNetChannelSpy();
      PlatformPowerNet.instance.debugForceWebOverride = true;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      final ctrl = StreamController<PlaybackState>.broadcast();
      addTearDown(ctrl.close);

      await PlatformPowerNet.init(playbackStateStream: ctrl.stream);
      await PlatformPowerNet.setPlaybackActive(true);
      ctrl.add(PlaybackState(
        playing: true,
        processingState: AudioProcessingState.ready,
      ));
      await Future<void>.delayed(Duration.zero);

      expect(calls, isEmpty);
      expect(await PlatformPowerNet.isIgnoringBatteryOptimizations(), isTrue);
      expect(await PlatformPowerNet.requestIgnoreBatteryOptimizations(), isFalse);
    });

    test('never throws when native MethodChannel handler is missing', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await clearMockChannel();

      await PlatformPowerNet.init();
      await expectLater(PlatformPowerNet.setPlaybackActive(true), completes);
      await expectLater(PlatformPowerNet.setPlaybackActive(false), completes);
    });
  });

  group('PlatformPowerNet proxy endpoint parsing & net-reset / system-resume pipeline', () {
    test('parseProxyEndpoint validates strict loopback /t/<token> URLs', () {
      const tok = '0123456789abcdef0123456789abcdef';
      final ok = PlatformPowerNet.parseProxyEndpoint(
        'http://127.0.0.1:43210/t/$tok/soundcloud/68747470',
      );
      expect(ok, isNotNull);
      expect(ok!.port, 43210);
      expect(ok.token, tok);

      // Reject non-loopback, non-http, short tokens, and wrong routes.
      expect(
        PlatformPowerNet.parseProxyEndpoint('http://192.168.1.5:43210/t/$tok/yt/1234'),
        isNull,
      );
      expect(
        PlatformPowerNet.parseProxyEndpoint('https://127.0.0.1:43210/t/$tok/yt/1234'),
        isNull,
      );
      expect(
        PlatformPowerNet.parseProxyEndpoint('http://127.0.0.1:43210/t/short/yt/1234'),
        isNull,
      );
      expect(
        PlatformPowerNet.parseProxyEndpoint('http://127.0.0.1:43210/p/$tok/0'),
        isNull,
      );
      expect(PlatformPowerNet.parseProxyEndpoint(''), isNull);
      expect(PlatformPowerNet.parseProxyEndpoint(null), isNull);
    });

    test(
      'debounces rapid onNetworkChanged / onSystemResume bursts into a single ordered pool flush',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        installPowerNetChannelSpy();

        const tok = 'abcdef0123456789abcdef0123456789';
        final events = <String>[];
        Uri? postedUri;
        Map<String, String>? postedHeaders;

        final power = PlatformPowerNet.instance;
        power.debugDebounceDuration = const Duration(milliseconds: 60);
        power.debugOnRefreshSystemProxy = () async {
          events.add('refresh_proxy');
        };
        power.debugOnResetHttpClient = () {
          events.add('reset_http');
        };
        power.debugPostNetReset = (uri, headers) async {
          postedUri = uri;
          postedHeaders = headers;
          events.add('post_net_reset');
        };
        power.debugOnPokeWs = () {
          events.add('poke_ws');
        };

        await PlatformPowerNet.init(
          proxyUrlProvider: () =>
              'http://127.0.0.1:49152/t/$tok/youtube/616263',
        );

        // Fire 4 burst events inside the debounce window.
        await power.debugHandleMethodCall(
          const MethodCall('onNetworkChanged', {'reason': 'network_switched'}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await power.debugHandleMethodCall(
          const MethodCall('onNetworkChanged', {'reason': 'vpn_changed'}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await power.debugHandleMethodCall(
          const MethodCall('onSystemResume', {'reason': 'resume_automatic'}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await power.debugHandleMethodCall(
          const MethodCall('onSystemResume', {'reason': 'resume_suspend'}),
        );

        // Still inside debounce window -> nothing flushed yet.
        expect(events, isEmpty);

        // After debounce settles -> exactly ONE ordered flush.
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(
          events,
          ['refresh_proxy', 'reset_http', 'post_net_reset', 'poke_ws'],
        );
        expect(
          postedUri.toString(),
          'http://127.0.0.1:49152/net-reset/$tok',
        );
        expect(postedHeaders?['X-Poly-Token'], tok);
      },
    );

    test(
      'default debounce duration is 800ms as specified',
      () {
        expect(
          PlatformPowerNet.defaultDebounceDuration,
          const Duration(milliseconds: 800),
        );
        expect(
          PlatformPowerNet.instance.debugDebounceDuration,
          const Duration(milliseconds: 800),
        );
      },
    );

    test(
      'sends real loopback POST /net-reset/<tok> via direct HttpClient and tolerates 204 No Content',
      () async {
        await HttpOverrides.runZoned(() async {
          debugDefaultTargetPlatformOverride = TargetPlatform.windows;
          installPowerNetChannelSpy();

          const tok = 'fedcba9876543210fedcba9876543210';
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));

          final received = <({String method, String path, String? tokenHeader})>[];
          final hitCompleter = Completer<void>();
          server.listen((req) async {
            received.add((
              method: req.method,
              path: req.uri.path,
              tokenHeader: req.headers.value('x-poly-token'),
            ));
            req.response.statusCode = HttpStatus.noContent;
            await req.response.close();
            if (!hitCompleter.isCompleted) hitCompleter.complete();
          });

          var httpResetCount = 0;
          var wsPokeCount = 0;
          final power = PlatformPowerNet.instance;
          power.debugDebounceDuration = const Duration(milliseconds: 20);
          power.debugOnRefreshSystemProxy = () async {};
          power.debugOnResetHttpClient = () => httpResetCount++;
          power.debugOnPokeWs = () => wsPokeCount++;

          await PlatformPowerNet.init(
            proxyUrlProvider: () =>
                'http://127.0.0.1:${server.port}/t/$tok/youtube/303030',
          );

          await power.debugHandleMethodCall(
            const MethodCall('onSystemResume', {'reason': 'resume_suspend'}),
          );

          await hitCompleter.future.timeout(const Duration(seconds: 3));
          await Future<void>.delayed(const Duration(milliseconds: 30));

          expect(received, hasLength(1));
          expect(received.single.method, 'POST');
          expect(received.single.path, '/net-reset/$tok');
          expect(received.single.tokenHeader, tok);
          expect(httpResetCount, 1);
          expect(wsPokeCount, 1);
        }, createHttpClient: (_) => _RealLoopbackHttpOverrides().createHttpClient(null));
      },
    );

    test(
      'continues flushing HTTP and WS even if proxy endpoint resolution or POST fails',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        installPowerNetChannelSpy();

        var httpResetCount = 0;
        var wsPokeCount = 0;
        final power = PlatformPowerNet.instance;
        power.debugDebounceDuration = const Duration(milliseconds: 20);
        power.debugOnRefreshSystemProxy = () async {
          throw StateError('proxy lookup failed');
        };
        power.debugOnResetHttpClient = () => httpResetCount++;
        power.debugResolveProxyEndpoint = () async =>
            (port: 49999, token: '0123456789abcdef0123456789abcdef');
        power.debugPostNetReset = (_, _) async {
          throw const SocketException('connection refused');
        };
        power.debugOnPokeWs = () => wsPokeCount++;

        await PlatformPowerNet.init();
        await power.debugHandleMethodCall(
          const MethodCall('onSystemResume', {'reason': 'prepare_for_sleep_false'}),
        );

        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(httpResetCount, 1);
        expect(wsPokeCount, 1);
      },
    );
  });

  group('Native OS wiring contract checks', () {
    String flutterRoot() => Directory.current.path.endsWith('flutter_app')
        ? Directory.current.path
        : '${Directory.current.path}/flutter_app';

    test('AndroidManifest.xml declares WAKE_LOCK, ACCESS_NETWORK_STATE, and REQUEST_IGNORE_BATTERY_OPTIMIZATIONS', () {
      final manifest = File(
        '${flutterRoot()}/android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, contains('android.permission.WAKE_LOCK'));
      expect(manifest, contains('android.permission.ACCESS_NETWORK_STATE'));
      expect(
        manifest,
        contains('android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS'),
      );
    });

    test('MainActivity.kt exposes process-wide PolyPowerNetHost on poly.music/power_net', () {
      final kt = File(
        '${flutterRoot()}/android/app/src/main/kotlin/com/polyhrom/poly_music/MainActivity.kt',
      ).readAsStringSync();
      expect(kt, contains('poly.music/power_net'));
      expect(kt, contains('WIFI_MODE_FULL_LOW_LATENCY'));
      expect(kt, contains('WIFI_MODE_FULL_HIGH_PERF'));
      expect(kt, contains('PARTIAL_WAKE_LOCK'));
      expect(kt, contains('registerDefaultNetworkCallback'));
      expect(kt, contains('onNetworkChanged'));
      expect(kt, contains('setPlaybackLocks'));
    });

    test('Windows flutter_window.cpp wires SetThreadExecutionState and WM_POWERBROADCAST onSystemResume', () {
      final cpp = File(
        '${flutterRoot()}/windows/runner/flutter_window.cpp',
      ).readAsStringSync();
      expect(cpp, contains('poly.music/power_net'));
      expect(cpp, contains('SetThreadExecutionState'));
      expect(cpp, contains('ES_CONTINUOUS | ES_SYSTEM_REQUIRED'));
      expect(cpp, contains('PBT_APMRESUMEAUTOMATIC'));
      expect(cpp, contains('PBT_APMRESUMESUSPEND'));
      expect(cpp, contains('onSystemResume'));
    });

    test('Linux my_application.cc wires systemd-logind sleep Inhibit and PrepareForSleep(false)', () {
      final cc = File(
        '${flutterRoot()}/linux/runner/my_application.cc',
      ).readAsStringSync();
      expect(cc, contains('poly.music/power_net'));
      expect(cc, contains('org.freedesktop.login1.Manager'));
      expect(cc, contains('"Inhibit"'));
      expect(cc, contains('"PrepareForSleep"'));
      expect(cc, contains('onSystemResume'));
      expect(cc, contains('setPlaybackLocks'));
    });
  });
}
