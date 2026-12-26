// Account sync of likes, playlists, stats, search history and «не интересно».
//
// Per document the phone remembers the server revision and the value it last synced
// (`sync_base_<key>`). On sync:
//   - server newer, phone unchanged since the base → take the server's value
//     (so removals made on another phone arrive here too);
//   - both changed → merge in the core (unions; stats take the max) and upload;
//   - only the phone changed → upload.
// A 409 means another phone wrote in between: merge with what it wrote and retry.
import 'dart:async' show Timer, unawaited;
import 'dart:convert' show jsonDecode, jsonEncode;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;

import 'api.dart';
import 'updater.dart' show AppUpdater;
import 'app_gradient.dart'
    show appGradient, clearAccountPinnedGradientArt, currentDeviceThemePayload, loadAppGradient;
import 'artist_page.dart' show downloadsVersion;
import 'history.dart' show historyVersion;
import 'library_page.dart' show playlistsVersion;
import 'listen_sync.dart'
    show
        exportListeningBundle,
        importListeningBundle,
        mergeListeningBundles,
        yearStatsSettingKey;
import 'player_extras.dart' show favoritesVersion;
import 'profile_page.dart' show profileVersion;
import 'search_source_preset.dart' show normalizeArtistSource;
import 'smart_wave.dart' show resetSmartWaveAccountState;
import 'src/rust/api/library.dart';
import 'tile_order.dart';
import 'wave_collections.dart' show resetWaveCollectionsAccountData;

const syncKeys = ['favorites', 'playlists', 'stats', 'history', 'nope', 'followed'];
const cachedAccountMetaKey = 'cached_account_meta_v1';
const syncDirtyKey = 'sync_dirty_v1';
const syncOwnerAccountKey = 'sync_owner_account_id_v1';

const List<String> _syncMetaKeys = [
  ...syncKeys,
  'profile_privacy',
  'profile_theme',
  'profile_showcase',
  'tiles_layout',
  'settings',
];

/// Account-scoped settings stored in the shared local SQLite `settings` table
/// that MUST be cleared whenever an account signs out or switches so zero data
/// can leak or merge into the next account on the same device.
///
/// Device-level preferences (`ui_lang`, `ui_accent`, `ui_haptics`, `ui_icon_*`,
/// `ui_desktop_*`, `app_gradient_v1`, `audio_*`, `eq_gains_v1`, `stream_kbps`,
/// `win_audio_device`, `cache_*`, `anim_*`, `aod_*`, `auto_update_*`,
/// `close_to_tray`, `global_hotkeys`, `sync_device_id`, and local `imported`
/// audio files) are intentionally preserved.
const List<String> _accountScopedSettingsToClear = [
  'fav_order_v1',
  'profile_privacy_v1',
  'profile_showcase_v1',
  'profile_showcase_meta_v1',
  'profile_bio_v1',
  'profile_banner_v1',
  'profile_order',
  'stats_layout_v2',
  'playlist_share_cache',
  'listen_history_v1',
  'listen_log_v1',
  'listen_buckets_v1',
  yearStatsSettingKey,
  'wave_cache_v1',
  'wave_track_bans_v1',
  'flutter_downloads_v1',
  'last_playback_v1',
  'eq_track_overrides_v1',
  'track_source_overrides_v1',
  'imported_links_history_v1',
  'auto_download_playlist_ids_v1',
  'notif_last_id_v1',
  cachedAccountMetaKey,
  'cached_own_profile_v1',
  'sync_last',
  syncDirtyKey,
  syncOwnerAccountKey,
];

Future<void> cacheLocalAccountMeta(Account acc) async {
  if (acc.id <= 0 && (acc.username == null || acc.username!.isEmpty)) return;
  try {
    await setSetting(key: cachedAccountMetaKey, value: jsonEncode(acc.json));
  } catch (_) {}
}

Future<Account?> loadCachedAccountMeta() async {
  try {
    final raw = await getSetting(key: cachedAccountMetaKey);
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Account(Map<String, dynamic>.from(decoded));
  } catch (_) {}
  return null;
}

/// Bumped after a sync changed local data, so screens reload.
final ValueNotifier<int> syncVersion = ValueNotifier(0);

/// Last successful sync (null = never in this run).
final ValueNotifier<DateTime?> lastSync = ValueNotifier(null);

bool _running = false;
bool _pendingSync = false;
bool _checkingDirtyOnStart = false;
int _dirtyEpoch = 0;
int _syncSessionEpoch = 0;
int? _awaitingInitialPullForAccountId;
int? _verifiedOwnerAccountId;
Future<void> _dirtyWriteChain = Future.value();
Future<void> _lifecycleQueue = Future.value();
Timer? _syncDebounce;
int _applyingRemoteDepth = 0;
String? _lastPushedThemeJson;
int _lastPushedThemeSessionGen = -1;
int _lastPushedDownloadsVersion = -1;
int _lastPushedDownloadsSessionGen = -1;
DateTime? _lastFollowsReconcileAt;
int _lastFollowsReconcileSessionGen = -1;
bool _followsDirty = false;
const Duration _followsReconcileCooldown = Duration(minutes: 5);

void _resetSyncThrottles() {
  _lastPushedThemeJson = null;
  _lastPushedThemeSessionGen = -1;
  _lastPushedDownloadsVersion = -1;
  _lastPushedDownloadsSessionGen = -1;
  _lastFollowsReconcileAt = null;
  _lastFollowsReconcileSessionGen = -1;
  _followsDirty = false;
}

/// Optional UI-layer callback wired by `main.dart` to clear static screen caches
/// on sign-out / account switch without coupling `sync.dart` to every view.
void Function()? onResetUiMemoryCaches;

/// Test-only API overrides so multi-account isolation & sync races can be tested
/// deterministically without hitting the live network.
@visibleForTesting
Future<Map<String, dynamic>> Function()? debugSyncGetOverride;
@visibleForTesting
Future<int> Function(String key, String value, int baseRev)? debugSyncPutOverride;
@visibleForTesting
Future<Map<String, dynamic>> Function()? debugFollowsOverride;
@visibleForTesting
Future<Map<String, dynamic>> Function(String source, String name, {String? avatar})?
    debugFollowArtistOverride;
