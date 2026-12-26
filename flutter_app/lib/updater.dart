// In-app updates for Android, Windows and Linux (AppImage + .deb), plus
// optional background auto-update («Автообновление в фоне»).
//
// Downloads go through a tunnel that can stall or drop long transfers, so every
// artifact is fetched in 1 MB HTTP Range chunks with per-chunk timeouts and
// retries, verified against the server's SHA-256, and installed directly inside
// the app without opening a browser.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show
        ChangeNotifier,
        TargetPlatform,
        ValueNotifier,
        defaultTargetPlatform,
        kIsWeb,
        visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'desktop/win_platform_service.dart' show WinPlatformService;
import 'i18n.dart';
import 'src/rust/api/library.dart' show getSetting, setSetting;
import 'src/rust/api/update.dart' show applyApkPatch;

const _install = MethodChannel('poly/install');
const _installEvents = EventChannel('poly/install_events');
const _chunk = 1 << 20;
const _chunkTimeout = Duration(seconds: 20);
const _tries = 6;
const _maxUpdateBytes = 180 * 1024 * 1024;
const _autoUpdateKey = 'auto_update';
const _savedChangelogKey = 'cached_changelog_v1';

class ChangelogReleaseEntry {
  const ChangelogReleaseEntry({
    required this.version,
    required this.channel,
    required this.publishedAt,
    required this.notes,
  });

  final String version;
  final String channel;
  final String publishedAt;
  final String notes;

  bool get isBeta => channel.toLowerCase() == 'beta';

  Map<String, dynamic> toJson() => {
        'version': version,
        'channel': channel,
        'published_at': publishedAt,
        'notes': notes,
      };

  static ChangelogReleaseEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final ver = (raw['version'] ?? '').toString().trim();
    final notes = (raw['notes'] ?? '').toString().trim();
    if (ver.isEmpty || notes.isEmpty) return null;
    return ChangelogReleaseEntry(
      version: ver,
      channel: (raw['channel'] ?? 'stable').toString().trim(),
      publishedAt: (raw['published_at'] ?? '').toString().trim(),
      notes: notes,
    );
  }
}

/// Default retry count for atomic Windows launcher replacement (12 × 250 ms = ~3 s)
/// to ride out transient Windows Defender / Explorer file locks.
const int kWindowsLauncherReplaceAttempts = 12;
const Duration kWindowsLauncherReplaceRetryDelay = Duration(milliseconds: 250);

/// Immutable launch specification for Windows zero-shell native relaunch.
class WindowsRelaunchSpec {
  const WindowsRelaunchSpec({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
    required this.environment,
  });

  final String executable;
  final List<String> arguments;
  final String workingDirectory;
  final Map<String, String> environment;
}

/// Builds the direct native relaunch parameters for Windows (no shell wrapper).
WindowsRelaunchSpec buildWindowsRelaunchSpec(
  String executablePath, {
  int? waitPid,
}) {
  final currentPid = waitPid ?? pid;
  return WindowsRelaunchSpec(
    executable: executablePath,
    arguments: const <String>[],
    workingDirectory: File(executablePath).parent.path,
    environment: <String, String>{
      'POLY_WAIT_PID': '$currentPid',
    },
  );
}

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } catch (_) {}
}

