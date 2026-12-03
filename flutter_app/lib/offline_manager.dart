import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'artist_page.dart' show downloadsVersion;
import 'i18n.dart';
import 'player_extras.dart' show favoritesVersion;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';

const MethodChannel _netCh = MethodChannel('poly/install');

class BatchDownloadState {
  const BatchDownloadState({
    required this.targetId,
    required this.label,
    required this.total,
    required this.done,
    required this.failed,
    this.silent = false,
  });

  final String targetId;
  final String label;
  final int total;
  final int done;
  final int failed;
  final bool silent;

  double get progress => total <= 0 ? 0.0 : ((done + failed) / total).clamp(0.0, 1.0);
}

class OfflineManager {
  OfflineManager._();
  static final OfflineManager instance = OfflineManager._();

  static const _autoFavKey = 'auto_offline_favs_wifi';

  final ValueNotifier<BatchDownloadState?> batch = ValueNotifier<BatchDownloadState?>(null);
  final ValueNotifier<bool> autoOfflineFavs = ValueNotifier<bool>(false);

  int _gen = 0;
  Timer? _favDebounce;
  bool _inited = false;
  int _dlCacheVer = -1;
  Set<String>? _dlCacheKeys;
  Future<Set<String>>? _dlCacheInflight;

  /// Returns all disk-verified downloaded `"source:id"` keys using a single
  /// Rust FFI call cached per [downloadsVersion], eliminating O(N) per-track
  /// FFI roundtrips on large libraries.
  Future<Set<String>> getDownloadedKeys({bool forceRefresh = false}) {
    if (kIsWeb) return Future.value(const <String>{});
    final ver = downloadsVersion.value;
    if (!forceRefresh && _dlCacheKeys != null && _dlCacheVer == ver) {
      return Future.value(_dlCacheKeys!);
    }
    if (!forceRefresh && _dlCacheInflight != null && _dlCacheVer == ver) {
      return _dlCacheInflight!;
    }
    _dlCacheVer = ver;
    final op = () async {
      try {
        final raw = await downloadsExport();
        final out = <String>{};
        if (raw.isNotEmpty) {
          for (final line in raw.split('\n')) {
            if (line.isEmpty) continue;
            final f = line.split('\x1f');
            if (f.length >= 2 && f[0].isNotEmpty && f[1].isNotEmpty) {
              out.add('${f[0]}:${f[1]}');
            }
          }
        }
        if (_dlCacheVer == ver) {
          _dlCacheKeys = out;
        }
        return out;
      } catch (_) {
        return const <String>{};
      } finally {
        if (_dlCacheVer == ver) {
          _dlCacheInflight = null;
        }
      }
    }();
    _dlCacheInflight = op;
    return op;
  }

  Future<void> init() async {
    if (_inited) return;
    _inited = true;
    try {
      autoOfflineFavs.value = (await getSetting(key: _autoFavKey)) == '1';
    } catch (_) {}
    favoritesVersion.addListener(_onFavoritesChanged);
    if (!kIsWeb && autoOfflineFavs.value) {
      Future.delayed(const Duration(seconds: 4), () => syncAutoOfflineFavorites());
    }
  }

  void _onFavoritesChanged() {
    if (kIsWeb || !autoOfflineFavs.value) return;
    _favDebounce?.cancel();
    _favDebounce = Timer(const Duration(milliseconds: 1200), () {
      syncAutoOfflineFavorites();
    });
  }