@visibleForTesting
Future<Map<String, dynamic>> Function(String source, String name)?
    debugUnfollowArtistOverride;
@visibleForTesting
Future<Map<String, dynamic>> Function(Map<String, dynamic>? theme)?
    debugPutSessionThemeOverride;
@visibleForTesting
Future<Map<String, dynamic>> Function({bool refresh})? debugRefreshMeOverride;

@visibleForTesting
void resetSyncTestingOverrides() {
  debugSyncGetOverride = null;
  debugSyncPutOverride = null;
  debugFollowsOverride = null;
  debugFollowArtistOverride = null;
  debugUnfollowArtistOverride = null;
  debugPutSessionThemeOverride = null;
  debugRefreshMeOverride = null;
  _awaitingInitialPullForAccountId = null;
  _verifiedOwnerAccountId = null;
  _running = false;
  _pendingSync = false;
  _checkingDirtyOnStart = false;
  _resetSyncThrottles();
  cancelScheduledSync();
}

Future<Map<String, dynamic>> _apiSyncGet() =>
    debugSyncGetOverride != null ? debugSyncGetOverride!() : Api.instance.syncGet();

Future<int> _apiSyncPut(String key, String value, int baseRev) =>
    debugSyncPutOverride != null
        ? debugSyncPutOverride!(key, value, baseRev)
        : Api.instance.syncPut(key, value, baseRev);

Future<Map<String, dynamic>> _apiFollows() =>
    debugFollowsOverride != null ? debugFollowsOverride!() : Api.instance.follows();

Future<Map<String, dynamic>> _apiFollowArtist(String source, String name, {String? avatar}) =>
    debugFollowArtistOverride != null
        ? debugFollowArtistOverride!(source, name, avatar: avatar)
        : Api.instance.followArtist(source, name, avatar: avatar);

Future<Map<String, dynamic>> _apiUnfollowArtist(String source, String name) =>
    debugUnfollowArtistOverride != null
        ? debugUnfollowArtistOverride!(source, name)
        : Api.instance.unfollowArtist(source, name);

Future<Map<String, dynamic>> _apiPutSessionTheme(Map<String, dynamic>? theme) =>
    debugPutSessionThemeOverride != null
        ? debugPutSessionThemeOverride!(theme)
        : Api.instance.putSessionTheme(theme);

Future<Map<String, dynamic>> _apiRefreshMe({bool refresh = false}) =>
    debugRefreshMeOverride != null
        ? debugRefreshMeOverride!(refresh: refresh)
        : Api.instance.refreshMe(refresh: refresh);

Future<T> _serializedLifecycle<T>(Future<T> Function() fn) {
  final next = _lifecycleQueue.then((_) => fn());
  _lifecycleQueue = next.then((_) {}, onError: (_) {});
  return next;
}

/// Returns true only when local library/profile data is verified to belong to
/// [accountId] and (after a fresh sign-in) initial server sync has finished.
/// Prevents `publishProfile()` from overwriting a newly logged-in account's
/// server profile snapshot with empty or another account's local state.
Future<bool> canPublishProfileFor(int accountId) async {
  if (!Api.instance.signedIn || accountId <= 0) return false;
  if ((Api.instance.account.value?.id ?? 0) != accountId) return false;
  if (_awaitingInitialPullForAccountId == accountId) return false;
  if (_verifiedOwnerAccountId == accountId) return true;
  try {
    final owner = (await getSetting(key: syncOwnerAccountKey) ?? '').trim();
    if (owner.isNotEmpty && owner != '$accountId') return false;
  } catch (_) {}
  return true;
}

/// Wires sync & session isolation hooks synchronously (safe to call before `Api.restore()`).
void wireAccountSyncHooks() {
  TileOrder.instance.onSyncRequested = () => scheduleSync();
  Api.instance.onSessionCleared = () => wipeLocalAccountData();
  Api.instance.onBeforeSessionStart = (accountId) => prepareForAccountSignIn(accountId);
}

void _enqueueDirtyFlag(String value) {
  _dirtyWriteChain = _dirtyWriteChain
      .then((_) => setSetting(key: syncDirtyKey, value: value))
      .catchError((_) {});
}

/// True while remote server updates are being applied locally so reactive
/// listeners do not bounce back a redundant `scheduleSync()`.
bool get isApplyingRemote => _applyingRemoteDepth > 0;

Future<T> runApplyingRemote<T>(Future<T> Function() action) async {
  _applyingRemoteDepth++;
  try {
    return await action();
  } finally {
    _applyingRemoteDepth--;
  }
}

void runApplyingRemoteSync(void Function() action) {
  _applyingRemoteDepth++;
  try {
    action();
  } finally {
    _applyingRemoteDepth--;
  }
}

void _wireSyncHooksOnly() {
  wireAccountSyncHooks();
}

void ensureSyncHooks() {
  _wireSyncHooksOnly();
  if (_checkingDirtyOnStart) return;
  _checkingDirtyOnStart = true;
  unawaited(_flushDirtyOnStart());
}

Future<void> _flushDirtyOnStart() async {
  try {
    final dirty = await getSetting(key: syncDirtyKey);
    if (dirty == '1' && Api.instance.signedIn && !isApplyingRemote) {
      if (_running) {
        _pendingSync = true;
      } else {
        unawaited(syncNow().catchError((Object e) {
          debugPrint('[sync] startup flush error: $e');
        }));
      }
    }
  } catch (_) {
  } finally {
    _checkingDirtyOnStart = false;
  }
}

void cancelScheduledSync() {
  _syncDebounce?.cancel();
  _syncDebounce = null;
  _pendingSync = false;
}

