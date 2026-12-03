import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/updater.dart';

void main() {
  const sampleShaA =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const sampleShaW =
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  const sampleShaDeb =
      'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
  const sampleShaApp =
      'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';

  final serverPayload = <String, dynamic>{
    'version_code': 2094,
    'version_name': '1.4.68',
    'notes': 'Android notes',
    'url': '/download/poly-music-1.4.68.apk',
    'sha256': sampleShaA,
    'channel': 'stable',
    'patches': {
      '1111111111111111111111111111111111111111111111111111111111111111': {
        'url': '/download/poly-music-1.4.68.apk.from-1111111111111111.zst',
        'size': 2000000,
      },
    },
    'windows_url': '/download/PolyMusic-1.4.68+94.exe',
    'linux_deb_url': '/download/polymusic_1.4.68-94_amd64.deb',
    'linux_appimage_url': '/download/PolyMusic-1.4.68-x86_64.AppImage',
    'windows': {
      'version_code': 2094,
      'version_name': '1.4.68',
      'notes': 'Windows notes',
      'url': '/download/PolyMusic-1.4.68+94.exe',
      'sha256': sampleShaW,
      'channel': 'stable',
    },
    'linux': {
      'version_code': 2093,
      'version_name': '1.4.67',
      'notes': 'Linux notes',
      'deb_url': '/download/polymusic_1.4.67-93_amd64.deb',
      'deb_sha256': sampleShaDeb,
      'appimage_url': '/download/PolyMusic-1.4.67-x86_64.AppImage',
      'appimage_sha256': sampleShaApp,
      'channel': 'stable',
    },
  };

  group('resolvePlatformRelease', () {
    test('selects Android APK and patches on Android', () {
      final r = resolvePlatformRelease(
        serverPayload,
        platformOverride: TargetPlatform.android,
      );
      expect(r, isNotNull);
      expect(r!.kind, UpdateArtifactKind.androidApk);
      expect(r.versionCode, 2094);
      expect(r.buildNumber, 94);
      expect(r.url, '/download/poly-music-1.4.68.apk');
      expect(r.sha256, sampleShaA);
      expect(r.hasValidSha256, isTrue);
      expect(r.patches, isNotEmpty);
    });

    test('selects Windows EXE and never leaks Android when windows missing', () {
      final r = resolvePlatformRelease(
        serverPayload,
        platformOverride: TargetPlatform.windows,
      );
      expect(r, isNotNull);
      expect(r!.kind, UpdateArtifactKind.windowsExe);
      expect(r.versionCode, 2094);
      expect(r.url, '/download/PolyMusic-1.4.68+94.exe');
      expect(r.sha256, sampleShaW);

      final withoutWin = Map<String, dynamic>.from(serverPayload)
        ..['windows'] = null;
      expect(
        resolvePlatformRelease(
          withoutWin,
          platformOverride: TargetPlatform.windows,
        ),
        isNull,
      );
    });

    test('selects Linux .deb when not running from AppImage', () {
      final r = resolvePlatformRelease(
        serverPayload,
        platformOverride: TargetPlatform.linux,
        isAppImageOverride: false,
      );
      expect(r, isNotNull);
      expect(r!.kind, UpdateArtifactKind.linuxDeb);
      expect(r.versionCode, 2093);
      expect(r.buildNumber, 93);
      expect(r.url, '/download/polymusic_1.4.67-93_amd64.deb');
      expect(r.sha256, sampleShaDeb);
    });

    test('selects Linux AppImage when running from AppImage', () {
      final r = resolvePlatformRelease(
        serverPayload,
        platformOverride: TargetPlatform.linux,
        isAppImageOverride: true,
      );
      expect(r, isNotNull);
      expect(r!.kind, UpdateArtifactKind.linuxAppImage);
      expect(r.versionCode, 2093);
      expect(r.url, '/download/PolyMusic-1.4.67-x86_64.AppImage');
      expect(r.sha256, sampleShaApp);
    });

    test('rejects off-origin URLs', () {
      final bad = <String, dynamic>{
        'windows': {
          'version_code': 2095,
          'version_name': '1.4.69',
          'url': 'https://evil.example/PolyMusic.exe',
          'sha256': sampleShaW,
        },
      };
      expect(
        resolvePlatformRelease(bad, platformOverride: TargetPlatform.windows),
        isNull,
      );
    });
  });

  group('build number helpers', () {
    test('remoteAppBuild strips 2000 offset monotonically', () {
      expect(remoteAppBuild(2093), 93);
      expect(remoteAppBuild(2094), 94);
      expect(remoteAppBuild(3005), 1005);
      expect(remoteAppBuild(94), 94);
    });
  });

  group('Windows zero-shell relaunch & launcher swap', () {
    test('buildWindowsRelaunchSpec launches exe directly with POLY_WAIT_PID', () {
      final exePath = Platform.isWindows
          ? r'C:\Users\Test\Desktop\PolyMusic.exe'
          : '/tmp/poly_test/PolyMusic.exe';
      final spec = buildWindowsRelaunchSpec(exePath, waitPid: 4242);

      expect(spec.executable, exePath);
      expect(spec.executable.toLowerCase(), isNot(contains('powershell')));
      expect(spec.executable.toLowerCase(), isNot(contains('cmd.exe')));
      expect(spec.arguments, isEmpty);
      expect(spec.workingDirectory, File(exePath).parent.path);
      expect(spec.environment, <String, String>{'POLY_WAIT_PID': '4242'});

      final defaultSpec = buildWindowsRelaunchSpec(exePath);
      expect(defaultSpec.environment['POLY_WAIT_PID'], '$pid');
    });

    test('replaceWindowsLauncherFile retries 12x by default and swaps cleanly',
        () async {
      expect(kWindowsLauncherReplaceAttempts, 12);
      expect(
        kWindowsLauncherReplaceRetryDelay,
        const Duration(milliseconds: 250),
      );

      final tmpDir = await Directory.systemTemp.createTemp('poly_updater_test_');
      addTearDown(() async {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final launcher = File('${tmpDir.path}${Platform.pathSeparator}PolyMusic.exe');
      final downloaded =
          File('${tmpDir.path}${Platform.pathSeparator}PolyMusic-update-2095.exe');
      final staleOld = File('${launcher.path}.poly-old');
      await launcher.writeAsString('old-launcher-bytes');
      await downloaded.writeAsString('new-launcher-bytes');
      await staleOld.writeAsString('stale-backup');

      final ok = await replaceWindowsLauncherFile(
        downloaded,
        launcher.path,
        retryDelay: const Duration(milliseconds: 1),
      );
      expect(ok, isTrue);
      expect(await launcher.readAsString(), 'new-launcher-bytes');
      expect(File('${launcher.path}.poly-new').existsSync(), isFalse);
      // Wait briefly for unawaited background deletion of .poly-old.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(staleOld.existsSync(), isFalse);
    });

    test('replaceWindowsLauncherFile returns false when target is missing',
        () async {
      final tmpDir = await Directory.systemTemp.createTemp('poly_updater_miss_');
      addTearDown(() async {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final missingTarget =
          '${tmpDir.path}${Platform.pathSeparator}DoesNotExist.exe';
      final downloaded =
          File('${tmpDir.path}${Platform.pathSeparator}PolyMusic-update.exe');
      await downloaded.writeAsString('payload');

      final ok = await replaceWindowsLauncherFile(
        downloaded,
        missingTarget,
        retryDelay: const Duration(milliseconds: 1),
      );
      expect(ok, isFalse);
      expect(File('$missingTarget.poly-new').existsSync(), isFalse);
    });

    test(
      'relaunchUpdatedApp launches exe directly and shuts down cleanly on Windows',
      () async {
        final updater = AppUpdater.instance;
        addTearDown(updater.debugResetRelaunchHooks);

        final events = <String>[];
        WindowsRelaunchSpec? launchedSpec;
        int? exitCode;

        const targetExe = r'C:\PolyTest\PolyMusic.exe';
        updater.debugSetRelaunchExePath(targetExe);
        updater.debugWindowsRelaunchExitDelay = Duration.zero;
        updater.debugWindowsProcessStarter = (spec) async {
          launchedSpec = spec;
          events.add('start');
        };
        updater.onBeforeRelaunchExit = () async {
          events.add('beforeExit');
        };
        updater.debugWindowsQuitApp = () async {
          events.add('quitApp');
        };
        updater.debugExitProcess = (code) {
          exitCode = code;
          events.add('exit:$code');
        };

        await updater.relaunchUpdatedApp();

        expect(launchedSpec, isNotNull);
        expect(launchedSpec!.executable, targetExe);
        expect(launchedSpec!.arguments, isEmpty);
        expect(launchedSpec!.workingDirectory, r'C:\PolyTest');
        expect(launchedSpec!.environment, <String, String>{'POLY_WAIT_PID': '$pid'});
        expect(events, <String>['start', 'beforeExit', 'quitApp', 'exit:0']);
        expect(exitCode, 0);
      },
      skip: !Platform.isWindows,
    );

    test(
      'relaunchUpdatedApp does not quit or exit if native launch throws on Windows',
      () async {
        final updater = AppUpdater.instance;
        addTearDown(updater.debugResetRelaunchHooks);

        var quitCalled = false;
        var exitCalled = false;

        updater.debugSetRelaunchExePath(r'C:\PolyTest\Missing.exe');
        updater.debugWindowsRelaunchExitDelay = Duration.zero;
        updater.debugWindowsProcessStarter = (_) async {
          throw const ProcessException(r'C:\PolyTest\Missing.exe', <String>[]);
        };
        updater.debugWindowsQuitApp = () async {
          quitCalled = true;
        };
        updater.debugExitProcess = (_) {
          exitCalled = true;
        };

        await updater.relaunchUpdatedApp();

        expect(quitCalled, isFalse);
        expect(exitCalled, isFalse);
        expect(updater.stage, UpdateStage.error);
      },
      skip: !Platform.isWindows,
    );
  });
}