/// Returns `true` when [path] points to an ephemeral/versioned Windows binary
/// that must never be pinned or relied upon as a permanent launcher (e.g., an
/// extracted `runtime/v-<hash>/poly_music.exe` or a staged `ota_update/*.exe`).
bool isEphemeralWindowsLauncherPath(String path) {
  final norm = path.trim().replaceAll('/', r'\').toLowerCase();
  if (norm.isEmpty) return true;
  return norm.contains(r'\ota_update\') ||
      norm.contains(r'\polymusic\runtime\v-') ||
      norm.contains(r'\appdata\local\temp\') ||
      norm.endsWith(r'\runtime\poly_music.exe');
}

/// Canonical unversioned Windows launcher path (`%LOCALAPPDATA%\PolyMusic\PolyMusic.exe`)
/// used when no stable user launcher path is available or writable.
String? canonicalWindowsLauncherPath({Map<String, String>? env}) {
  final localAppData =
      ((env ?? Platform.environment)['LOCALAPPDATA'] ?? '').trim();
  if (localAppData.isEmpty) return null;
  final trimmed = localAppData.endsWith(r'\') || localAppData.endsWith('/')
      ? localAppData.substring(0, localAppData.length - 1)
      : localAppData;
  return '$trimmed${Platform.pathSeparator}PolyMusic${Platform.pathSeparator}PolyMusic.exe';
}

/// Path to the persisted stable launcher marker (`%LOCALAPPDATA%\PolyMusic\launcher.path`).
String? persistedWindowsLauncherPathFile({Map<String, String>? env}) {
  final localAppData =
      ((env ?? Platform.environment)['LOCALAPPDATA'] ?? '').trim();
  if (localAppData.isEmpty) return null;
  final trimmed = localAppData.endsWith(r'\') || localAppData.endsWith('/')
      ? localAppData.substring(0, localAppData.length - 1)
      : localAppData;
  return '$trimmed${Platform.pathSeparator}PolyMusic${Platform.pathSeparator}launcher.path';
}

/// Resolution plan for where a Windows in-place update should be installed.
class WindowsLauncherResolution {
  const WindowsLauncherResolution({
    required this.primaryTarget,
    required this.allowCreatePrimary,
    this.canonicalFallback,
  });

  final String? primaryTarget;
  final bool allowCreatePrimary;
  final String? canonicalFallback;
}

/// Resolves the stable, unversioned Windows launcher path to update in place.
///
/// Priority:
/// 1. `POLY_LAUNCHER_EXE` when non-ephemeral and present on disk (keeps the
///    user's exact `.exe` path & filename intact so pinned shortcuts survive).
/// 2. Persisted `%LOCALAPPDATA%\PolyMusic\launcher.path` when non-ephemeral and
///    present on disk (recovers when started from an old `v-*` shortcut).
/// 3. Canonical `%LOCALAPPDATA%\PolyMusic\PolyMusic.exe` (created if absent).
WindowsLauncherResolution resolveWindowsLauncherTarget({
  String? envLauncherExe,
  String? persistedLauncherPath,
  String? canonicalPath,
  bool Function(String path)? fileExists,
}) {
  final exists = fileExists ?? (String p) => File(p).existsSync();
  final envCandidate = (envLauncherExe ?? '').trim();
  final persistedCandidate = (persistedLauncherPath ?? '').trim();
  final canonical = (canonicalPath ?? '').trim();
  final canonicalNonEmpty = canonical.isEmpty ? null : canonical;

  if (envCandidate.isNotEmpty &&
      !isEphemeralWindowsLauncherPath(envCandidate) &&
      exists(envCandidate)) {
    final sameAsCanonical = canonicalNonEmpty != null &&
        envCandidate.toLowerCase() == canonicalNonEmpty.toLowerCase();
    return WindowsLauncherResolution(
      primaryTarget: envCandidate,
      allowCreatePrimary: false,
      canonicalFallback: sameAsCanonical ? null : canonicalNonEmpty,
    );
  }

  if (persistedCandidate.isNotEmpty &&
      !isEphemeralWindowsLauncherPath(persistedCandidate) &&
      exists(persistedCandidate)) {
    final sameAsCanonical = canonicalNonEmpty != null &&
        persistedCandidate.toLowerCase() == canonicalNonEmpty.toLowerCase();
    return WindowsLauncherResolution(
      primaryTarget: persistedCandidate,
      allowCreatePrimary: false,
      canonicalFallback: sameAsCanonical ? null : canonicalNonEmpty,
    );
  }

  if (canonicalNonEmpty != null) {
    return WindowsLauncherResolution(
      primaryTarget: canonicalNonEmpty,
      allowCreatePrimary: true,
      canonicalFallback: null,
    );
  }

  return const WindowsLauncherResolution(
    primaryTarget: null,
    allowCreatePrimary: false,
    canonicalFallback: null,
  );
}

String? _readPersistedWindowsLauncherPath({Map<String, String>? env}) {
  final markerPath = persistedWindowsLauncherPathFile(env: env);
  if (markerPath == null) return null;
  try {
    final f = File(markerPath);
    if (!f.existsSync()) return null;
    final raw = f.readAsStringSync().trim();
    return raw.isEmpty ? null : raw;
  } catch (_) {
    return null;
  }
}

Future<void> _persistWindowsLauncherPath(
  String launcherPath, {
  Map<String, String>? env,
}) async {
  if (isEphemeralWindowsLauncherPath(launcherPath)) return;
  final markerPath = persistedWindowsLauncherPathFile(env: env);
  if (markerPath == null) return;
  try {
    final marker = File(markerPath);
    await marker.parent.create(recursive: true);
    await marker.writeAsString(launcherPath);
  } catch (_) {}
}

/// Atomically swaps [launcherPath] with [downloaded] via `.poly-new` / `.poly-old`
/// staging, retrying against transient antivirus or Explorer file locks.
///
/// When [allowCreate] is `true` and [launcherPath] does not yet exist, creates
/// parent directories and atomically moves the staged copy into place.
Future<bool> replaceWindowsLauncherFile(
  File downloaded,
  String launcherPath, {
  int maxAttempts = kWindowsLauncherReplaceAttempts,
  Duration retryDelay = kWindowsLauncherReplaceRetryDelay,
  bool allowCreate = false,
}) async {
  final target = File(launcherPath);
  final existedInitially = target.existsSync();
  if (!existedInitially && !allowCreate) return false;
  final tmpNew = File('$launcherPath.poly-new');
  final backupOld = File('$launcherPath.poly-old');
  try {
    if (!existedInitially) {
      await target.parent.create(recursive: true);
    }
    await downloaded.copy(tmpNew.path);
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        if (backupOld.existsSync()) {
          await backupOld.delete();
        }
        final hasTarget = target.existsSync();
        if (hasTarget) {
          await target.rename(backupOld.path);
        }
        try {
          await tmpNew.rename(target.path);
        } catch (_) {
          if (hasTarget && backupOld.existsSync() && !target.existsSync()) {
            await backupOld.rename(target.path);
          }
          rethrow;
        }
        if (hasTarget) {
          unawaited(_deleteQuietly(backupOld));
        }
        return true;
      } catch (_) {
        if (attempt + 1 < maxAttempts) {
          await Future.delayed(retryDelay);
        }
      }
    }
  } catch (_) {}
  await _deleteQuietly(tmpNew);
  return false;
}

/// Outcome of installing a downloaded Windows single-EXE update in place.
class WindowsUpdateInstallResult {
  const WindowsUpdateInstallResult({
    required this.relaunchPath,
    required this.installedInPlace,
  });

  final String relaunchPath;
  final bool installedInPlace;
}

/// Installs [downloaded] in place onto the user's stable Windows launcher path
/// (preserving the exact `.exe` filename so taskbar pins stay valid), falling
/// back to the canonical `%LOCALAPPDATA%\PolyMusic\PolyMusic.exe` path rather
/// than relaunching an ephemeral versioned file inside `ota_update`.
Future<WindowsUpdateInstallResult> installWindowsUpdateInPlace(
  File downloaded, {
  Map<String, String>? env,
  int maxAttempts = kWindowsLauncherReplaceAttempts,
  Duration retryDelay = kWindowsLauncherReplaceRetryDelay,
  Future<bool> Function(File downloaded, String targetPath, {bool allowCreate})?
      replacer,
}) async {
  final effectiveEnv = env ?? Platform.environment;
  final resolution = resolveWindowsLauncherTarget(
    envLauncherExe: effectiveEnv['POLY_LAUNCHER_EXE'],
    persistedLauncherPath: _readPersistedWindowsLauncherPath(env: effectiveEnv),
    canonicalPath: canonicalWindowsLauncherPath(env: effectiveEnv),
  );

  Future<bool> runReplace(String targetPath, {required bool allowCreate}) {
    if (replacer != null) {
      return replacer(downloaded, targetPath, allowCreate: allowCreate);
    }
    return replaceWindowsLauncherFile(
      downloaded,
      targetPath,
      maxAttempts: maxAttempts,
      retryDelay: retryDelay,
      allowCreate: allowCreate,
    );
  }

  String? installedPath;
  final primary = resolution.primaryTarget;
  if (primary != null &&
      await runReplace(primary, allowCreate: resolution.allowCreatePrimary)) {
    installedPath = primary;
  } else {
    final fallback = resolution.canonicalFallback;
    if (fallback != null && await runReplace(fallback, allowCreate: true)) {
      installedPath = fallback;
    }
  }

  if (installedPath != null) {
    await _persistWindowsLauncherPath(installedPath, env: effectiveEnv);
    await _deleteQuietly(downloaded);
    return WindowsUpdateInstallResult(
      relaunchPath: installedPath,
      installedInPlace: true,
    );
  }

  return WindowsUpdateInstallResult(
    relaunchPath: downloaded.path,
    installedInPlace: false,
  );
}

bool get _inWidgetTest =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

/// Whether background auto-update («Автообновление в фоне») is enabled.
final ValueNotifier<bool> autoUpdateOn = ValueNotifier<bool>(false);

Future<void> loadAutoUpdateSetting() async {
  if (kIsWeb) return;
  try {
    autoUpdateOn.value = (await getSetting(key: _autoUpdateKey)) == '1';
  } catch (_) {}
}

Future<void> setAutoUpdateEnabled(bool enabled) async {
  autoUpdateOn.value = enabled;
  if (!kIsWeb) {
    try {
      await setSetting(key: _autoUpdateKey, value: enabled ? '1' : '0');
    } catch (_) {}
  }
  if (enabled && !kIsWeb && !_inWidgetTest) {
    unawaited(
      AppUpdater.instance.checkForUpdates(
        silent: true,
        allowBackgroundDownload: true,
      ),
    );
  }
}

/// Extracts the plain build number from the server's `version_code` (`2000 + build`),
/// without `% 1000` so builds >= 1000 continue monotonically.
int remoteAppBuild(int versionCode) =>
    versionCode >= 2000 ? versionCode - 2000 : versionCode;

/// Extracts the plain build number from `PackageInfo.buildNumber`, stripping Flutter's
/// `--split-per-abi` offset (`1000 * ABI_VERSION`) without wrapping at build 1000.
int localAppBuild(String buildNumber) {
  final code = int.tryParse(buildNumber) ?? 0;
  if (kIsWeb || code < 1000) return code;
  final v = Platform.version.toLowerCase();
  if (v.contains('x64') && code >= 4000) return code - 4000;
  if ((v.contains('ia32') || v.contains('x86')) && code >= 3000) return code - 3000;
  if (v.contains('arm64') && code >= 2000) return code - 2000;
  if (v.contains('arm') && code >= 1000) return code - 1000;
  return code >= 2000 ? code - 2000 : code;
}

const Set<String> _allowedUpdateHosts = <String>{
  'music.polyhrome.online',
  'polyhrome.online',
  'github.com',
};

/// Validates that an update download URL stays strictly HTTPS on an allowlisted
/// Poly Music / GitHub release host (`music.polyhrome.online`, `polyhrome.online`,
/// `github.com`), with no embedded credentials, non-443 ports, or control chars.
Uri? resolveSafeUpdateUri(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  for (final cu in trimmed.codeUnits) {
    if (cu <= 0x20 || cu == 0x7F) return null;
  }
  final base = Uri.parse(apiBase);
  Uri? u;
  if (trimmed.startsWith('/')) {
    if (trimmed.startsWith('//')) return null;
    u = base.resolve(trimmed);
  } else {
    u = Uri.tryParse(trimmed);
  }
  if (u == null) return null;
  if (u.scheme.toLowerCase() != 'https') return null;
  if (u.userInfo.isNotEmpty) return null;
  if (u.hasPort && u.port != 443) return null;
  final host = u.host.toLowerCase();
  if (host != base.host.toLowerCase() && !_allowedUpdateHosts.contains(host)) {
    return null;
  }
  return u;
}

bool _isOriginAuthUri(Uri u) {
  final base = Uri.parse(apiBase);
  return u.scheme.toLowerCase() == 'https' &&
      u.host.toLowerCase() == base.host.toLowerCase() &&
      u.userInfo.isEmpty &&
      (!u.hasPort || u.port == 443);
}

String? _resolveVerifiedLinuxBinary(List<String> absoluteCandidates) {
  for (final p in absoluteCandidates) {
    try {
      if (FileSystemEntity.typeSync(p, followLinks: true) ==
          FileSystemEntityType.file) {
        return p;
      }
    } catch (_) {}
  }
  return null;
}

bool get isRunningLinuxAppImage =>
    !kIsWeb &&
    defaultTargetPlatform == TargetPlatform.linux &&
    (Platform.environment['APPIMAGE'] ?? '').trim().isNotEmpty;

enum UpdateArtifactKind {
  androidApk,
  windowsExe,
  linuxAppImage,
  linuxDeb,
}

class ResolvedPlatformRelease {
  const ResolvedPlatformRelease({
    required this.versionCode,
    required this.versionName,
    required this.notes,
    required this.url,
    required this.sha256,
    required this.channel,
    required this.kind,
    this.patches = const <String, dynamic>{},
  });

  final int versionCode;
  final String versionName;
  final String notes;
  final String url;
  final String sha256;
  final String channel;
  final UpdateArtifactKind kind;
  final Map<String, dynamic> patches;

  int get buildNumber => remoteAppBuild(versionCode);

  bool get hasValidSha256 =>
      sha256.length == 64 && RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256);

  Map<String, dynamic> toLegacyAndroidMap() => <String, dynamic>{
        'version_code': versionCode,
        'version_name': versionName,
        'notes': notes.isEmpty ? null : notes,
        'url': url,
        'sha256': sha256,
        'channel': channel,
        'patches': patches,
      };
}

/// Extracts the exact release entry for the current (or overridden) OS from
/// `/api/app/version`. Never mixes Android's top-level release into Windows/Linux.
ResolvedPlatformRelease? resolvePlatformRelease(
  Map<String, dynamic> raw, {
  TargetPlatform? platformOverride,
  bool? isAppImageOverride,
}) {
  if (kIsWeb && platformOverride == null) return null;
  final platform = platformOverride ?? defaultTargetPlatform;

  if (platform == TargetPlatform.android) {
    final code = (raw['version_code'] as num?)?.toInt() ?? 0;
    final url = (raw['url'] ?? '').toString().trim();
    if (code <= 0 || resolveSafeUpdateUri(url) == null) return null;
    final patchesRaw = raw['patches'];
    return ResolvedPlatformRelease(
      versionCode: code,
      versionName: (raw['version_name'] ?? '').toString().trim(),
      notes: (raw['notes'] ?? '').toString().trim(),
      url: url,
      sha256: (raw['sha256'] ?? '').toString().trim().toLowerCase(),
      channel: (raw['channel'] ?? 'stable').toString().trim(),
      kind: UpdateArtifactKind.androidApk,
      patches: patchesRaw is Map
          ? Map<String, dynamic>.from(patchesRaw)
          : const <String, dynamic>{},
    );
  }

  if (platform == TargetPlatform.windows) {
    final winRaw = raw['windows'];
    if (winRaw is! Map) return null;
    final win = Map<String, dynamic>.from(winRaw);
    final code = (win['version_code'] as num?)?.toInt() ?? 0;
    final url = (win['url'] ?? raw['windows_url'] ?? '').toString().trim();
    if (code <= 0 || resolveSafeUpdateUri(url) == null) return null;
    return ResolvedPlatformRelease(
      versionCode: code,
      versionName: (win['version_name'] ?? '').toString().trim(),
      notes: (win['notes'] ?? '').toString().trim(),
      url: url,
      sha256: (win['sha256'] ?? '').toString().trim().toLowerCase(),
      channel: (win['channel'] ?? 'stable').toString().trim(),
      kind: UpdateArtifactKind.windowsExe,
    );
  }

  if (platform == TargetPlatform.linux) {
    final linRaw = raw['linux'];
    if (linRaw is! Map) return null;
    final lin = Map<String, dynamic>.from(linRaw);
    final code = (lin['version_code'] as num?)?.toInt() ?? 0;
    if (code <= 0) return null;
    final wantAppImage = isAppImageOverride ?? isRunningLinuxAppImage;
    final debUrl =
        (lin['deb_url'] ?? raw['linux_deb_url'] ?? '').toString().trim();
    final debSha = (lin['deb_sha256'] ?? '').toString().trim().toLowerCase();
    final appUrl = (lin['appimage_url'] ??
            raw['linux_appimage_url'] ??
            lin['url'] ??
            raw['linux_url'] ??
            '')
        .toString()
        .trim();
    final appSha = (lin['appimage_sha256'] ?? lin['sha256'] ?? '')
        .toString()
        .trim()
        .toLowerCase();

    final useAppImage = wantAppImage || debUrl.isEmpty;
    final url = useAppImage ? appUrl : debUrl;
    final sha = useAppImage ? appSha : debSha;
    if (resolveSafeUpdateUri(url) == null) return null;
    return ResolvedPlatformRelease(
      versionCode: code,
      versionName: (lin['version_name'] ?? '').toString().trim(),
      notes: (lin['notes'] ?? '').toString().trim(),
      url: url,
      sha256: sha,
      channel: (lin['channel'] ?? 'stable').toString().trim(),
      kind: useAppImage
          ? UpdateArtifactKind.linuxAppImage
          : UpdateArtifactKind.linuxDeb,
    );
  }

  return null;
}

enum _LinuxSudoOutcome {
  success,
  cancelled,
  wrongPassword,
  unavailable,
}

enum UpdateStage {
  idle,
  checking,
  downloading,
  verifying,
  installing,
  readyToInstall,
  readyToRestart,
  error,
}

/// Shared singleton controller managing update checks, in-app downloads,
/// SHA-256 verification, in-place installation, and background auto-update.
class AppUpdater extends ChangeNotifier {
  AppUpdater._();
  static final AppUpdater instance = AppUpdater._();

  UpdateStage stage = UpdateStage.idle;
  ResolvedPlatformRelease? available;
  double? progress; // null = hidden, 0 = indeterminate, 0..1 = determinate
  String? status;
  String? errorMessage;
  bool checkedOnce = false;
  bool checkFailed = false;

  /// Optional callback invoked when a background auto-update finishes
  /// downloading (or swapping in place) so `notifications.dart` can post an OS
  /// notification without circular imports.
  void Function(ResolvedPlatformRelease release, {required bool installedInPlace})?
      onBackgroundUpdateReady;

  /// Optional hook invoked right before terminating the current process during
  /// an in-app update relaunch.
  Future<void> Function()? onBeforeRelaunchExit;

  @visibleForTesting
  Future<void> Function(WindowsRelaunchSpec spec)? debugWindowsProcessStarter;

  @visibleForTesting
  Future<void> Function()? debugWindowsQuitApp;

  @visibleForTesting
  Duration? debugWindowsRelaunchExitDelay;

  @visibleForTesting
  void Function(int code)? debugExitProcess;

  @visibleForTesting
  void debugSetRelaunchExePath(String? path) {
    _relaunchExePath = path;
  }

  @visibleForTesting
  void debugResetRelaunchHooks() {
    onBeforeRelaunchExit = null;
    debugWindowsProcessStarter = null;
    debugWindowsQuitApp = null;
    debugWindowsRelaunchExitDelay = null;
    debugExitProcess = null;
    _relaunchExePath = null;
    stage = UpdateStage.idle;
    progress = null;
    status = null;
    errorMessage = null;
  }

  String? _stagedPath;
  String? _stagedSha256;
  String? _relaunchExePath;
  bool _cancelled = false;
  bool _inFlight = false;
  bool _androidBgDownloading = false;
  bool floatingDismissed = false;
  StreamSubscription<dynamic>? _androidBgSub;
  Timer? _startupTimer;
  Timer? _periodicTimer;

  bool get isBusy =>
      _androidBgDownloading ||
      stage == UpdateStage.checking ||
      stage == UpdateStage.downloading ||
      stage == UpdateStage.verifying ||
      stage == UpdateStage.installing;

  bool get hasUpdate => available != null;

  bool get isReadyToRestart =>
      stage == UpdateStage.readyToRestart && _relaunchExePath != null;

  bool get isReadyToInstall =>
      stage == UpdateStage.readyToInstall && _stagedPath != null;

  ResolvedPlatformRelease? latestKnownRelease;

  Future<void> _cacheLatestReleaseNotes(ResolvedPlatformRelease rel) async {
    latestKnownRelease = rel;
    if (kIsWeb || _inWidgetTest || rel.notes.trim().isEmpty || rel.versionName.trim().isEmpty) {
      return;
    }
    try {
      final raw = await getSetting(key: _savedChangelogKey);
      final list = <ChangelogReleaseEntry>[];
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            final parsed = ChangelogReleaseEntry.fromJson(item);
            if (parsed != null) list.add(parsed);
          }
        }
      }
      final cleanVer = rel.versionName.trim().replaceFirst(RegExp(r'^[vV]'), '');
      list.removeWhere((e) => e.version == cleanVer);
      list.insert(
        0,
        ChangelogReleaseEntry(
          version: cleanVer,
          channel: rel.channel.isEmpty ? 'stable' : rel.channel,
          publishedAt: '',
          notes: rel.notes.trim(),
        ),
      );
      if (list.length > 25) list.removeRange(25, list.length);
      await setSetting(
        key: _savedChangelogKey,
        value: jsonEncode([for (final e in list) e.toJson()]),
      );
    } catch (_) {}
  }

  /// Loads full release changelog history from `/api/app/changelog`, merged with
  /// any locally cached release notes so users can read release notes even after
  /// updating or offline.
  Future<List<ChangelogReleaseEntry>> fetchChangelog() async {
    final merged = <ChangelogReleaseEntry>[];
    final seen = <String>{};

    void addEntry(ChangelogReleaseEntry? entry) {
      if (entry == null) return;
      final key = entry.version.trim().replaceFirst(RegExp(r'^[vV]'), '');
      if (key.isEmpty || entry.notes.trim().isEmpty) return;
      if (seen.add(key)) {
        merged.add(ChangelogReleaseEntry(
          version: key,
          channel: entry.channel,
          publishedAt: entry.publishedAt,
          notes: entry.notes.trim(),
        ));
      }
    }

    if (available != null && available!.notes.isNotEmpty) {
      addEntry(ChangelogReleaseEntry(
        version: available!.versionName,
        channel: available!.channel,
        publishedAt: '',
        notes: available!.notes,
      ));
    }
    if (latestKnownRelease != null && latestKnownRelease!.notes.isNotEmpty) {
      addEntry(ChangelogReleaseEntry(
        version: latestKnownRelease!.versionName,
        channel: latestKnownRelease!.channel,
        publishedAt: '',
        notes: latestKnownRelease!.notes,
      ));
    }

    try {
      final resp = await Api.instance.appChangelog();
      final rawList = resp['releases'];
      if (rawList is List) {
        for (final item in rawList) {
          addEntry(ChangelogReleaseEntry.fromJson(item));
        }
      }
      if (!kIsWeb && !_inWidgetTest && merged.isNotEmpty) {
        unawaited(
          setSetting(
            key: _savedChangelogKey,
            value: jsonEncode([for (final e in merged.take(25)) e.toJson()]),
          ).catchError((_) {}),
        );
      }
    } catch (_) {}

    if (!kIsWeb && !_inWidgetTest) {
      try {
        final cached = await getSetting(key: _savedChangelogKey);
        if (cached != null && cached.trim().isNotEmpty) {
          final decoded = jsonDecode(cached);
          if (decoded is List) {
            for (final item in decoded) {
              addEntry(ChangelogReleaseEntry.fromJson(item));
            }
          }
        }
      } catch (_) {}
    }

    return merged;
  }

  void dismissFloatingBar() {
    if (floatingDismissed) return;
    floatingDismissed = true;
    notifyListeners();
  }

  void _ensureAndroidBgStream() {
    if (kIsWeb || _inWidgetTest || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    if (_androidBgSub != null) return;
    try {
      _androidBgSub = _installEvents.receiveBroadcastStream().listen(
        _onAndroidBgEvent,
        onError: (_) {},
      );
    } catch (_) {}
  }

  Future<void> syncAndroidBackgroundDownload() async {
    if (kIsWeb || _inWidgetTest || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    _ensureAndroidBgStream();
    try {
      final snap = await _install.invokeMethod<dynamic>('getBackgroundDownloadState');
      if (snap != null) {
        _onAndroidBgEvent(snap);
      }
    } catch (_) {}
  }

  void _onAndroidBgEvent(dynamic raw) {
    if (raw is! Map) return;
    final state = (raw['state'] ?? '').toString();
    final ver = (raw['versionName'] ?? available?.versionName ?? '').toString().trim();
    switch (state) {
      case 'downloading':
        _androidBgDownloading = true;
        floatingDismissed = false;
        stage = UpdateStage.downloading;
        errorMessage = null;
        final p = (raw['progress'] as num?)?.toDouble();
        progress = p != null ? p.clamp(0.0, 1.0) : 0.0;
        if (raw['retrying'] == true) {
          status = tr('Связь оборвалась, пробую ещё раз…');
        } else if (progress != null && progress! > 0) {
          status = tr('Скачиваю… {p}%').replaceAll('{p}', '${(progress! * 100).round()}');
        } else {
          status = tr('Скачиваю…');
        }
        notifyListeners();
      case 'verifying':
        _androidBgDownloading = true;
        floatingDismissed = false;
        stage = UpdateStage.verifying;
        progress = null;
        status = tr('Проверяю файл…');
        notifyListeners();
      case 'ready':
        _androidBgDownloading = false;
        floatingDismissed = false;
        final path = (raw['path'] ?? '').toString().trim();
        final sha = (raw['sha256'] ?? available?.sha256 ?? '').toString().trim().toLowerCase();
        if (path.isNotEmpty) {
          _stagedPath = path;
          if (sha.isNotEmpty) _stagedSha256 = sha;
          stage = UpdateStage.readyToInstall;
          progress = null;
          errorMessage = null;
          status = ver.isNotEmpty
              ? tr('Обновление {v} загружено').replaceAll('{v}', ver)
              : tr('Обновление загружено');
          notifyListeners();
        }
      case 'cancelled':
        _androidBgDownloading = false;
        stage = UpdateStage.idle;
        progress = null;
        status = available != null && available!.versionName.isNotEmpty
            ? '${tr('Доступна версия')} ${available!.versionName}'
            : null;
        notifyListeners();
      case 'error':
        _androidBgDownloading = false;
        final msg = (raw['message'] ?? '').toString().trim();
        _fail(msg.isNotEmpty ? msg : tr('Не удалось скачать обновление'));
    }
  }

  Future<bool> installReadyAndroidUpdate() async {
    final path = _stagedPath;
    if (path == null || path.isEmpty) return false;
    try {
      final can = await _install.invokeMethod<bool>('canInstall') ?? true;
      if (!can) {
        status = tr('Разреши приложению устанавливать обновления и нажми ещё раз');
        notifyListeners();
        await _install.invokeMethod('askPermission');
        return false;
      }
      stage = UpdateStage.installing;
      progress = null;
      status = tr('Подтверди установку в окне Android');
      notifyListeners();
      await _install.invokeMethod('install', {'path': path});
      stage = UpdateStage.readyToInstall;
      notifyListeners();
      return true;
    } catch (_) {
      _fail(tr('Не удалось установить обновление'));
      return false;
    }
  }

  void startAutoCheckLoop() {
    if (kIsWeb || _inWidgetTest) return;
    if (Platform.isLinux) {
      unawaited(_pruneStaleLinuxOtaTempDirs());
    }
    _ensureAndroidBgStream();
    unawaited(syncAndroidBackgroundDownload());
    _startupTimer?.cancel();
    _periodicTimer?.cancel();
    _startupTimer = Timer(const Duration(seconds: 8), () {
      unawaited(
        checkForUpdates(
          silent: true,
          allowBackgroundDownload: autoUpdateOn.value,
        ),
      );
    });
    _periodicTimer = Timer.periodic(const Duration(minutes: 30), (_) {
      unawaited(
        checkForUpdates(
          silent: true,
          allowBackgroundDownload: autoUpdateOn.value,
        ),
      );
    });
  }

  void cancel() {
    if (_androidBgDownloading) {
      _androidBgDownloading = false;
      unawaited(_install.invokeMethod<void>('cancelBackgroundDownload').catchError((_) {}));
    }
    if (stage != UpdateStage.downloading && stage != UpdateStage.verifying) {
      return;
    }
    _cancelled = true;
    progress = null;
    status = available != null
        ? '${tr('Доступна версия')} ${available!.versionName}'
        : null;
    stage = UpdateStage.idle;
    notifyListeners();
  }

  /// Purges staged OTA artifacts and Android ready notifications on account
  /// sign-out / switch so a non-beta account never inherits another user's beta build.
  Future<void> purgeStagedUpdatesForLogout() async {
    _cancelled = true;
    _androidBgDownloading = false;
    available = null;
    _stagedPath = null;
    _stagedSha256 = null;
    _relaunchExePath = null;
    stage = UpdateStage.idle;
    progress = null;
    status = null;
    errorMessage = null;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _install.invokeMethod<void>('clearOtaStage');
      } catch (_) {}
    }
    if (!kIsWeb) {
      await _cleanupStaleUpdates();
    }
    notifyListeners();
  }

  Future<ResolvedPlatformRelease?> checkForUpdates({
    bool silent = false,
    bool allowBackgroundDownload = false,
  }) async {
    if (kIsWeb || _inWidgetTest) return null;
    if (_inFlight) return available;
    checkFailed = false;
    if (!silent) {
      stage = UpdateStage.checking;
      progress = null;
      errorMessage = null;
      status = tr('Проверяю обновления…');
      notifyListeners();
    }
    try {
      final info = await PackageInfo.fromPlatform();
      Map<String, dynamic> raw;
      try {
        raw = await Api.instance.latestRelease();
      } catch (_) {
        await Future.delayed(const Duration(seconds: 2));
        raw = await Api.instance.latestRelease();
      }
      final rel = resolvePlatformRelease(raw);
      if (rel != null && rel.notes.isNotEmpty) {
        unawaited(_cacheLatestReleaseNotes(rel));
      }
      final curBuild = localAppBuild(info.buildNumber);
      checkedOnce = true;

      if (rel != null && rel.buildNumber > curBuild) {
        final sameAsApplied =
            stage == UpdateStage.readyToRestart && _stagedSha256 == rel.sha256;
        available = rel;
        if (!sameAsApplied) {
          final existing = await _findVerifiedStagedFile(rel);
          if (existing != null) {
            _stagedPath = existing.path;
            _stagedSha256 = rel.sha256;
            stage = UpdateStage.readyToInstall;
            progress = null;
            errorMessage = null;
            status = tr('Обновление {v} загружено')
                .replaceAll('{v}', rel.versionName);
          } else {
            stage = UpdateStage.idle;
            progress = null;
            errorMessage = null;
            status = rel.versionName.isNotEmpty
                ? '${tr('Доступна версия')} ${rel.versionName}'
                : tr('Доступно обновление');
          }
        }
        notifyListeners();

        if (allowBackgroundDownload &&
            autoUpdateOn.value &&
            stage == UpdateStage.idle) {
          unawaited(downloadAndApply(rel, background: true));
        }
        return rel;
      }

      // Already up to date.
      available = null;
      _stagedPath = null;
      _stagedSha256 = null;
      _relaunchExePath = null;
      stage = UpdateStage.idle;
      progress = null;
      errorMessage = null;
      status = silent ? null : tr('Установлена актуальная версия');
      notifyListeners();
      unawaited(_cleanupStaleUpdates());
      return null;
    } catch (_) {
      checkFailed = true;
      if (!silent) {
        stage = UpdateStage.error;
        progress = null;
        errorMessage = tr('Не удалось проверить обновления');
        status = errorMessage;
        notifyListeners();
      }
      return available;
    }
  }

  Future<bool> downloadAndApply(
    ResolvedPlatformRelease rel, {
    bool background = false,
  }) async {
    if (kIsWeb || _inWidgetTest) return false;
    if (stage == UpdateStage.readyToRestart &&
        _relaunchExePath != null &&
        _stagedSha256 == rel.sha256) {
      if (!background) {
        await relaunchUpdatedApp();
      }
      return true;
    }
    if (_inFlight || _androidBgDownloading) return false;

    // On Android manual tap, verify install permission before downloading.
    if (!background && rel.kind == UpdateArtifactKind.androidApk) {
      try {
        final can = await _install.invokeMethod<bool>('canInstall') ?? true;
        if (!can) {
          status = tr('Разреши приложению устанавливать обновления и нажми ещё раз');
          notifyListeners();
          await _install.invokeMethod('askPermission');
          return false;
        }
      } catch (_) {}
    }

    final fullUri = resolveSafeUpdateUri(rel.url);
    if (fullUri == null || !rel.hasValidSha256) {
      if (!background) {
        _fail(tr('Не удалось скачать обновление'));
      }
      return false;
    }

    // Android: delegate fresh downloads to the native Foreground Service
    // (`OtaDownloadService`) so leaving Settings or switching apps never
    // interrupts or drops the transfer.
    if (rel.kind == UpdateArtifactKind.androidApk) {
      final existing = await _findVerifiedStagedFile(rel);
      if (existing != null) {
        available = rel;
        _stagedPath = existing.path;
        _stagedSha256 = rel.sha256;
        return await _applyArtifact(rel, existing, background: background);
      }
      _ensureAndroidBgStream();
      try {
        final sendAuth = rel.channel == 'beta' &&
            _isOriginAuthUri(fullUri) &&
            !fullUri.queryParameters.containsKey('t');
        final started = await _install.invokeMethod<bool>(
          'startBackgroundDownload',
          {
            'url': fullUri.toString(),
            'sha256': rel.sha256,
            'versionName': rel.versionName,
            'fileName': _artifactFileName(rel),
            'authHeader': sendAuth ? Api.instance.authHeaders['Authorization'] : null,
          },
        );
        if (started == true) {
          available = rel;
          errorMessage = null;
          floatingDismissed = false;
          _androidBgDownloading = true;
          stage = UpdateStage.downloading;
          progress = 0;
          status = tr('Скачиваю в фоне…');
          notifyListeners();
          return true;
        }
      } catch (_) {
        // Fallback to in-isolate Dart download if native service is unavailable.
      }
    }

    _inFlight = true;
    _cancelled = false;
    available = rel;
    errorMessage = null;

    try {
      // Reuse already downloaded & verified artifact if present on disk.
      File? file = await _findVerifiedStagedFile(rel);

      if (file == null) {
        stage = UpdateStage.downloading;
        progress = 0;
        status = tr('Скачиваю…');
        notifyListeners();

        final sendAuth = rel.channel == 'beta' &&
            _isOriginAuthUri(fullUri) &&
            !fullUri.queryParameters.containsKey('t');
        final fileName = _artifactFileName(rel);

        if (rel.kind == UpdateArtifactKind.androidApk) {
          file = await _viaPatch(rel, sendAuth: sendAuth) ??
              await _download(fullUri, fileName, sendAuth: sendAuth);
        } else {
          file = await _download(fullUri, fileName, sendAuth: sendAuth);
        }

        if (_cancelled) {
          await _safeDelete(file);
          return false;
        }

        stage = UpdateStage.verifying;
        progress = null;
        status = tr('Проверяю файл…');
        notifyListeners();

        final got = await _sha256File(file);
        if (got != rel.sha256) {
          await _safeDelete(file);
          if (!background) {
            _fail(tr('Файл повреждён при загрузке, попробуй ещё раз'));
          } else {
            stage = UpdateStage.idle;
            status = null;
            notifyListeners();
          }
          return false;
        }
      }

      _stagedPath = file.path;
      _stagedSha256 = rel.sha256;

      return await _applyArtifact(rel, file, background: background);
    } catch (_) {
      if (!_cancelled) {
        if (!background) {
          _fail(tr('Не удалось скачать обновление'));
        } else {
          stage = UpdateStage.idle;
          progress = null;
          status = rel.versionName.isNotEmpty
              ? '${tr('Доступна версия')} ${rel.versionName}'
              : null;
          notifyListeners();
        }
      }
      return false;
    } finally {
      _inFlight = false;
    }
  }

  Future<bool> _applyArtifact(
    ResolvedPlatformRelease rel,
    File file, {
    required bool background,
  }) async {
    switch (rel.kind) {
      case UpdateArtifactKind.androidApk:
        if (background) {
          stage = UpdateStage.readyToInstall;
          progress = null;
          status = tr('Обновление {v} загружено')
              .replaceAll('{v}', rel.versionName);
          notifyListeners();
          onBackgroundUpdateReady?.call(rel, installedInPlace: false);
          return true;
        }
        stage = UpdateStage.installing;
        progress = null;
        status = tr('Подтверди установку в окне Android');
        notifyListeners();
        await _install.invokeMethod('install', {'path': file.path});
        // Keep readyToInstall so cancelling Android's prompt doesn't re-download.
        stage = UpdateStage.readyToInstall;
        notifyListeners();
        return true;

      case UpdateArtifactKind.windowsExe:
        final installRes = await installWindowsUpdateInPlace(file);
        final swappedInPlace = installRes.installedInPlace;
        if (swappedInPlace) {
          _stagedPath = null;
          _relaunchExePath = installRes.relaunchPath;
          try {
            await WinPlatformService.instance
                .syncTaskbarShortcuts(installRes.relaunchPath)
                .timeout(const Duration(seconds: 2));
          } catch (_) {}
        } else {
          _relaunchExePath = installRes.relaunchPath;
        }

        if (background) {
          stage = UpdateStage.readyToRestart;
          progress = null;
          status = tr('Обновление {v} готово — перезапустите приложение')
              .replaceAll('{v}', rel.versionName);
          notifyListeners();
          onBackgroundUpdateReady?.call(rel, installedInPlace: swappedInPlace);
          return true;
        }
        await relaunchUpdatedApp();
        return true;

      case UpdateArtifactKind.linuxAppImage:
        final chmodBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/chmod', '/bin/chmod']);
        if (chmodBin != null) {
          await Process.run(chmodBin, ['+x', '--', file.path]);
        }
        final appImage = (Platform.environment['APPIMAGE'] ?? '').trim();
        var swappedInPlace = false;
        if (appImage.isNotEmpty) {
          swappedInPlace = await _replaceLinuxAppImage(file, appImage);
        }
        if (swappedInPlace) {
          await _safeDelete(file);
          _stagedPath = null;
          _relaunchExePath = appImage;
        } else {
          _relaunchExePath = file.path;
        }

        if (background) {
          stage = UpdateStage.readyToRestart;
          progress = null;
          status = tr('Обновление {v} готово — перезапустите приложение')
              .replaceAll('{v}', rel.versionName);
          notifyListeners();
          onBackgroundUpdateReady?.call(rel, installedInPlace: swappedInPlace);
          return true;
        }
        await relaunchUpdatedApp();
        return true;

      case UpdateArtifactKind.linuxDeb:
        // Never run silent background root `sudo -n dpkg -i`: require interactive
        // user approval via pkexec / privilege dialog or manual command.
        if (background) {
          stage = UpdateStage.readyToInstall;
          progress = null;
          status = tr('Обновление {v} загружено')
              .replaceAll('{v}', rel.versionName);
          notifyListeners();
          onBackgroundUpdateReady?.call(rel, installedInPlace: false);
          return true;
        }
        return _installLinuxDeb(rel, file);
    }
  }

  Future<void> _safeDeleteDir(Directory dir) async {
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<({Directory dir, File deb})?> _preparePrivateTmpDeb(
    ResolvedPlatformRelease rel,
    File file,
  ) async {
    Directory? tmpDir;
    try {
      final chmodBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/chmod', '/bin/chmod']);
      if (chmodBin == null) return null;
      tmpDir = await Directory.systemTemp.createTemp('polymusic-ota-');
      final chmodDir = await Process.run(chmodBin, ['0700', '--', tmpDir.path]);
      if (chmodDir.exitCode != 0) {
        await _safeDeleteDir(tmpDir);
        return null;
      }
      final tmpDeb = File('${tmpDir.path}/polymusic-update-${rel.versionCode}.deb');
      await file.copy(tmpDeb.path);
      final chmodDeb = await Process.run(chmodBin, ['0600', '--', tmpDeb.path]);
      if (chmodDeb.exitCode != 0) {
        await _safeDeleteDir(tmpDir);
        return null;
      }
      return (dir: tmpDir, deb: tmpDeb);
    } catch (_) {
      if (tmpDir != null) {
        await _safeDeleteDir(tmpDir);
      }
      return null;
    }
  }

  Future<void> _pruneStaleLinuxOtaTempDirs() async {
    try {
      final cutoff = DateTime.now().subtract(const Duration(hours: 1));
      await for (final entity in Directory.systemTemp.list()) {
        if (entity is! Directory) continue;
        final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? '';
        if (!name.startsWith('polymusic-ota-')) continue;
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete(recursive: true);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<bool> _finishLinuxDebInstall(
    File tmpDeb,
    File stagedFile,
    ResolvedPlatformRelease rel, {
    required bool background,
    Directory? tmpDir,
  }) async {
    await _safeDelete(tmpDeb);
    if (tmpDir != null) {
      await _safeDeleteDir(tmpDir);
    }
    await _safeDelete(stagedFile);
    _stagedPath = null;
    final bin = File('/opt/polymusic/poly_music').existsSync()
        ? '/opt/polymusic/poly_music'
        : '/usr/bin/polymusic';
    _relaunchExePath = bin;
    if (background) {
      stage = UpdateStage.readyToRestart;
      progress = null;
      status = tr('Обновление {v} готово — перезапустите приложение')
          .replaceAll('{v}', rel.versionName);
      notifyListeners();
      onBackgroundUpdateReady?.call(rel, installedInPlace: true);
      return true;
    }
    await relaunchUpdatedApp();
    return true;
  }

  Future<bool> _installLinuxDeb(ResolvedPlatformRelease rel, File file) async {
    stage = UpdateStage.installing;
    progress = null;
    status = tr('Устанавливаю…');
    notifyListeners();

    final dpkgBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/dpkg']);
    if (dpkgBin == null) {
      stage = UpdateStage.readyToInstall;
      progress = null;
      status = 'sudo dpkg -i ${file.path}';
      notifyListeners();
      return false;
    }

    final stagedDeb = await _preparePrivateTmpDeb(rel, file);
    if (stagedDeb == null) {
      _fail(tr('Не удалось установить обновление'));
      return false;
    }
    final tmpDeb = stagedDeb.deb;
    try {
      // Tier 1: Interactive Polkit GUI prompt via absolute /usr/bin/pkexec.
      status = tr('Устанавливаю… Подтвердите пароль администратора');
      notifyListeners();
      var pkexecAuthMissing = false;
      final pkexecBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/pkexec']);
      if (pkexecBin != null) {
        try {
          final res = await Process.run(pkexecBin, [dpkgBin, '-i', '--', tmpDeb.path]);
          if (res.exitCode == 0) {
            return await _finishLinuxDebInstall(
              tmpDeb,
              file,
              rel,
              background: false,
              tmpDir: stagedDeb.dir,
            );
          }
          if (res.exitCode == 126) {
            stage = UpdateStage.readyToInstall;
            progress = null;
            status = tr('Установка отменена');
            notifyListeners();
            return false;
          }
          if (res.exitCode == 127) {
            // Exit 127 = no Polkit authentication agent / not authorized -> fall back to GUI password prompt.
            pkexecAuthMissing = true;
          } else {
            _fail(tr('Не удалось установить обновление'));
            return false;
          }
        } on ProcessException {
          pkexecAuthMissing = true;
        }
      } else {
        pkexecAuthMissing = true;
      }

      // Tier 2: Interactive GUI password prompt via absolute /usr/bin/zenity or /usr/bin/kdialog -> /usr/bin/sudo -S.
      if (pkexecAuthMissing) {
        final promptOutcome = await _promptAndInstallWithSudo(tmpDeb, dpkgBin);
        if (promptOutcome == _LinuxSudoOutcome.success) {
          return await _finishLinuxDebInstall(
            tmpDeb,
            file,
            rel,
            background: false,
            tmpDir: stagedDeb.dir,
          );
        }
        if (promptOutcome == _LinuxSudoOutcome.cancelled) {
          stage = UpdateStage.readyToInstall;
          progress = null;
          status = tr('Установка отменена');
          notifyListeners();
          return false;
        }
        if (promptOutcome == _LinuxSudoOutcome.wrongPassword) {
          stage = UpdateStage.readyToInstall;
          progress = null;
          status = tr('Неверный пароль или ошибка установки — попробуйте ещё раз');
          notifyListeners();
          return false;
        }
      }

      // Tier 3: Fallback to system package manager GUI via absolute /usr/bin/xdg-open,
      // or show manual terminal command if unavailable.
      final xdgOpenBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/xdg-open']);
      if (xdgOpenBin != null && file.path.startsWith('/')) {
        try {
          final chmodBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/chmod', '/bin/chmod']);
          if (chmodBin != null) {
            try {
              await Process.run(chmodBin, ['0644', '--', file.path]);
            } catch (_) {}
          }
          await Process.start(
            xdgOpenBin,
            [file.path],
            mode: ProcessStartMode.detached,
          );
          stage = UpdateStage.readyToInstall;
          progress = null;
          status = tr('Открыт установщик пакета');
          notifyListeners();
          return true;
        } catch (_) {}
      }

      stage = UpdateStage.readyToInstall;
      progress = null;
      status = 'sudo dpkg -i ${file.path}';
      notifyListeners();
      return false;
    } finally {
      await _safeDeleteDir(stagedDeb.dir);
    }
  }

  Future<_LinuxSudoOutcome> _promptAndInstallWithSudo(
    File tmpDeb,
    String dpkgBin,
  ) async {
    final sudoBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/sudo']);
    if (sudoBin == null) return _LinuxSudoOutcome.unavailable;

    String? password;
    final promptText =
        tr('Введите пароль администратора для обновления Poly Music');

    final zenityBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/zenity']);
    final kdialogBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/kdialog']);

    if (zenityBin != null) {
      try {
        final z = await Process.run(zenityBin, [
          '--password',
          '--title=Poly Music',
        ]);
        if (z.exitCode == 0) {
          password = (z.stdout as String).replaceAll(RegExp(r'[\r\n]+$'), '');
        } else {
          return _LinuxSudoOutcome.cancelled;
        }
      } on ProcessException {
        password = null;
      }
    }

    if (password == null && kdialogBin != null) {
      try {
        final k = await Process.run(kdialogBin, [
          '--title',
          'Poly Music',
          '--password',
          promptText,
        ]);
        if (k.exitCode == 0) {
          password = (k.stdout as String).replaceAll(RegExp(r'[\r\n]+$'), '');
        } else {
          return _LinuxSudoOutcome.cancelled;
        }
      } on ProcessException {
        return _LinuxSudoOutcome.unavailable;
      }
    }

    if (password == null) return _LinuxSudoOutcome.unavailable;
    if (password.isEmpty) return _LinuxSudoOutcome.cancelled;

    try {
      final proc = await Process.start(
        sudoBin,
        ['-S', '-k', '-p', '', dpkgBin, '-i', '--', tmpDeb.path],
      );
      // Drain stdout/stderr concurrently so dpkg output > 64 KB never deadlocks the OS pipe.
      unawaited(proc.stdout.drain<void>().catchError((_) {}));
      unawaited(proc.stderr.drain<void>().catchError((_) {}));
      proc.stdin.writeln(password);
      await proc.stdin.flush();
      await proc.stdin.close();
      final code = await proc.exitCode;
      return code == 0
          ? _LinuxSudoOutcome.success
          : _LinuxSudoOutcome.wrongPassword;
    } catch (_) {
      return _LinuxSudoOutcome.unavailable;
    }
  }

  Future<bool> _replaceLinuxAppImage(File downloaded, String appImagePath) async {
    final tmpNew = File('$appImagePath.poly-new');
    try {
      await downloaded.copy(tmpNew.path);
      final chmodBin = _resolveVerifiedLinuxBinary(const ['/usr/bin/chmod', '/bin/chmod']);
      if (chmodBin != null) {
        await Process.run(chmodBin, ['+x', '--', tmpNew.path]);
      }
      await tmpNew.rename(appImagePath);
      return true;
    } catch (_) {
      await _safeDelete(tmpNew);
      return false;
    }
  }

  Future<void> _startDetachedWindowsProcess(WindowsRelaunchSpec spec) async {
    final starter = debugWindowsProcessStarter;
    if (starter != null) {
      await starter(spec);
      return;
    }
    await Process.start(
      spec.executable,
      spec.arguments,
      workingDirectory: spec.workingDirectory,
      environment: spec.environment,
      mode: ProcessStartMode.detached,
    );
  }

  Future<void> _shutdownForWindowsRelaunch() async {
    final beforeExit = onBeforeRelaunchExit;
    if (beforeExit != null) {
      try {
        await beforeExit().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    final quitFn = debugWindowsQuitApp;
    try {
      if (quitFn != null) {
        await quitFn().timeout(const Duration(seconds: 2));
      } else {
        await WinPlatformService.instance
            .quitApp()
            .timeout(const Duration(seconds: 2));
      }
    } catch (_) {}
    final waitDuration =
        debugWindowsRelaunchExitDelay ?? const Duration(milliseconds: 1500);
    if (waitDuration > Duration.zero) {
      await Future.delayed(waitDuration);
    }
    final exitFn = debugExitProcess;
    if (exitFn != null) {
      exitFn(0);
    } else {
      exit(0);
    }
  }

  Future<void> relaunchUpdatedApp() async {
    final exe = _relaunchExePath;
    if (exe == null || exe.isEmpty) return;
    stage = UpdateStage.installing;
    progress = null;
    status = tr('Перезапускаю…');
    notifyListeners();
    try {
      if (Platform.isLinux) {
        // Wait for our current PID to exit completely so GApplication releases
        // the single-instance D-Bus name before the updated binary starts.
        await Process.start(
          '/bin/sh',
          [
            '-c',
            r'p="$1"; shift; i=0; while kill -0 "$p" 2>/dev/null && [ "$i" -lt 80 ]; do sleep 0.1; i=$((i+1)); done; exec "$@" >/dev/null 2>&1',
            'poly_relaunch',
            '$pid',
            exe,
          ],
          mode: ProcessStartMode.detached,
        );
        exit(0);
      } else if (Platform.isWindows) {
        // Launch the updated executable directly as a native GUI process (no
        // powershell.exe/cmd.exe wrapper — PowerShell 5.1 exits immediately
        // when spawned with DETACHED_PROCESS / without a console host). The
        // new stub/runner waits on POLY_WAIT_PID until this process exits.
        final spec = buildWindowsRelaunchSpec(exe);
        await _startDetachedWindowsProcess(spec);
        await _shutdownForWindowsRelaunch();
      } else {
        await Process.start(
          exe,
          const <String>[],
          mode: ProcessStartMode.detached,
        );
        await Future.delayed(const Duration(milliseconds: 250));
        exit(0);
      }
    } catch (_) {
      _fail(tr('Не удалось запустить обновление'));
    }
  }

  Future<Directory> _updateDir() async {
    final dir = Directory(
      '${(await getApplicationSupportDirectory()).path}/ota_update',
    );
    await dir.create(recursive: true);
    return dir;
  }

  String _artifactFileName(ResolvedPlatformRelease rel) {
    switch (rel.kind) {
      case UpdateArtifactKind.androidApk:
        return 'poly-update.apk';
      case UpdateArtifactKind.windowsExe:
        return 'PolyMusic-update-${rel.versionCode}.exe';
      case UpdateArtifactKind.linuxAppImage:
        return 'PolyMusic-update-${rel.versionCode}.AppImage';
      case UpdateArtifactKind.linuxDeb:
        return 'polymusic-update-${rel.versionCode}.deb';
    }
  }

  Future<File?> _findVerifiedStagedFile(ResolvedPlatformRelease rel) async {
    if (!rel.hasValidSha256) return null;
    try {
      final dir = await _updateDir();
      final candidate = File('${dir.path}/${_artifactFileName(rel)}');
      if (!candidate.existsSync()) return null;
      final got = await _sha256File(candidate);
      if (got == rel.sha256) return candidate;
    } catch (_) {}
    return null;
  }

  Future<void> _cleanupStaleUpdates() async {
    try {
      final dir = await _updateDir();
      if (!dir.existsSync()) return;
      final activeLauncherNorm = (Platform.environment['POLY_LAUNCHER_EXE'] ?? '')
          .trim()
          .replaceAll('/', r'\')
          .toLowerCase();
      await for (final entity in dir.list()) {
        if (entity is File) {
          final entityNorm =
              entity.path.trim().replaceAll('/', r'\').toLowerCase();
          if (activeLauncherNorm.isNotEmpty &&
              entityNorm == activeLauncherNorm) {
            continue;
          }
          await _safeDelete(entity);
        }
      }
    } catch (_) {}
  }

  Future<String> _sha256File(File file) async =>
      (await sha256.bind(file.openRead()).first).toString().toLowerCase();

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Android delta patch: rebuilds the new APK from the installed APK + zstd patch.
  Future<File?> _viaPatch(
    ResolvedPlatformRelease rel, {
    required bool sendAuth,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
    if (rel.patches.isEmpty) return null;
    try {
      final apk = await _install.invokeMethod<String>('apkPath');
      if (apk == null) return null;
      progress = null;
      status = tr('Готовлю обновление…');
      notifyListeners();
      final mine = await _sha256File(File(apk));
      final p = rel.patches[mine];
      if (p is! Map || p['url'] is! String) return null;
      final patchUri = resolveSafeUpdateUri(p['url'] as String);
      if (patchUri == null) return null;
      final useAuth = sendAuth &&
          _isOriginAuthUri(patchUri) &&
          !patchUri.queryParameters.containsKey('t');
      final patch = await _download(patchUri, 'poly-update.zst', sendAuth: useAuth);
      progress = null;
      status = tr('Собираю обновление…');
      notifyListeners();
      final out = File('${patch.parent.path}/poly-update.apk');
      await applyApkPatch(old: apk, patch: patch.path, out: out.path);
      await _safeDelete(patch);
      final got = await _sha256File(out);
      if (got == rel.sha256) return out;
      await _safeDelete(out);
    } catch (_) {
      if (_cancelled) rethrow;
    }
    progress = 0;
    status = tr('Скачиваю…');
    notifyListeners();
    return null;
  }

  /// Range-by-range download; a stalled or failed range is retried on its own.
  Future<File> _download(Uri uri, String name, {bool sendAuth = false}) async {
    final safeUri = resolveSafeUpdateUri(uri.toString());
    if (safeUri == null) {
      throw StateError('disallowed update host');
    }
    final allowAuth = sendAuth && _isOriginAuthUri(safeUri);
    final dir = await _updateDir();
    final file = File('${dir.path}/$name');
    if (await file.exists()) await file.delete();
    var sink = file.openWrite();
    final client = http.Client();
    try {
      int? total;
      var pos = 0;
      while (total == null || pos < total) {
        if (_cancelled) throw StateError('cancelled');
        final end = pos + _chunk - 1;
        List<int>? bytes;
        var streamedDirect = false;
        for (var attempt = 0; attempt < _tries && bytes == null && !streamedDirect; attempt++) {
          if (_cancelled) throw StateError('cancelled');
          if (attempt > 0) {
            progress = total == null ? 0 : pos / total;
            status = tr('Связь оборвалась, пробую ещё раз…');
            notifyListeners();
            await Future.delayed(Duration(seconds: attempt * 2));
          }
          var wroteDirectBytes = 0;
          try {
            final req = http.Request('GET', safeUri)
              ..followRedirects = false
              ..headers['Range'] = 'bytes=$pos-$end';
            if (allowAuth) req.headers.addAll(Api.instance.authHeaders);
            final streamed = await client.send(req).timeout(_chunkTimeout);
            if (streamed.statusCode == 206) {
              final range = streamed.headers['content-range'] ?? '';
              if (!range.trim().startsWith('bytes $pos-')) continue;
              final parsedTotal = int.tryParse(range.split('/').last);
              if (parsedTotal == null ||
                  parsedTotal <= 0 ||
                  parsedTotal > _maxUpdateBytes) {
                throw StateError('update exceeds size limit');
              }
              if (total != null && parsedTotal != total) {
                throw StateError('content-range mismatch');
              }
              total ??= parsedTotal;
              final buf = BytesBuilder(copy: false);
              await for (final chunk in streamed.stream.timeout(_chunkTimeout)) {
                if (_cancelled) throw StateError('cancelled');
                buf.add(chunk);
                if (pos + buf.length > _maxUpdateBytes ||
                    buf.length > _chunk * 2) {
                  throw StateError('chunk exceeds size limit');
                }
              }
              bytes = buf.takeBytes();
            } else if (streamed.statusCode == 200 && pos == 0) {
              final cl = streamed.contentLength;
              if (cl != null && cl > _maxUpdateBytes) {
                throw StateError('update exceeds size limit');
              }
              var lastPct = -1;
              await for (final chunk in streamed.stream.timeout(_chunkTimeout)) {
                if (_cancelled) throw StateError('cancelled');
                if (chunk.isEmpty) continue;
                wroteDirectBytes += chunk.length;
                if (wroteDirectBytes > _maxUpdateBytes) {
                  throw StateError('update exceeds size limit');
                }
                sink.add(chunk);
                if (cl != null && cl > 0) {
                  final pct = (wroteDirectBytes * 100 / cl).round().clamp(0, 100);
                  if (pct != lastPct) {
                    lastPct = pct;
                    progress = wroteDirectBytes / cl;
                    status = tr('Скачиваю… {p}%').replaceAll('{p}', '$pct');
                    notifyListeners();
                  }
                }
              }
              if (wroteDirectBytes == 0 || (cl != null && wroteDirectBytes < cl)) {
                throw const HttpException('incomplete response');
              }
              total = wroteDirectBytes;
              pos = wroteDirectBytes;
              streamedDirect = true;
            }
          } on StateError {
            rethrow;
          } catch (_) {
            // Reset partial file if a direct 200 OK stream failed mid-transfer.
            if (wroteDirectBytes > 0) {
              try {
                await sink.close();
              } catch (_) {}
              await _safeDelete(file);
              sink = file.openWrite();
            }
            // timeout / dropped connection → next attempt
          }
        }
        if (!streamedDirect) {
          if (bytes == null || bytes.isEmpty || pos + bytes.length > _maxUpdateBytes) {
            throw StateError('download failed');
          }
          sink.add(bytes);
          pos += bytes.length;
        }
        if (total != null && total > 0) {
          progress = pos / total;
          status = tr('Скачиваю… {p}%')
              .replaceAll('{p}', '${(pos * 100 / total).round()}');
          notifyListeners();
        }
      }
    } finally {
      client.close();
      await sink.close();
    }
    return file;
  }

  void _fail(String msg) {
    stage = UpdateStage.error;
    progress = null;
    errorMessage = msg;
    status = msg;
    notifyListeners();
  }
}

class UpdateButton extends StatelessWidget {
  const UpdateButton({super.key, required this.release});

  /// {"url": "/download/…apk[?t=…]", "sha256": "…", "version_name": …} from /api/app/version.
  final Map<String, dynamic> release;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: AppUpdater.instance,
      builder: (context, _) {
        final updater = AppUpdater.instance;
        final resolved = resolvePlatformRelease(release);
        final busy = updater.stage == UpdateStage.downloading ||
            updater.stage == UpdateStage.verifying ||
            updater.stage == UpdateStage.installing;
        final cs = Theme.of(context).colorScheme;
        final buttonLabel = updater.isReadyToRestart
            ? tr('Перезапустить')
            : updater.isReadyToInstall
                ? tr('Установить')
                : tr('Обновить');

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (updater.progress != null) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: LinearProgressIndicator(
                  value: updater.progress == 0 ? null : updater.progress,
                  minHeight: 6,
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (updater.status != null) ...[
              Text(
                updater.status!,
                style: TextStyle(color: cs.onTertiaryContainer),
              ),
              if (!kIsWeb &&
                  defaultTargetPlatform == TargetPlatform.android &&
                  updater.stage == UpdateStage.downloading) ...[
                const SizedBox(height: 3),
                Text(
                  tr('Можно выйти в меню или свернуть приложение — загрузка продолжится в фоне'),
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onTertiaryContainer.withValues(alpha: 0.78),
                  ),
                ),
              ],
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                Expanded(
                  child: FilledButton(
                    onPressed: busy || resolved == null
                        ? null
                        : () {
                            if (updater.isReadyToRestart) {
                              unawaited(updater.relaunchUpdatedApp());
                            } else if (updater.isReadyToInstall &&
                                resolved.kind == UpdateArtifactKind.androidApk) {
                              unawaited(updater.installReadyAndroidUpdate());
                            } else {
                              unawaited(
                                updater.downloadAndApply(
                                  resolved,
                                  background: false,
                                ),
                              );
                            }
                          },
                    child: Text(buttonLabel),
                  ),
                ),
                if (updater.stage == UpdateStage.downloading) ...[
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: updater.cancel,
                    child: Text(tr('Отмена')),
                  ),
                ],
              ],
            ),
          ],
        );
      },
    );
  }
}

/// Non-blocking compact floating bar mounted above the mobile `MiniPlayer` while
/// an Android OTA update is downloading in the background or ready to install.
/// Lets the user freely browse the app or switch apps without losing progress.
class FloatingUpdateBar extends StatelessWidget {
  const FloatingUpdateBar({super.key, this.onOpenSettings});

  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const SizedBox.shrink();
    }
    return ListenableBuilder(
      listenable: AppUpdater.instance,
      builder: (context, _) {
        final updater = AppUpdater.instance;
        if (updater.floatingDismissed) return const SizedBox.shrink();
        final st = updater.stage;
        final active = st == UpdateStage.downloading ||
            st == UpdateStage.verifying ||
            updater.isReadyToInstall;
        if (!active) return const SizedBox.shrink();

        final cs = Theme.of(context).colorScheme;
        final ver = updater.available?.versionName ?? '';
        final ready = updater.isReadyToInstall;
        final pct = updater.progress != null && updater.progress! > 0
            ? ' ${(updater.progress! * 100).round()}%'
            : '';
        final label = ready
            ? (ver.isNotEmpty
                ? tr('Обновление {v} готово').replaceAll('{v}', ver)
                : tr('Обновление готово'))
            : st == UpdateStage.verifying
                ? tr('Проверяю обновление…')
                : (ver.isNotEmpty
                    ? '${tr('Загрузка')} $ver$pct'
                    : '${tr('Скачиваю…')}$pct');

        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
          child: Material(
            color: ready
                ? cs.primaryContainer
                : cs.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(18),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: ready
                  ? () => unawaited(updater.installReadyAndroidUpdate())
                  : onOpenSettings,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                    child: Row(
                      children: [
                        Icon(
                          ready
                              ? Icons.system_update_rounded
                              : Icons.downloading_rounded,
                          size: 18,
                          color: ready ? cs.onPrimaryContainer : cs.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: ready
                                  ? cs.onPrimaryContainer
                                  : cs.onSurface,
                            ),
                          ),
                        ),
                        if (ready) ...[
                          const SizedBox(width: 6),
                          FilledButton(
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, 32),
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () =>
                                unawaited(updater.installReadyAndroidUpdate()),
                            child: Text(
                              tr('Установить'),
                              style: const TextStyle(fontSize: 12.5),
                            ),
                          ),
                        ],
                        IconButton(
                          tooltip: ready ? tr('Скрыть') : tr('Отмена'),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 32,
                            height: 32,
                          ),
                          onPressed: ready
                              ? updater.dismissFloatingBar
                              : updater.cancel,
                          icon: Icon(
                            Icons.close_rounded,
                            size: 18,
                            color: ready
                                ? cs.onPrimaryContainer.withValues(alpha: 0.78)
                                : cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!ready)
                    LinearProgressIndicator(
                      value: (updater.progress == null || updater.progress == 0)
                          ? null
                          : updater.progress,
                      minHeight: 3,
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Release notes block that automatically expands/collapses when text exceeds
/// [collapsedMaxLines], solving clipped update changelogs on mobile and desktop.
class ExpandableReleaseNotes extends StatefulWidget {
  const ExpandableReleaseNotes({
    super.key,
    required this.notes,
    this.style,
    this.toggleColor,
    this.collapsedMaxLines = 3,
    this.onOpenHistory,
  });

  final String notes;
  final TextStyle? style;
  final Color? toggleColor;
  final int collapsedMaxLines;
  final VoidCallback? onOpenHistory;

  @override
  State<ExpandableReleaseNotes> createState() => _ExpandableReleaseNotesState();
}

class _ExpandableReleaseNotesState extends State<ExpandableReleaseNotes> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final text = widget.notes.trim();
    if (text.isEmpty) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF141416);
    final effectiveStyle = widget.style ??
        TextStyle(
          fontSize: 12.6,
          height: 1.42,
          color: ink.withValues(alpha: 0.72),
        );
    final actionColor = widget.toggleColor ?? ink.withValues(alpha: 0.90);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth.isFinite && constraints.maxWidth > 0
            ? constraints.maxWidth
            : 320.0;
        final painter = TextPainter(
          text: TextSpan(text: text, style: effectiveStyle),
          maxLines: widget.collapsedMaxLines,
          textDirection: Directionality.of(context),
        )..layout(maxWidth: maxWidth);
        final overflows = painter.didExceedMaxLines;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AnimatedCrossFade(
              duration: const Duration(milliseconds: 180),
              crossFadeState: _expanded || !overflows
                  ? CrossFadeState.showSecond
                  : CrossFadeState.showFirst,
              firstChild: Text(
                text,
                maxLines: widget.collapsedMaxLines,
                overflow: TextOverflow.ellipsis,
                style: effectiveStyle,
              ),
              secondChild: SelectableText(
                text,
                style: effectiveStyle,
              ),
            ),
            if (overflows || widget.onOpenHistory != null) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 14,
                runSpacing: 4,
                children: [
                  if (overflows)
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => setState(() => _expanded = !_expanded),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          _expanded ? tr('Свернуть') : tr('Показать полностью'),
                          style: TextStyle(
                            fontSize: 12.2,
                            fontWeight: FontWeight.w600,
                            color: actionColor,
                          ),
                        ),
                      ),
                    ),
                  if (widget.onOpenHistory != null)
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: widget.onOpenHistory,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          tr('История обновлений'),
                          style: TextStyle(
                            fontSize: 12.2,
                            fontWeight: FontWeight.w500,
                            color: ink.withValues(alpha: 0.56),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}

/// Flow-styled in-app release changelog viewer (modal dialog on desktop,
/// draggable sheet on mobile). Allows inspecting full release notes even after
/// installing an update.
Future<void> showChangelogSheet(
  BuildContext context, {
  String? currentVersion,
}) async {
  final isDesktop = !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);
  final cleanCurrent = (currentVersion ?? '')
      .replaceAll('Poly Music', '')
      .split('+')
      .first
      .replaceFirst(RegExp(r'^[vV\s]+'), '')
      .trim();

  if (isDesktop) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final border = (isDark ? Colors.white : const Color(0xFF141416))
        .withValues(alpha: 0.12);
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: border, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560, maxHeight: 620),
          child: _ChangelogContent(
            currentVersion: cleanCurrent,
            isDialog: true,
          ),
        ),
      ),
    );
    return;
  }

  final isDark = Theme.of(context).brightness == Brightness.dark;
  final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: bg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.94,
      expand: false,
      builder: (ctx, scrollCtrl) => _ChangelogContent(
        currentVersion: cleanCurrent,
        scrollController: scrollCtrl,
        isDialog: false,
      ),
    ),
  );
}