void scheduleSync([
  Duration delay = const Duration(milliseconds: 300),
  bool markDirty = true,
]) {
  if (!Api.instance.signedIn || isApplyingRemote) return;
  if (markDirty) {
    _dirtyEpoch++;
    _enqueueDirtyFlag('1');
  }
  if (_running) {
    _pendingSync = true;
    return;
  }
  _syncDebounce?.cancel();
  if (delay <= Duration.zero) {
    _syncDebounce = null;
    unawaited(syncNow().catchError((Object e) {
      debugPrint('[sync] syncNow error: $e');
    }));
    return;
  }
  _syncDebounce = Timer(delay, () {
    _syncDebounce = null;
    if (!Api.instance.signedIn || isApplyingRemote) return;
    if (_running) {
      _pendingSync = true;
      return;
    }
    unawaited(syncNow().catchError((Object e) {
      debugPrint('[sync] syncNow error: $e');
    }));
  });
}

/// Best-effort flush of pending offline edits right before an explicit user logout,
/// capped to [timeout] so offline logout is never blocked.
Future<void> flushPendingSyncBeforeLogout({
  Duration timeout = const Duration(seconds: 3),
}) async {
  if (!Api.instance.signedIn) return;
  try {
    final dirty = await getSetting(key: syncDirtyKey);
    if (dirty == '1') {
      await syncNow().timeout(timeout);
    }
  } catch (_) {}
}

/// Ensures local account data belongs to [accountId] on startup `restore()`.
/// If local data belongs to a different account (e.g. crash during account switch),
/// wipes it immediately so stale playback/library data is never loaded.
Future<void> ensureLocalAccountOwnership(int accountId) async {
  if (accountId <= 0) return;
  await _serializedLifecycle(() async {
    final storedOwner = (await getSetting(key: syncOwnerAccountKey) ?? '').trim();
    final cachedMeta = await loadCachedAccountMeta();
    final mismatch = (storedOwner.isNotEmpty && storedOwner != '$accountId') ||
        (storedOwner.isEmpty &&
            cachedMeta != null &&
            cachedMeta.id > 0 &&
            cachedMeta.id != accountId);
    if (mismatch) {
      await _wipeLocalAccountDataUnlocked();
      await setSetting(key: syncOwnerAccountKey, value: '$accountId');
      _awaitingInitialPullForAccountId = accountId;
      _verifiedOwnerAccountId = null;
    } else if (storedOwner.isEmpty) {
      await setSetting(key: syncOwnerAccountKey, value: '$accountId');
    }
  });
}

/// Called right BEFORE committing a fresh login session (`Api._setSession`).
/// Always wipes local account data whenever the stored owner does not match
/// [accountId] — including when `sync_owner_account_id_v1` is empty (covering
/// users who logged out on `<= 1.4.81` and upgraded before signing into another
/// account).
Future<void> prepareForAccountSignIn(int accountId) => _serializedLifecycle(() async {
      _syncSessionEpoch++;
      cancelScheduledSync();
      final storedOwner = (await getSetting(key: syncOwnerAccountKey) ?? '').trim();
      if (accountId <= 0 || storedOwner != '$accountId') {
        await _wipeLocalAccountDataUnlocked();
        if (accountId > 0) {
          await setSetting(key: syncOwnerAccountKey, value: '$accountId');
          _awaitingInitialPullForAccountId = accountId;
          _verifiedOwnerAccountId = null;
        }
      } else {
        _verifiedOwnerAccountId = accountId;
        _awaitingInitialPullForAccountId = null;
      }
    });

Future<void> _wipeLocalAccountDataUnlocked() async {
  _syncSessionEpoch++;
  cancelScheduledSync();
  _dirtyEpoch++;
  _verifiedOwnerAccountId = null;
  _awaitingInitialPullForAccountId = null;
  _resetSyncThrottles();
  lastSync.value = null;

  await runApplyingRemote(() async {
    for (final key in syncKeys) {
      try {
        await syncImport(key: key, value: '');
      } catch (_) {}
    }
    for (final key in _syncMetaKeys) {
      try {
        await setSetting(key: 'sync_base_$key', value: '');
        await setSetting(key: 'sync_rev_$key', value: '0');
      } catch (_) {}
    }
    for (final settingKey in _accountScopedSettingsToClear) {
      try {
        await setSetting(key: settingKey, value: '');
      } catch (_) {}
    }
    await TileOrder.instance.resetAccountData();
    await resetWaveCollectionsAccountData();
    await resetSmartWaveAccountState();
    await clearAccountPinnedGradientArt();
  });

  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    try {
      await const MethodChannel('poly/aod').invokeMethod<void>('clearAodState');
    } catch (_) {}
  }
  if (!kIsWeb) {
    try {
      await AppUpdater.instance.purgeStagedUpdatesForLogout();
    } catch (_) {}
  }

  try {
    onResetUiMemoryCaches?.call();
  } catch (_) {}

  await _dirtyWriteChain;
  runApplyingRemoteSync(() {
    favoritesVersion.value++;
    playlistsVersion.value++;
    profileVersion.value++;
    historyVersion.value++;
    syncVersion.value++;
  });
}

/// Wipes all account-scoped local SQLite data, sync baselines, and in-memory caches.
/// Safe to call repeatedly; serialized against `prepareForAccountSignIn` & `syncNow`.
Future<void> wipeLocalAccountData() => _serializedLifecycle(_wipeLocalAccountDataUnlocked);

