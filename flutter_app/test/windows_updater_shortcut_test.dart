import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/updater.dart';

/// Creates a temporary test workspace outside `%LOCALAPPDATA%\Temp` so tests
/// exercise the real [isEphemeralWindowsLauncherPath] logic (which rightly
/// treats `AppData\Local\Temp` launchers as ephemeral).
Future<Directory> _createNonTempTestDir(String prefix) async {
  final root = Directory(
    '${Directory.current.path}${Platform.pathSeparator}.dart_tool${Platform.pathSeparator}test_tmp',
  );
  await root.create(recursive: true);
  return root.createTemp(prefix);
}

void main() {
  group('Windows taskbar shortcut & stable launcher path (Ticket #39)', () {
    test('isEphemeralWindowsLauncherPath flags runtime/v-* and ota_update paths', () {
      expect(isEphemeralWindowsLauncherPath(''), isTrue);
      expect(
        isEphemeralWindowsLauncherPath(
          r'C:\Users\Alice\AppData\Local\PolyMusic\runtime\v-1a2b3c4d\poly_music.exe',
        ),
        isTrue,
      );
      expect(
        isEphemeralWindowsLauncherPath(
          r'C:\Users\Alice\AppData\Roaming\com.polyhrom\poly_music\ota_update\PolyMusic-update-2185.exe',
        ),
        isTrue,
      );
      expect(
        isEphemeralWindowsLauncherPath(
          r'C:\Users\Alice\AppData\Local\Temp\PolyMusic.exe',
        ),
        isTrue,
      );
      expect(
        isEphemeralWindowsLauncherPath(
          r'C:\Users\Alice\Desktop\PolyMusic.exe',
        ),
        isFalse,
      );
      expect(
        isEphemeralWindowsLauncherPath(
          r'C:\Users\Alice\Downloads\PolyMusic-1.5.56+183.exe',
        ),
        isFalse,
      );
      expect(
        isEphemeralWindowsLauncherPath(
          r'C:\Users\Alice\AppData\Local\PolyMusic\PolyMusic.exe',
        ),
        isFalse,
      );
    });

    test('resolveWindowsLauncherTarget preserves exact user POLY_LAUNCHER_EXE path', () {
      const userExe = r'D:\Apps\PolyMusic-1.5.56+183.exe';
      const canonical = r'C:\Users\Alice\AppData\Local\PolyMusic\PolyMusic.exe';

      final res = resolveWindowsLauncherTarget(
        envLauncherExe: userExe,
        persistedLauncherPath: r'C:\Other\PolyMusic.exe',
        canonicalPath: canonical,
        fileExists: (p) => p == userExe,
      );

      expect(res.primaryTarget, userExe);
      expect(res.allowCreatePrimary, isFalse);
      expect(res.canonicalFallback, canonical);
    });

    test('resolveWindowsLauncherTarget ignores ephemeral env and recovers persisted launcher', () {
      const ephemeral =
          r'C:\Users\Alice\AppData\Roaming\poly\ota_update\PolyMusic-update-2185.exe';
      const persisted = r'C:\Users\Alice\Desktop\PolyMusic.exe';
      const canonical = r'C:\Users\Alice\AppData\Local\PolyMusic\PolyMusic.exe';

      final res = resolveWindowsLauncherTarget(
        envLauncherExe: ephemeral,
        persistedLauncherPath: persisted,
        canonicalPath: canonical,
        fileExists: (p) => p == ephemeral || p == persisted,
      );

      expect(res.primaryTarget, persisted);
      expect(res.allowCreatePrimary, isFalse);
      expect(res.canonicalFallback, canonical);
    });

    test('resolveWindowsLauncherTarget falls back to canonical unversioned path when missing', () {
      const canonical = r'C:\Users\Alice\AppData\Local\PolyMusic\PolyMusic.exe';

      final res = resolveWindowsLauncherTarget(
        envLauncherExe: '',
        persistedLauncherPath: null,
        canonicalPath: canonical,
        fileExists: (_) => false,
      );

      expect(res.primaryTarget, canonical);
      expect(res.allowCreatePrimary, isTrue);
      expect(res.canonicalFallback, isNull);
    });

    test('installWindowsUpdateInPlace replaces user launcher in place without renaming', () async {
      final tmpDir = await _createNonTempTestDir('poly_win_t39_inplace_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final sep = Platform.pathSeparator;
      final localAppData = Directory('${tmpDir.path}${sep}LocalAppData')..createSync();
      final userDir = Directory('${tmpDir.path}${sep}UserApps')..createSync();
      final otaDir = Directory('${tmpDir.path}${sep}ota_update')..createSync();

      final userLauncher = File('${userDir.path}${sep}PolyMusic-Pinned.exe');
      final downloaded = File('${otaDir.path}${sep}PolyMusic-update-2190.exe');
      await userLauncher.writeAsString('old-v185-bytes');
      await downloaded.writeAsString('new-v190-bytes');

      final result = await installWindowsUpdateInPlace(
        downloaded,
        env: <String, String>{
          'LOCALAPPDATA': localAppData.path,
          'POLY_LAUNCHER_EXE': userLauncher.path,
        },
        retryDelay: const Duration(milliseconds: 1),
      );

      expect(result.installedInPlace, isTrue);
      expect(result.relaunchPath, userLauncher.path);
      expect(await userLauncher.readAsString(), 'new-v190-bytes');
      expect(downloaded.existsSync(), isFalse);
      // Persisted marker points to the exact user launcher path.
      final marker = File(
        persistedWindowsLauncherPathFile(
          env: {'LOCALAPPDATA': localAppData.path},
        )!,
      );
      expect(marker.existsSync(), isTrue);
      expect(await marker.readAsString(), userLauncher.path);
    });

    test('installWindowsUpdateInPlace installs to canonical PolyMusic.exe when started without POLY_LAUNCHER_EXE', () async {
      final tmpDir = await _createNonTempTestDir('poly_win_t39_canonical_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final sep = Platform.pathSeparator;
      final localAppData = Directory('${tmpDir.path}${sep}LocalAppData')..createSync();
      final otaDir = Directory('${tmpDir.path}${sep}ota_update')..createSync();
      final downloaded = File('${otaDir.path}${sep}PolyMusic-update-2190.exe');
      await downloaded.writeAsString('canonical-v190-bytes');

      final env = <String, String>{
        'LOCALAPPDATA': localAppData.path,
      };
      final expectedCanonical = canonicalWindowsLauncherPath(env: env)!;

      final result = await installWindowsUpdateInPlace(
        downloaded,
        env: env,
        retryDelay: const Duration(milliseconds: 1),
      );

      expect(result.installedInPlace, isTrue);
      expect(result.relaunchPath, expectedCanonical);
      expect(isEphemeralWindowsLauncherPath(result.relaunchPath), isFalse);
      expect(await File(expectedCanonical).readAsString(), 'canonical-v190-bytes');
      expect(downloaded.existsSync(), isFalse);
    });

    test('installWindowsUpdateInPlace migrates ephemeral Temp launcher to canonical PolyMusic.exe', () async {
      final tmpDir = await _createNonTempTestDir('poly_win_t39_migrate_');
      final sysTemp = await Directory.systemTemp.createTemp('poly_win_t39_ephem_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        if (await sysTemp.exists()) await sysTemp.delete(recursive: true);
      });

      final sep = Platform.pathSeparator;
      final localAppData = Directory('${tmpDir.path}${sep}LocalAppData')..createSync();
      final ephemLauncher = File('${sysTemp.path}${sep}PolyMusic.exe')
        ..writeAsStringSync('temp-old');
      final downloaded = File('${tmpDir.path}${sep}PolyMusic-update-2192.exe')
        ..writeAsStringSync('migrated-v192');

      final env = <String, String>{
        'LOCALAPPDATA': localAppData.path,
        'POLY_LAUNCHER_EXE': ephemLauncher.path,
      };
      final expectedCanonical = canonicalWindowsLauncherPath(env: env)!;

      final result = await installWindowsUpdateInPlace(
        downloaded,
        env: env,
        retryDelay: const Duration(milliseconds: 1),
      );

      expect(result.installedInPlace, isTrue);
      expect(result.relaunchPath, expectedCanonical);
      expect(await File(expectedCanonical).readAsString(), 'migrated-v192');
    });

    test('installWindowsUpdateInPlace falls back to canonical path when primary swap fails', () async {
      final tmpDir = await _createNonTempTestDir('poly_win_t39_fallback_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final sep = Platform.pathSeparator;
      final localAppData = Directory('${tmpDir.path}${sep}LocalAppData')..createSync();
      final lockedDir = Directory('${tmpDir.path}${sep}ReadOnlyDir')..createSync();
      final otaDir = Directory('${tmpDir.path}${sep}ota_update')..createSync();
      final lockedLauncher = File('${lockedDir.path}${sep}PolyMusic.exe')
        ..writeAsStringSync('locked-old');
      final downloaded = File('${otaDir.path}${sep}PolyMusic-update-2191.exe')
        ..writeAsStringSync('new-v191-bytes');

      final env = <String, String>{
        'LOCALAPPDATA': localAppData.path,
        'POLY_LAUNCHER_EXE': lockedLauncher.path,
      };
      final expectedCanonical = canonicalWindowsLauncherPath(env: env)!;
      final attemptedTargets = <String>[];

      final result = await installWindowsUpdateInPlace(
        downloaded,
        env: env,
        replacer: (file, targetPath, {bool allowCreate = false}) async {
          attemptedTargets.add(targetPath);
          if (targetPath == lockedLauncher.path) {
            return false; // simulate read-only / locked Program Files exe
          }
          return replaceWindowsLauncherFile(
            file,
            targetPath,
            allowCreate: allowCreate,
            retryDelay: const Duration(milliseconds: 1),
          );
        },
      );

      expect(attemptedTargets, <String>[lockedLauncher.path, expectedCanonical]);
      expect(result.installedInPlace, isTrue);
      expect(result.relaunchPath, expectedCanonical);
      expect(await File(expectedCanonical).readAsString(), 'new-v191-bytes');
      expect(downloaded.existsSync(), isFalse);
    });
  });
}