class _ChangelogContent extends StatefulWidget {
  const _ChangelogContent({
    required this.currentVersion,
    required this.isDialog,
    this.scrollController,
  });

  final String currentVersion;
  final bool isDialog;
  final ScrollController? scrollController;

  @override
  State<_ChangelogContent> createState() => _ChangelogContentState();
}

class _ChangelogContentState extends State<_ChangelogContent> {
  late Future<List<ChangelogReleaseEntry>> _future;
  String _resolvedCurrent = '';

  @override
  void initState() {
    super.initState();
    _resolvedCurrent = widget.currentVersion;
    _future = AppUpdater.instance.fetchChangelog();
    if (_resolvedCurrent.isEmpty && !kIsWeb) {
      unawaited(PackageInfo.fromPlatform().then((info) {
        if (mounted && info.version.isNotEmpty) {
          setState(() => _resolvedCurrent = info.version.trim());
        }
      }).catchError((_) {}));
    }
  }

  String _formatDate(String iso) {
    if (iso.length < 10) return '';
    final d = iso.substring(0, 10).split('-');
    if (d.length != 3) return '';
    return '${d[2]}.${d[1]}.${d[0]}';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF141416);
    final ink2 = ink.withValues(alpha: 0.62);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.isDialog)
          Center(
            child: Container(
              margin: const EdgeInsets.only(top: 10, bottom: 4),
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: ink.withValues(alpha: 0.20),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(20, widget.isDialog ? 18 : 10, 14, 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr('История обновлений'),
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: ink,
                      ),
                    ),
                    if (_resolvedCurrent.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        '${tr('Установлена версия')} $_resolvedCurrent',
                        style: TextStyle(fontSize: 12.2, color: ink2),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: tr('Закрыть'),
                onPressed: () => Navigator.of(context).pop(),
                icon: Icon(Icons.close_rounded, color: ink2, size: 20),
              ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: hairline),
        Expanded(
          child: FutureBuilder<List<ChangelogReleaseEntry>>(
            future: _future,
            builder: (context, snap) {
              if (snap.connectionState == ConnectionState.waiting) {
                return Center(
                  child: SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: ink.withValues(alpha: 0.6),
                    ),
                  ),
                );
              }
              final entries = snap.data ?? const <ChangelogReleaseEntry>[];
              if (entries.isEmpty) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          tr('Не удалось загрузить историю обновлений'),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: ink2, fontSize: 13.5),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton(
                          onPressed: () => setState(() {
                            _future = AppUpdater.instance.fetchChangelog();
                          }),
                          child: Text(tr('Повторить')),
                        ),
                      ],
                    ),
                  ),
                );
              }

              return ListView.separated(
                controller: widget.scrollController,
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
                itemCount: entries.length,
                separatorBuilder: (_, _) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Divider(height: 1, thickness: 1, color: hairline),
                ),
                itemBuilder: (context, idx) {
                  final e = entries[idx];
                  final isCurrent = _resolvedCurrent.isNotEmpty &&
                      e.version == _resolvedCurrent;
                  final dateStr = _formatDate(e.publishedAt);
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            'v${e.version}',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: ink,
                            ),
                          ),
                          if (isCurrent)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: ink,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                tr('Установлена'),
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: isDark ? Colors.black : Colors.white,
                                ),
                              ),
                            ),
                          if (e.isBeta)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: ink.withValues(alpha: 0.28),
                                  width: 1,
                                ),
                              ),
                              child: Text(
                                'BETA',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: 0.6,
                                  color: ink2,
                                ),
                              ),
                            ),
                          if (dateStr.isNotEmpty)
                            Text(
                              dateStr,
                              style: TextStyle(
                                fontSize: 11.8,
                                color: ink.withValues(alpha: 0.42),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      SelectableText(
                        e.notes,
                        style: TextStyle(
                          fontSize: 13.2,
                          height: 1.48,
                          color: ink.withValues(alpha: 0.80),
                        ),
                      ),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}