Future<void> syncNow() async {
  _wireSyncHooksOnly();
  await _lifecycleQueue;
  if (!Api.instance.signedIn) return;
  if (_running) {
    _pendingSync = true;
    return;
  }
  _syncDebounce?.cancel();
  _syncDebounce = null;
  _running = true;
  final startEpoch = _dirtyEpoch;
  final startApiGen = Api.instance.sessionGeneration;
  var changed = false;
  var allSynced = true;
  try {
    var acc = Api.instance.account.value;
    if (acc == null || acc.id <= 0) {
      try {
        await _apiRefreshMe(refresh: true);
      } catch (_) {}
      acc = Api.instance.account.value;
    }
    if (acc == null || acc.id <= 0 || !Api.instance.signedIn) return;
    final accId = acc.id;

    // Enforce strict local-DB ownership before reading/exporting ANY document.
    await _serializedLifecycle(() async {
      if (!Api.instance.signedIn ||
          (Api.instance.account.value?.id ?? 0) != accId ||
          Api.instance.sessionGeneration != startApiGen) {
        return;
      }
      final storedOwner = (await getSetting(key: syncOwnerAccountKey) ?? '').trim();
      final cachedMeta = await loadCachedAccountMeta();
      final mismatch = (storedOwner.isNotEmpty && storedOwner != '$accId') ||
          (storedOwner.isEmpty &&
              cachedMeta != null &&
              cachedMeta.id > 0 &&
              cachedMeta.id != accId);
      if (mismatch) {
        await _wipeLocalAccountDataUnlocked();
        await setSetting(key: syncOwnerAccountKey, value: '$accId');
        _awaitingInitialPullForAccountId = accId;
        _verifiedOwnerAccountId = null;
      } else if (storedOwner.isEmpty) {
        await setSetting(key: syncOwnerAccountKey, value: '$accId');
      }
    });

    final sessionEpoch = _syncSessionEpoch;
    bool isValid() =>
        sessionEpoch == _syncSessionEpoch &&
        Api.instance.sessionGeneration == startApiGen &&
        Api.instance.signedIn &&
        (Api.instance.account.value?.id ?? 0) == accId;

    if (!isValid()) return;
    await cacheLocalAccountMeta(acc);
    await TileOrder.instance.load();
    if (!isValid()) return;
    final prevFollowedBase = await getSetting(key: 'sync_base_followed') ?? '';
    final localFollowedBefore = await syncExport(key: 'followed');
    if (!isValid()) return;

    final syncResp = await _apiSyncGet();
    if (!isValid()) return;
    final docs = syncResp['docs'] is Map ? Map<String, dynamic>.from(syncResp['docs'] as Map) : <String, dynamic>{};
    Map<String, dynamic>? docMap(String k) {
      final raw = docs[k];
      return raw is Map ? Map<String, dynamic>.from(raw) : null;
    }

    var followedDocChanged = false;
    for (final key in syncKeys) {
      if (!isValid()) return;
      final res = await _syncOne(key, docMap(key), isValid);
      if (!isValid()) return;
      changed |= res.changed;
      if (key == 'followed' && res.changed) followedDocChanged = true;
      allSynced &= res.ok;
    }
    if (!isValid()) return;
    final nowFollowCheck = DateTime.now();
    final needFollowReconcile = _followsDirty ||
        followedDocChanged ||
        localFollowedBefore != prevFollowedBase ||
        _lastFollowsReconcileSessionGen != startApiGen ||
        _lastFollowsReconcileAt == null ||
        nowFollowCheck.difference(_lastFollowsReconcileAt!) >= _followsReconcileCooldown;
    if (needFollowReconcile) {
      final followReconciled = await _reconcileFollows(
        prevBaseRaw: prevFollowedBase,
        localBeforeRaw: localFollowedBefore,
        remoteDoc: docMap('followed'),
        isValid: isValid,
      );
      if (!isValid()) return;
      changed |= followReconciled.changed;
      allSynced &= followReconciled.ok;
      if (followReconciled.ok) {
        _lastFollowsReconcileSessionGen = startApiGen;
        _lastFollowsReconcileAt = nowFollowCheck;
        _followsDirty = false;
      }
    }
    final privRes = await _syncSetting(
      'profile_privacy',
      'profile_privacy_v1',
      docMap('profile_privacy'),
      isValid,
    );
    if (!isValid()) return;
    allSynced &= privRes.ok;
    if (privRes.changed) {
      runApplyingRemoteSync(() => profileVersion.value++);
    }
    // Themes stay independent per device locally; publish this device's effective
    // local theme to its own session on the server only when changed (best-effort).
    if (isValid()) {
      final themePayload = currentDeviceThemePayload();
      final themeEncoded = jsonEncode(themePayload);
      if (_lastPushedThemeSessionGen != startApiGen ||
          _lastPushedThemeJson != themeEncoded) {
        _lastPushedThemeSessionGen = startApiGen;
        _lastPushedThemeJson = themeEncoded;
        unawaited(
          _apiPutSessionTheme(themePayload).catchError((_) {
            if (_lastPushedThemeSessionGen == startApiGen &&
                _lastPushedThemeJson == themeEncoded) {
              _lastPushedThemeJson = null;
            }
            return <String, dynamic>{};
          }),
        );
      }
    }
    // The pinned tracks («Витрина») — the site can pin them too.
    final showcaseRes = await _syncSetting(
      'profile_showcase',
      'profile_showcase_v1',
      docMap('profile_showcase'),
      isValid,
    );
    if (!isValid()) return;
    allSynced &= showcaseRes.ok;
    if (showcaseRes.changed) {
      if (appGradient.value.mode == 'pinned') {
        unawaited(loadAppGradient().catchError((_) {}));
      }
      runApplyingRemoteSync(() => profileVersion.value++);
    }
    // Tile order, pins, «Любимое» style, and custom playlist covers.
    final tilesRes = await _syncSetting(
      'tiles_layout',
      tilesLayoutSyncKey,
      docMap('tiles_layout'),
      isValid,
    );
    if (!isValid()) return;
    allSynced &= tilesRes.ok;
    if (tilesRes.changed) {
      await runApplyingRemote(() async {
        if (!isValid()) return;
        await TileOrder.instance.importSyncJson(await getSetting(key: tilesLayoutSyncKey) ?? '');
        playlistsVersion.value++;
        favoritesVersion.value++;
        profileVersion.value++;
      });
    }
    if (!isValid()) return;
    final listenRes = await _syncListeningBundle(
      docMap('settings'),
      isValid,
    );
    if (!isValid()) return;
    allSynced &= listenRes.ok;
    if (listenRes.changed) {
      changed = true;
      runApplyingRemoteSync(() {
        historyVersion.value++;
        profileVersion.value++;
      });
    }
    if (!isValid()) return;
    allSynced &= await _pushDownloads(docs, isValid);
    if (!isValid()) return;

    _verifiedOwnerAccountId = accId;
    final finishedInitialPull = _awaitingInitialPullForAccountId == accId;
    if (finishedInitialPull) {
      _awaitingInitialPullForAccountId = null;
    }

    lastSync.value = DateTime.now();
    await setSetting(key: 'sync_last', value: '${lastSync.value!.millisecondsSinceEpoch}');
    if (finishedInitialPull) {
      runApplyingRemoteSync(() => profileVersion.value++);
    }
    if (allSynced && !_pendingSync && _dirtyEpoch == startEpoch && isValid()) {
      _enqueueDirtyFlag('0');
      await _dirtyWriteChain;
    }
  } finally {
    _running = false;
    if (changed) {
      runApplyingRemoteSync(() => syncVersion.value++);
    }
    if (_pendingSync) {
      _pendingSync = false;
      if (Api.instance.signedIn) {
        scheduleSync(Duration.zero, false);
      }
    }
  }
}