  Future<bool> isUnmeteredWifi() async {
    if (kIsWeb) return false;
    if (defaultTargetPlatform != TargetPlatform.android) {
      return defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS;
    }
    try {
      return await _netCh.invokeMethod<bool>('isUnmeteredWifi') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setAutoOfflineFavs(bool on) async {
    autoOfflineFavs.value = on;
    try {
      await setSetting(key: _autoFavKey, value: on ? '1' : '0');
    } catch (_) {}
    if (on && !kIsWeb) {
      unawaited(syncAutoOfflineFavorites());
    } else if (!on && batch.value?.targetId == '__auto_fav__') {
      cancelBatch();
    }
  }

  void cancelBatch() {
    _gen++;
    batch.value = null;
  }

  /// Stops pending favorite auto-download timers/batches on sign-out or account switch.
  void resetForAccountSwitch() {
    _favDebounce?.cancel();
    _favDebounce = null;
    _dlCacheVer = -1;
    _dlCacheKeys = null;
    _dlCacheInflight = null;
    cancelBatch();
  }

  static Future<List<Track>> filterMissing(List<Track> tracks) async {
    if (kIsWeb || tracks.isEmpty) return const [];
    final downloaded = await OfflineManager.instance.getDownloadedKeys();
    final seen = <String>{};
    final missing = <Track>[];
    for (final t in tracks) {
      if (t.source == 'local') continue;
      final k = '${t.source}:${t.id}';
      if (!seen.add(k)) continue;
      if (!downloaded.contains(k)) missing.add(t);
    }
    return missing;
  }

  Future<bool> areAllDownloaded(List<Track> tracks) async {
    if (kIsWeb || tracks.isEmpty) return false;
    final downloaded = await getDownloadedKeys();
    var hasRemote = false;
    for (final t in tracks) {
      if (t.source == 'local') continue;
      hasRemote = true;
      if (!downloaded.contains('${t.source}:${t.id}')) return false;
    }
    return hasRemote;
  }

  Future<void> downloadBatch(
    BuildContext? context, {
    required String targetId,
    required String label,
    required List<Track> tracks,
    bool silent = false,
  }) async {
    if (kIsWeb) return;
    final messenger = (context != null && context.mounted) ? ScaffoldMessenger.of(context) : null;
    final missing = await filterMissing(tracks);
    if (missing.isEmpty) {
      if (!silent) {
        messenger?.showSnackBar(SnackBar(content: Text(tr('Все треки уже скачаны для офлайна'))));
      }
      return;
    }

    final gen = ++_gen;
    var done = 0;
    var failed = 0;
    final total = missing.length;
    batch.value = BatchDownloadState(
      targetId: targetId,
      label: label,
      total: total,
      done: 0,
      failed: 0,
      silent: silent,
    );
    if (!silent) {
      messenger?.showSnackBar(
        SnackBar(content: Text(tr('Скачиваю «{n}» ({c})…').replaceAll('{n}', label).replaceAll('{c}', '$total'))),
      );
    }

    var cursor = 0;
    Future<void> worker() async {
      while (gen == _gen) {
        final idx = cursor++;
        if (idx >= missing.length) break;
        final t = missing[idx];
        var ok = false;
        try {
          await download(source: t.source, id: t.id);
          await rememberDownload(track: t);
          ok = true;
        } catch (_) {}
        if (gen != _gen) break;
        if (ok) {
          done++;
          downloadsVersion.value++;
        } else {
          failed++;
        }
        batch.value = BatchDownloadState(
          targetId: targetId,
          label: label,
          total: total,
          done: done,
          failed: failed,
          silent: silent,
        );
      }
    }

    const workers = 2;
    await Future.wait([for (var w = 0; w < math.min(workers, missing.length); w++) worker()]);

    if (gen != _gen) return;
    batch.value = null;
    downloadsVersion.value++;
    if (!silent) {
      final msg = failed == 0
          ? tr('«{n}» скачан для офлайна ({d})').replaceAll('{n}', label).replaceAll('{d}', '$done')
          : tr('Скачано {d} из {t}').replaceAll('{d}', '$done').replaceAll('{t}', '$total');
      messenger?.showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  Future<void> removeDownloads(List<Track> tracks) async {
    if (kIsWeb || tracks.isEmpty) return;
    final remote = [
      for (final t in tracks)
        if (t.source != 'local') t,
    ];
    const chunkSize = 10;
    for (var i = 0; i < remote.length; i += chunkSize) {
      final slice = remote.sublist(i, math.min(i + chunkSize, remote.length));
      await Future.wait([
        for (final t in slice)
          () async {
            try {
              await removeDownload(source: t.source, id: t.id);
              await forgetDownload(source: t.source, id: t.id);
            } catch (_) {}
          }(),
      ]);
    }
    downloadsVersion.value++;
  }

  Future<void> syncAutoOfflineFavorites() async {
    if (kIsWeb || !autoOfflineFavs.value) return;
    if (batch.value != null && batch.value!.targetId != '__auto_fav__') return;
    if (!await isUnmeteredWifi()) return;
    try {
      final favs = await favorites();
      if (favs.isEmpty || !autoOfflineFavs.value) return;
      await downloadBatch(
        null,
        targetId: '__auto_fav__',
        label: tr('Любимое'),
        tracks: favs,
        silent: true,
      );
    } catch (_) {}
  }
}