Future<({bool changed, bool ok})> _syncOne(
  String key,
  Map<String, dynamic>? remote,
  bool Function() isValid,
) async {
  if (!isValid()) return (changed: false, ok: false);
  final base = await getSetting(key: 'sync_base_$key');
  final baseRev = int.tryParse(await getSetting(key: 'sync_rev_$key') ?? '') ?? 0;
  var local = await syncExport(key: key);
  if (!isValid()) return (changed: false, ok: false);
  var remoteValue = remote?['value'] as String?;
  var remoteRev = (remote?['rev'] as int?) ?? 0;
  var localChanged = local != (base ?? '');
  var changedHere = false;

  for (var attempt = 0; attempt < 3; attempt++) {
    if (!isValid()) return (changed: changedHere, ok: false);
    String target;
    if (remoteValue == null) {
      target = local; // nothing on the server yet
    } else if (remoteRev == baseRev && !localChanged) {
      return (changed: changedHere, ok: true); // in sync
    } else if (remoteRev != baseRev && !localChanged) {
      target = remoteValue; // only the server moved
    } else if (remoteRev == baseRev) {
      target = local; // only this phone moved
    } else {
      target = await syncMerge(key: key, local: local, remote: remoteValue);
      if (!isValid()) return (changed: changedHere, ok: false);
    }
    var postImportLocal = local;
    if (target != local) {
      if (!isValid()) return (changed: changedHere, ok: false);
      await runApplyingRemote(() => syncImport(key: key, value: target));
      if (!isValid()) return (changed: changedHere, ok: false);
      postImportLocal = await syncExport(key: key);
      changedHere = true;
    }
    if (target == remoteValue) {
      if (!isValid()) return (changed: changedHere, ok: false);
      await _saveBase(key, postImportLocal, remoteRev);
      return (changed: changedHere, ok: true);
    }
    if (remoteValue != null &&
        await syncMerge(key: key, local: remoteValue, remote: remoteValue) ==
            target) {
      if (!isValid()) return (changed: changedHere, ok: false);
      await _saveBase(key, postImportLocal, remoteRev);
      return (changed: changedHere, ok: true);
    }
    if (target.isEmpty && remoteValue == null) {
      return (changed: changedHere, ok: true);
    }
    if (!isValid()) return (changed: changedHere, ok: false);
    try {
      final rev = await _apiSyncPut(key, target, remoteValue == null ? 0 : remoteRev);
      if (!isValid()) return (changed: changedHere, ok: false);
      debugPrint('[sync] push $key rev=$rev');
      await _saveBase(key, postImportLocal, rev);
      return (changed: changedHere, ok: true);
    } on ApiException catch (e) {
      if (e.code != 'conflict') rethrow;
      // Someone wrote first: re-read fresh local state so edits made while PUT
      // was in flight are preserved before re-merging.
      remoteValue = e.body?['value'] as String? ?? '';
      remoteRev = (e.body?['rev'] as int?) ?? 0;
      local = await syncExport(key: key);
      if (!isValid()) return (changed: changedHere, ok: false);
      localChanged = true;
    }
  }
  return (changed: changedHere, ok: false);
}

/// A small setting edited on any device (the web version writes it too): whoever changed it
/// last wins; when both moved since the last sync, this phone's value wins.
Future<({bool changed, bool ok})> _syncSetting(
  String key,
  String setting,
  Map<String, dynamic>? remote,
  bool Function() isValid,
) async {
  if (!isValid()) return (changed: false, ok: false);
  final local = await getSetting(key: setting) ?? '';
  final base = await getSetting(key: 'sync_base_$key') ?? '';
  final baseRev = int.tryParse(await getSetting(key: 'sync_rev_$key') ?? '') ?? 0;
  if (!isValid()) return (changed: false, ok: false);
  final remoteValue = remote?['value'] as String?;
  var remoteRev = (remote?['rev'] as int?) ?? 0;
  final localChanged = local != base;
  if (remoteValue != null && remoteRev != baseRev && !localChanged) {
    if (remoteValue == local) {
      await _saveBase(key, local, remoteRev);
      return (changed: false, ok: true);
    }
    await setSetting(key: setting, value: remoteValue);
    await _saveBase(key, remoteValue, remoteRev);
    return (changed: true, ok: true);
  }
  if ((local.isEmpty && base.isEmpty) ||
      local == remoteValue ||
      (!localChanged && remoteValue != null)) {
    if (remoteValue != null) await _saveBase(key, remoteValue, remoteRev);
    return (changed: false, ok: true);
  }
  for (var attempt = 0; attempt < 2; attempt++) {
    if (!isValid()) return (changed: false, ok: false);
    try {
      final nextRev = await _apiSyncPut(key, local, remoteRev);
      if (!isValid()) return (changed: false, ok: false);
      await _saveBase(key, local, nextRev);
      return (changed: false, ok: true);
    } on ApiException catch (e) {
      if (e.code != 'conflict') rethrow;
      remoteRev = (e.body?['rev'] as int?) ?? 0;
    }
  }
  return (changed: false, ok: false);
}

/// Syncs listening history, 35-day week log, time-of-day buckets, and 2026
/// year stats under the existing server sync key `settings` using lossless merge.
Future<({bool changed, bool ok})> _syncListeningBundle(
  Map<String, dynamic>? remote,
  bool Function() isValid,
) async {
  if (!isValid()) return (changed: false, ok: false);
  const key = 'settings';
  final base = await getSetting(key: 'sync_base_$key') ?? '';
  final baseRev = int.tryParse(await getSetting(key: 'sync_rev_$key') ?? '') ?? 0;
  var local = await exportListeningBundle();
  if (!isValid()) return (changed: false, ok: false);
  var remoteValue = remote?['value'] as String?;
  var remoteRev = (remote?['rev'] as int?) ?? 0;
  var localChanged = local != base;
  var changedHere = false;

  // Fresh/empty account with nothing on server: skip needless PUT.
  if (local.isEmpty && (remoteValue == null || remoteValue.isEmpty)) {
    return (changed: false, ok: true);
  }

  for (var attempt = 0; attempt < 3; attempt++) {
    if (!isValid()) return (changed: changedHere, ok: false);
    String target;
    if (remoteValue == null || remoteValue.isEmpty) {
      target = local;
    } else if (remoteRev == baseRev && !localChanged) {
      return (changed: changedHere, ok: true);
    } else if (remoteRev != baseRev && !localChanged) {
      target = remoteValue;
    } else if (remoteRev == baseRev) {
      target = local;
    } else {
      target = mergeListeningBundles(local, remoteValue);
    }

    if (target != local && target.isNotEmpty) {
      await runApplyingRemote(() => importListeningBundle(target));
      if (!isValid()) return (changed: changedHere, ok: false);
      changedHere = true;
    }
    if (target == (remoteValue ?? '')) {
      await _saveBase(key, target, remoteRev);
      return (changed: changedHere, ok: true);
    }
    try {
      final newRev = await _apiSyncPut(key, target, remoteRev);
      if (!isValid()) return (changed: changedHere, ok: false);
      await _saveBase(key, target, newRev);
      return (changed: changedHere, ok: true);
    } on ApiException catch (e) {
      if (e.code != 'conflict') return (changed: changedHere, ok: false);
      remoteValue = e.body?['value'] as String?;
      remoteRev = (e.body?['rev'] as int?) ?? 0;
      local = await exportListeningBundle();
      if (!isValid()) return (changed: changedHere, ok: false);
      localChanged = true;
    } catch (_) {
      return (changed: changedHere, ok: false);
    }
  }
  return (changed: changedHere, ok: false);
}

/// This phone's downloads go up as its own document (`downloads_<device>`), never
/// pulled back: it only tells the account what is stored on which phone.
Future<bool> _pushDownloads(
  Map<String, dynamic> docs,
  bool Function() isValid,
) async {
  if (!isValid()) return false;
  final curSessionGen = Api.instance.sessionGeneration;
  final curDlVer = downloadsVersion.value;
  if (_lastPushedDownloadsSessionGen == curSessionGen &&
      _lastPushedDownloadsVersion == curDlVer) {
    return true;
  }
  var device = await getSetting(key: 'sync_device_id');
  if (!isValid()) return false;
  if (device == null || device.isEmpty) {
    final r = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    device = r.substring(r.length > 10 ? r.length - 10 : 0);
    await setSetting(key: 'sync_device_id', value: device);
  }
  final key = 'downloads_$device';
  final value = await downloadsExport();
  if (!isValid()) return false;
  final rawRemote = docs[key];
  final remote = rawRemote is Map ? Map<String, dynamic>.from(rawRemote) : null;
  if ((remote == null && value.isEmpty) || remote?['value'] == value) {
    _lastPushedDownloadsSessionGen = curSessionGen;
    _lastPushedDownloadsVersion = curDlVer;
    return true;
  }
  var rev = (remote?['rev'] as int?) ?? 0;
  for (var attempt = 0; attempt < 2; attempt++) {
    if (!isValid()) return false;
    try {
      await _apiSyncPut(key, value, rev);
      _lastPushedDownloadsSessionGen = curSessionGen;
      _lastPushedDownloadsVersion = curDlVer;
      return true;
    } on ApiException catch (e) {
      if (e.code != 'conflict') rethrow;
      rev = (e.body?['rev'] as int?) ?? 0; // it's ours: just overwrite
    }
  }
  return false;
}

Future<void> _saveBase(String key, String value, int rev) async {
  await setSetting(key: 'sync_base_$key', value: value);
  await setSetting(key: 'sync_rev_$key', value: '$rev');
}

/// Clears all local account-scoped data and sync baselines on sign-out so the
/// next account on this device starts completely isolated with zero cross-account merge.
Future<void> forgetSyncState() => wipeLocalAccountData();

String _cleanWireField(String s) =>
    s.replaceAll(RegExp('[\u001f\u001e\r\n]'), ' ').trim();

List<FollowedArtist> _parseFollowedWire(String raw) {
  final out = <FollowedArtist>[];
  for (final line in raw.split('\n')) {
    if (line.trim().isEmpty) continue;
    final parts = line.split('\u001f');
    if (parts.length < 2) continue;
    final name = parts[1].trim();
    if (name.isEmpty) continue;
    final src = parts[0].trim().isEmpty ? 'soundcloud' : parts[0].trim();
    final av = parts.length >= 3 && parts[2].trim().isNotEmpty ? parts[2].trim() : null;
    out.add(FollowedArtist(source: src, name: name, avatar: av));
  }
  return out;
}

String _encodeFollowedWire(Iterable<FollowedArtist> list) {
  final lines = <String>[];
  for (final a in list) {
    final s = _cleanWireField(a.source.isEmpty ? 'soundcloud' : a.source);
    final n = _cleanWireField(a.name);
    final av = _cleanWireField(a.avatar ?? '');
    if (n.isEmpty) continue;
    lines.add('$s\u001f$n\u001f$av');
  }
  return lines.isEmpty ? '' : '${lines.join('\n')}\n';
}

bool _followedListsEqual(List<FollowedArtist> a, List<FollowedArtist> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].source != b[i].source ||
        a[i].name != b[i].name ||
        (a[i].avatar ?? '') != (b[i].avatar ?? '')) {
      return false;
    }
  }
  return true;
}

/// Toggles following an artist locally, on `/api/follows`, and queues cloud sync.
///
/// When [awaitServer] is true (e.g. from the interactive «Любимые артисты» picker),
/// the remote `/api/follows` mutation is awaited; if it fails, the local SQLite
/// change is rolled back and the exception propagates to the caller.
Future<void> toggleArtistFollowWithServer({
  required String source,
  required String name,
  String? avatar,
  required bool follow,
  bool awaitServer = false,
}) async {
  final cleanName = name.trim();
  if (cleanName.isEmpty) return;
  final src = normalizeArtistSource(source);
  final hasRemote = Api.instance.signedIn ||
      (follow
          ? debugFollowArtistOverride != null
          : debugUnfollowArtistOverride != null);
  if (follow) {
    final prevFollowed = await followed().catchError((_) => <FollowedArtist>[]);
    final alreadyLocal = prevFollowed.any(
      (a) => a.source == src && a.name == cleanName,
    );
    await followArtist(source: src, name: cleanName, avatar: avatar);
    if (hasRemote) {
      if (awaitServer) {
        try {
          await _apiFollowArtist(src, cleanName, avatar: avatar);
        } catch (_) {
          if (!alreadyLocal) {
            await unfollowArtist(source: src, name: cleanName)
                .catchError((_) => false);
          }
          rethrow;
        }
      } else {
        unawaited(
          _apiFollowArtist(src, cleanName, avatar: avatar)
              .catchError((_) => <String, dynamic>{}),
        );
      }
    }
  } else {
    final targetNorm = cleanName.toLowerCase();
    final existing = await followed().catchError((_) => <FollowedArtist>[]);
    final removedEntries = <FollowedArtist>[];
    final toRemove = <(String, String)>{(src, cleanName)};
    for (final a in existing) {
      if (a.name.trim().toLowerCase() == targetNorm) {
        toRemove.add((a.source, a.name));
        removedEntries.add(a);
      }
    }
    for (final (s, n) in toRemove) {
      await unfollowArtist(source: s, name: n);
    }
    if (hasRemote) {
      if (awaitServer) {
        try {
          for (final (s, n) in toRemove) {
            await _apiUnfollowArtist(s, n);
          }
        } catch (_) {
          for (final a in removedEntries) {
            await followArtist(
              source: a.source,
              name: a.name,
              avatar: a.avatar,
            ).catchError((_) => true);
          }
          rethrow;
        }
      } else {
        for (final (s, n) in toRemove) {
          unawaited(
            _apiUnfollowArtist(s, n).catchError((_) => <String, dynamic>{}),
          );
        }
      }
    }
  }
  _followsDirty = true;
  profileVersion.value++;
  scheduleSync();
}

/// Pulls the latest `/api/follows` snapshot into local storage on WS `follows_changed`.
Future<bool> applyRemoteFollowsSnapshot([Map<String, dynamic>? event]) async {
  if (!Api.instance.signedIn) return false;
  final startEpoch = _syncSessionEpoch;
  final startGen = Api.instance.sessionGeneration;
  final startAccId = Api.instance.account.value?.id ?? 0;
  bool stillValid() =>
      startEpoch == _syncSessionEpoch &&
      Api.instance.sessionGeneration == startGen &&
      Api.instance.signedIn &&
      (Api.instance.account.value?.id ?? 0) == startAccId;
  try {
    final fr = await _apiFollows();
    if (!stillValid()) return false;
    final srvRaw = fr['artists'];
    if (srvRaw is List) {
      final next = <FollowedArtist>[];
      for (final item in srvRaw) {
        if (item is! Map) continue;
        final name = (item['name'] as String? ?? '').trim();
        if (name.isEmpty) continue;
        final src = (item['source'] as String? ?? '').trim();
        final av = (item['avatar'] as String? ?? '').trim();
        next.add(
          FollowedArtist(
            source: src.isEmpty ? 'soundcloud' : src,
            name: name,
            avatar: av.isEmpty ? null : av,
          ),
        );
      }
      final cur = await followed().catchError((_) => <FollowedArtist>[]);
      if (!stillValid()) return false;
      if (!_followedListsEqual(cur, next)) {
        await runApplyingRemote(
          () => syncImport(key: 'followed', value: _encodeFollowedWire(next)),
        );
        if (!stillValid()) return false;
        _lastFollowsReconcileSessionGen = startGen;
        _lastFollowsReconcileAt = DateTime.now();
        runApplyingRemoteSync(() => syncVersion.value++);
        return true;
      }
      _lastFollowsReconcileSessionGen = startGen;
      _lastFollowsReconcileAt = DateTime.now();
      return false;
    }
  } catch (_) {
    if (!stillValid()) return false;
    if (event != null) {
      final action = event['action'] as String?;
      final name = (event['name'] as String? ?? '').trim();
      final src = (event['source'] as String? ?? 'soundcloud').trim();
      final av = (event['avatar'] as String? ?? '').trim();
      if (name.isNotEmpty) {
        if (action == 'add') {
          await runApplyingRemote(
            () => followArtist(
              source: src.isEmpty ? 'soundcloud' : src,
              name: name,
              avatar: av.isEmpty ? null : av,
            ),
          );
          if (!stillValid()) return false;
          runApplyingRemoteSync(() => syncVersion.value++);
          return true;
        } else if (action == 'remove') {
          final existing = await followed().catchError((_) => <FollowedArtist>[]);
          if (!stillValid()) return false;
          final norm = name.toLowerCase();
          await runApplyingRemote(() async {
            await unfollowArtist(source: src.isEmpty ? 'soundcloud' : src, name: name);
            for (final a in existing) {
              if (a.name.trim().toLowerCase() == norm) {
                await unfollowArtist(source: a.source, name: a.name);
              }
            }
          });
          if (!stillValid()) return false;
          runApplyingRemoteSync(() => syncVersion.value++);
          return true;
        }
      }
    }
  }
  return false;
}

Future<({bool changed, bool ok})> _reconcileFollows({
  required String prevBaseRaw,
  required String localBeforeRaw,
  required Map<String, dynamic>? remoteDoc,
  required bool Function() isValid,
}) async {
  if (!isValid()) return (changed: false, ok: false);
  try {
    final beforeList = _parseFollowedWire(localBeforeRaw);
    final beforeNames = {for (final a in beforeList) a.name.trim().toLowerCase()};
    final afterList = await followed().catchError((_) => <FollowedArtist>[]);
    if (!isValid()) return (changed: false, ok: false);
    final afterNames = {for (final a in afterList) a.name.trim().toLowerCase()};
    final baseList = _parseFollowedWire(prevBaseRaw);

    // Artists removed locally before sync (e.g. offline): propagate DELETE to /api/follows.
    final removedLocally = <FollowedArtist>[
      for (final a in baseList)
        if (!beforeNames.contains(a.name.trim().toLowerCase())) a,
    ];
    final removedKeys = {
      for (final a in removedLocally) a.name.trim().toLowerCase(),
      for (final a in baseList)
        if (!afterNames.contains(a.name.trim().toLowerCase())) a.name.trim().toLowerCase(),
    };
    for (final a in removedLocally) {
      if (!isValid()) return (changed: false, ok: false);
      unawaited(
        _apiUnfollowArtist(a.source, a.name)
            .catchError((_) => <String, dynamic>{}),
      );
    }

    final fr = await _apiFollows();
    if (!isValid()) return (changed: false, ok: false);
    final srvRaw = fr['artists'];
    final srv = srvRaw is List ? srvRaw.whereType<Map>().toList() : const <Map>[];
    final baseNames = {
      for (final a in baseList) a.name.trim().toLowerCase(),
    };
    if (srv.isNotEmpty) {
      final srvKeys = <String>{
        for (final raw in srv)
          if ((raw['name'] as String? ?? '').trim().isNotEmpty)
            (raw['name'] as String).trim().toLowerCase(),
      };
      // Push locally-added follows missing from `/api/follows` (and not deleted remotely).
      var pushedLocalCount = 0;
      for (final a in afterList) {
        if (!isValid()) return (changed: false, ok: false);
        final k = a.name.trim().toLowerCase();
        if (k.isEmpty ||
            srvKeys.contains(k) ||
            removedKeys.contains(k) ||
            baseNames.contains(k)) {
          continue;
        }
        if (pushedLocalCount >= 50) break;
        pushedLocalCount++;
        try {
          await _apiFollowArtist(a.source, a.name, avatar: a.avatar);
          srvKeys.add(k);
        } catch (_) {}
      }

      final merged = List<FollowedArtist>.of(afterList);
      final byName = <String, int>{
        for (var i = 0; i < merged.length; i++) merged[i].name.trim().toLowerCase(): i,
      };
      var localModified = false;
      for (final raw in srv) {
        final name = (raw['name'] as String? ?? '').trim();
        if (name.isEmpty) continue;
        final k = name.toLowerCase();
        if (removedKeys.contains(k)) {
          final srvSrc = (raw['source'] as String? ?? 'soundcloud').trim();
          if (isValid()) {
            unawaited(
              _apiUnfollowArtist(srvSrc.isEmpty ? 'soundcloud' : srvSrc, name)
                  .catchError((_) => <String, dynamic>{}),
            );
          }
          continue;
        }
        final src = (raw['source'] as String? ?? '').trim();
        final normSrc = src.isEmpty ? 'soundcloud' : src;
        final avRaw = (raw['avatar'] as String? ?? '').trim();
        final av = avRaw.isEmpty ? null : avRaw;
        final existingIdx = byName[k];
        if (existingIdx == null) {
          byName[k] = merged.length;
          merged.add(FollowedArtist(source: normSrc, name: name, avatar: av));
          localModified = true;
        } else if ((merged[existingIdx].avatar == null || merged[existingIdx].avatar!.isEmpty) &&
            av != null) {
          merged[existingIdx] = FollowedArtist(
            source: merged[existingIdx].source,
            name: merged[existingIdx].name,
            avatar: av,
          );
          localModified = true;
        }
      }
      if (localModified) {
        if (!isValid()) return (changed: false, ok: false);
        final wire = _encodeFollowedWire(merged);
        await runApplyingRemote(() => syncImport(key: 'followed', value: wire));
        if (!isValid()) return (changed: true, ok: false);
        var curRev = int.tryParse(await getSetting(key: 'sync_rev_followed') ?? '') ??
            (remoteDoc?['rev'] as int?) ??
            0;
        for (var attempt = 0; attempt < 2; attempt++) {
          if (!isValid()) return (changed: true, ok: false);
          try {
            final nextRev = await _apiSyncPut('followed', wire, curRev);
            if (!isValid()) return (changed: true, ok: false);
            await _saveBase('followed', wire, nextRev);
            break;
          } on ApiException catch (e) {
            if (e.code != 'conflict') break;
            curRev = (e.body?['rev'] as int?) ?? 0;
          } catch (_) {
            break;
          }
        }
        return (changed: true, ok: true);
      }
    } else if (afterList.isNotEmpty) {
      var pushedCount = 0;
      for (final a in afterList) {
        if (!isValid()) return (changed: false, ok: false);
        final k = a.name.trim().toLowerCase();
        if (k.isEmpty || removedKeys.contains(k) || baseNames.contains(k)) {
          continue;
        }
        if (pushedCount >= 50) break;
        pushedCount++;
        try {
          await _apiFollowArtist(a.source, a.name, avatar: a.avatar);
        } catch (_) {}
      }
    }
    return (changed: false, ok: true);
  } catch (_) {
    return (changed: false, ok: true);
  }
}

@visibleForTesting
Future<({bool changed, bool ok})> reconcileFollowsForTest({
  String prevBaseRaw = '',
  String localBeforeRaw = '',
  Map<String, dynamic>? remoteDoc,
}) =>
    _reconcileFollows(
      prevBaseRaw: prevBaseRaw,
      localBeforeRaw: localBeforeRaw,
      remoteDoc: remoteDoc,
      isValid: () => true,
    );
