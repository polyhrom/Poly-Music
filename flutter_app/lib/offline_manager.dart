import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'artist_page.dart' show downloadsVersion, isDownloading;
import 'i18n.dart';
import 'library_page.dart' show playlistsVersion;
import 'music_folder.dart';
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

enum _AutoTrackScope { favorites, playlists }

class OfflineManager {
  OfflineManager._();
  static final OfflineManager instance = OfflineManager._();

  static const String autoFavSettingKey = 'auto_offline_favs_wifi';
  static const String autoPlaylistsSettingKey = 'auto_offline_playlists_v1';
  static const String autoPlaylistIdsSettingKey = 'auto_download_playlist_ids_v1';
  static const String autoWifiOnlySettingKey = 'auto_offline_wifi_only_v1';

  final ValueNotifier<BatchDownloadState?> batch = ValueNotifier<BatchDownloadState?>(null);
  final ValueNotifier<bool> autoOfflineFavs = ValueNotifier<bool>(false);
  final ValueNotifier<bool> autoOfflinePlaylists = ValueNotifier<bool>(false);
  final ValueNotifier<Set<String>> autoOfflinePlaylistIds =
      ValueNotifier<Set<String>>(const <String>{});
  final ValueNotifier<int> autoDownloadRevision = ValueNotifier<int>(0);
  final ValueNotifier<bool> autoOfflineWifiOnly = ValueNotifier<bool>(false);
  final Set<String> _hydratedOrTriedKeys = <String>{};

  int _gen = 0;
  int _autoSingleGen = 0;
  Timer? _startupTimer;
  Timer? _favDebounce;
  Timer? _playlistDebounce;
  bool _inited = false;
  bool _drainingAutoSingles = false;
  bool _pendingAutoFavSync = false;
  bool _pendingAutoPlaylistSync = false;
  final List<({_AutoTrackScope scope, String? playlistId, Track track})> _autoSingleQueue = [];
  final Set<String> _autoSingleInFlight = <String>{};

  /// Currently selected per-playlist auto-download IDs (when global [autoOfflinePlaylists] is OFF).
  Set<String> get autoDownloadPlaylistIds => autoOfflinePlaylistIds.value;

  /// True when either global "All playlists" is ON or at least one specific playlist is selected.
  bool get hasAnyPlaylistAutoDownload =>
      autoOfflinePlaylists.value || autoOfflinePlaylistIds.value.isNotEmpty;

  /// Whether auto-download is active for a specific [playlistId].
  bool isPlaylistAutoDownloadEnabled(String playlistId) {
    if (autoOfflinePlaylists.value) return true;
    final clean = playlistId.trim();
    return clean.isNotEmpty && autoOfflinePlaylistIds.value.contains(clean);
  }

  static Set<String> _parseAutoPlaylistIds(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final out = <String>{};
        for (final item in decoded) {
          if (item is String) {
            final clean = item.trim();
            if (clean.isNotEmpty) out.add(clean);
          }
        }
        return Set<String>.unmodifiable(out);
      }
    } catch (_) {}
    return const <String>{};
  }

  Future<void> _persistAutoPlaylistIds(Set<String> ids) async {
    final sorted = ids.toList()..sort();
    try {
      await setSetting(
        key: autoPlaylistIdsSettingKey,
        value: sorted.isEmpty ? '' : jsonEncode(sorted),
      );
    } catch (_) {}
  }

  void _bumpAutoDownloadRevision() {
    autoDownloadRevision.value++;
  }

  /// Monotonically increasing counter bumped whenever per-track active/queued
  /// download progress or the cached downloaded-key set changes.
  final ValueNotifier<int> trackStatusVersion = ValueNotifier<int>(0);

  /// Combined [Listenable] firing on both [downloadsVersion] and
  /// [trackStatusVersion] so track rows update reactively in O(1).
  late final Listenable trackStatusListenable = Listenable.merge(<Listenable>[
    downloadsVersion,
    trackStatusVersion,
  ]);

  final Map<String, double> _batchDownloadProgress = <String, double>{};
  final Map<String, double> _manualDownloadProgress = <String, double>{};
  int _dlCacheGen = 0;
  int _dlCacheVer = -1;
  Set<String>? _dlCacheKeys;
  int _dlInflightVer = -1;
  Future<Set<String>>? _dlCacheInflight;
  bool _notifyScheduled = false;

  static String trackKey(String source, String id) => '$source:$id';

  static bool _setsEqual(Set<String>? a, Set<String> b) {
    if (a == null) return false;
    if (a.length != b.length) return false;
    return a.containsAll(b);
  }

  void _notifyTrackStatus() {
    SchedulerPhase? phase;
    try {
      phase = SchedulerBinding.instance.schedulerPhase;
    } catch (_) {}
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_notifyScheduled) return;
      _notifyScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _notifyScheduled = false;
        trackStatusVersion.value++;
      });
      return;
    }
    trackStatusVersion.value++;
  }

  void _removeAutoSingleQueueWhere(
    bool Function(({_AutoTrackScope scope, String? playlistId, Track track})) test,
  ) {
    var removedAny = false;
    _autoSingleQueue.removeWhere((e) {
      if (!test(e)) return false;
      _autoSingleInFlight.remove(trackKey(e.track.source, e.track.id));
      removedAny = true;
      return true;
    });
    if (removedAny) _notifyTrackStatus();
  }

  /// Synchronous O(1) check whether [track] is currently downloading or queued.
  bool isDownloadingSync(Track track) {
    if (kIsWeb || track.source == 'local') return false;
    final key = trackKey(track.source, track.id);
    return _manualDownloadProgress.containsKey(key) ||
        _batchDownloadProgress.containsKey(key) ||
        _autoSingleInFlight.contains(key) ||
        isDownloading(track);
  }

  /// Returns active download progress in `[0.0, 1.0]` when [track] is actively
  /// downloading or queued (`0.0` = queued/indeterminate), or `null` when idle.
  double? progressFor(Track track) {
    if (kIsWeb || track.source == 'local') return null;
    final key = trackKey(track.source, track.id);
    final manual = _manualDownloadProgress[key];
    if (manual != null) return manual;
    final batchProg = _batchDownloadProgress[key];
    if (batchProg != null) return batchProg;
    if (_autoSingleInFlight.contains(key) || isDownloading(track)) {
      return 0.0;
    }
    return null;
  }

  /// Synchronous O(1) check whether [track] is present in the cached offline set.
  /// Call [ensureDownloadedKeysLoaded] when rendering a list so the cache stays
  /// hydrated with a single shared FFI call rather than per-row disk I/O.
  bool isDownloadedSync(Track track) {
    if (kIsWeb || track.source == 'local') return false;
    final keys = _dlCacheKeys;
    if (keys == null) return false;
    return keys.contains(trackKey(track.source, track.id));
  }

  /// Updates active per-track download progress (`0.0` = queued/indeterminate,
  /// `(0.0, 1.0]` = determinate) or clears it when [progress] is `null`.
  void setTrackDownloadProgress(String source, String id, double? progress) {
    if (kIsWeb || source == 'local') return;
    final key = trackKey(source, id);
    if (progress == null) {
      if (_manualDownloadProgress.remove(key) != null) {
        _notifyTrackStatus();
      }
      return;
    }
    final clamped = progress.clamp(0.0, 1.0).toDouble();
    final prev = _manualDownloadProgress[key];
    if (prev != null && (prev - clamped).abs() < 0.001) return;
    _manualDownloadProgress[key] = clamped;
    _notifyTrackStatus();
  }

  /// Ensures at most ONE shared [getDownloadedKeys] refresh is in flight when
  /// the cached key set is missing or older than [downloadsVersion].
  void ensureDownloadedKeysLoaded() {
    if (kIsWeb) return;
    final ver = downloadsVersion.value;
    if (_dlCacheKeys != null && _dlCacheVer == ver) return;
    if (_dlCacheInflight != null && _dlInflightVer == ver) return;
    unawaited(getDownloadedKeys());
  }

  /// Optional test hook overriding [isUnmeteredWifi].
  @visibleForTesting
  Future<bool> Function()? unmeteredWifiOverride;

  /// Debounce window for [favoritesVersion] / [playlistsVersion] auto-downloads.
  @visibleForTesting
  Duration autoDebounceDuration = const Duration(milliseconds: 1200);

  /// Initial delay after [init] before running background auto-sync.
  @visibleForTesting
  Duration startupSyncDelay = const Duration(seconds: 4);

  /// Resets all in-memory state and detaches version listeners for isolated unit tests.
  @visibleForTesting
  void resetForTests() {
    if (_inited) {
      favoritesVersion.removeListener(_onFavoritesChanged);
      playlistsVersion.removeListener(_onPlaylistsChanged);
      _inited = false;
    }
    resetForAccountSwitch();
    autoOfflineFavs.value = false;
    autoOfflinePlaylists.value = false;
    autoOfflinePlaylistIds.value = const <String>{};
    autoDownloadRevision.value = 0;
    autoOfflineWifiOnly.value = false;
    unmeteredWifiOverride = null;
    autoDebounceDuration = const Duration(milliseconds: 1200);
    startupSyncDelay = const Duration(seconds: 4);
  }

  /// Returns cached downloaded keys synchronously if valid for [downloadsVersion], else null.
  Set<String>? peekDownloadedKeys() {
    if (kIsWeb) return const <String>{};
    final keys = _dlCacheKeys;
    if (keys != null && _dlCacheVer == downloadsVersion.value) {
      return keys;
    }
    return null;
  }

  /// Updates the cached downloaded key set in-place and advances [downloadsVersion]
  /// without forcing a full `downloadsExport()` disk verification pass.
  void recordDownloadChange(String source, String id, {required bool downloaded}) {
    final key = '$source:$id';
    final curVer = downloadsVersion.value;
    final nextVer = curVer + 1;
    if (_dlCacheKeys != null && _dlCacheVer == curVer) {
      if (downloaded) {
        _dlCacheKeys!.add(key);
      } else {
        _dlCacheKeys!.remove(key);
      }
      _dlCacheVer = nextVer;
    }
    downloadsVersion.value = nextVer;
  }

  /// Returns all disk-verified downloaded `"source:id"` keys using a single
  /// Rust FFI call cached per [downloadsVersion], eliminating O(N) per-track
  /// FFI roundtrips on large libraries.
  Future<Set<String>> getDownloadedKeys({bool forceRefresh = false}) {
    if (kIsWeb) return Future.value(const <String>{});
    final ver = downloadsVersion.value;
    if (!forceRefresh && _dlCacheKeys != null && _dlCacheVer == ver) {
      return Future.value(_dlCacheKeys!);
    }
    if (!forceRefresh && _dlCacheInflight != null && _dlInflightVer == ver) {
      return _dlCacheInflight!;
    }
    final gen = _dlCacheGen;
    _dlInflightVer = ver;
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
        // Also include device-local `.audio` files on disk (survives logout / re-register).
        final diskItems = await scanDiskOfflineTracks();
        for (final item in diskItems) {
          final s = (item['source'] as String?) ?? '';
          final id = (item['id'] as String?) ?? '';
          if (s.isNotEmpty && id.isNotEmpty) out.add('$s:$id');
        }
        if (gen == _dlCacheGen && ver >= _dlCacheVer) {
          final changed = _dlCacheKeys == null
              ? out.isNotEmpty
              : !_setsEqual(_dlCacheKeys, out);
          _dlCacheKeys = out;
          _dlCacheVer = ver;
          if (changed) {
            _notifyTrackStatus();
          }
        }
        return out;
      } catch (_) {
        if (gen == _dlCacheGen && _dlCacheKeys == null && ver >= _dlCacheVer) {
          _dlCacheKeys = <String>{};
          _dlCacheVer = ver;
        }
        return const <String>{};
      } finally {
        if (gen == _dlCacheGen && _dlInflightVer == ver) {
          _dlCacheInflight = null;
          _dlInflightVer = -1;
        }
        if (gen == _dlCacheGen &&
            downloadsVersion.value != _dlCacheVer &&
            _dlCacheInflight == null) {
          unawaited(getDownloadedKeys());
        }
      }
    }();
    _dlCacheInflight = op;
    return op;
  }

  /// Returns all disk-verified downloaded tracks in newest-first order with live local proxy URLs.
  /// Automatically recovers orphaned `.audio` files on disk if `flutter_downloads_v1`
  /// was cleared on logout / re-registration.
  Future<List<Track>> getDownloadedTracks() async {
    if (kIsWeb) return const [];
    try {
      final raw = await downloadsExport();
      final entries = <Map<String, dynamic>>[];
      final seen = <String>{};
      final diskItems = await scanDiskOfflineTracks();
      final diskByKey = <String, Map<String, dynamic>>{
        for (final item in diskItems)
          '${((item['source'] as String?) ?? '').trim()}:${((item['id'] as String?) ?? '').trim()}':
              item,
      };
      Map<String, Track>? libraryLookup;

      if (raw.isNotEmpty) {
        for (final line in raw.split('\n')) {
          if (line.isEmpty) continue;
          final f = line.split('\x1f');
          if (f.length < 6) continue;
          final source = f[0].trim();
          final id = f[1].trim();
          final key = '$source:$id';
          if (source.isEmpty || id.isEmpty || !seen.add(key)) continue;
          var title = f[2].trim();
          var artist = f[3].trim();
          var artwork = f[4].trim();
          var dur = double.tryParse(f[5]) ?? 0.0;
          var repaired = false;
          if (isPlaceholderOfflineTrack(title, artist)) {
            final dm = diskByKey[key];
            final dt = ((dm?['title'] as String?) ?? '').trim();
            final da = ((dm?['artist'] as String?) ?? '').trim();
            if (dt.isNotEmpty && !isPlaceholderOfflineTrack(dt, da)) {
              title = dt;
              artist = da;
              if (artwork.isEmpty) artwork = ((dm?['artwork'] as String?) ?? '').trim();
              repaired = true;
            } else {
              libraryLookup ??= await _buildLibraryTrackLookup();
              final found = libraryLookup[key];
              if (found != null) {
                title = found.title;
                artist = found.artist;
                artwork = found.artwork ?? '';
                if (dur <= 0) dur = found.durationSec;
                repaired = true;
              } else {
                title = tr('Скачанный трек');
                artist = '';
              }
            }
          }
          entries.add({
            'source': source,
            'id': id,
            'title': title,
            'artist': artist,
            'artwork': artwork,
            'durationSec': dur,
            if (repaired) '_recovered': true,
          });
        }
      }

      // Merge any device-local `.audio` files whose `flutter_downloads_v1` record
      // was cleared on logout / account switch.
      for (final item in diskItems) {
        final source = ((item['source'] as String?) ?? '').trim();
        final id = ((item['id'] as String?) ?? '').trim();
        if (source.isEmpty || id.isEmpty || !seen.add('$source:$id')) continue;
        var title = ((item['title'] as String?) ?? '').trim();
        var artist = ((item['artist'] as String?) ?? '').trim();
        var artwork = ((item['artwork'] as String?) ?? '').trim();
        var dur = (item['durationSec'] as num?)?.toDouble() ?? 0.0;

        if (title.isEmpty || isPlaceholderOfflineTrack(title, artist)) {
          libraryLookup ??= await _buildLibraryTrackLookup();
          final found = libraryLookup['$source:$id'];
          if (found != null) {
            title = found.title;
            artist = found.artist;
            artwork = found.artwork ?? '';
            if (dur <= 0) dur = found.durationSec;
          }
        }
        final isStub = title.isEmpty || isPlaceholderOfflineTrack(title, artist);
        if (isStub) {
          title = tr('Скачанный трек');
          artist = '';
        }
        entries.add({
          'source': source,
          'id': id,
          'title': title,
          'artist': artist,
          'artwork': artwork,
          'durationSec': dur,
          '_recovered': !isStub,
        });
      }

      final out = <Track>[];
      for (final e in entries) {
        final source = e['source'] as String;
        final id = e['id'] as String;
        final title = e['title'] as String;
        final artist = e['artist'] as String;
        final artRaw = e['artwork'] as String;
        final artwork = artRaw.isEmpty ? null : artRaw;
        final dur = (e['durationSec'] as num?)?.toDouble() ?? 0.0;
        Track track;
        try {
          final built = await trackFromLink(
            source: source,
            id: id,
            title: title,
            artist: artist,
            artwork: artwork,
          );
          track = (dur > 0 && built.durationSec <= 0)
              ? Track(
                  source: built.source,
                  id: built.id,
                  title: built.title,
                  artist: built.artist,
                  artwork: built.artwork,
                  durationSec: dur,
                  url: built.url,
                )
              : built;
        } catch (_) {
          track = Track(
            source: source,
            id: id,
            title: title,
            artist: artist,
            artwork: artwork,
            durationSec: dur,
            url: '',
          );
        }
        out.add(track);
        if (e['_recovered'] == true) {
          unawaited(rememberDownload(track: track).catchError((_) {}));
        }
      }
      if (out.isNotEmpty) {
        unawaited(saveOfflineIndexEntries(out));
        final needHydrate = [
          for (final t in out)
            if (t.source != 'local' &&
                (isPlaceholderOfflineTrack(t.title, t.artist) ||
                    t.artwork == null ||
                    t.artwork!.isEmpty) &&
                !_hydratedOrTriedKeys.contains('${t.source}:${t.id}'))
              t,
        ];
        if (needHydrate.isNotEmpty) {
          unawaited(_hydrateMissingMetadata(needHydrate));
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Fetches real title, artist, and high-res cover artwork for recovered
  /// offline tracks (whose local metadata was lost before `_index.json` existed)
  /// via SoundCloud/YouTube oEmbed or provider search, then persists them.
  Future<void> _hydrateMissingMetadata(List<Track> candidates) async {
    var updatedAny = false;
    final fixedBatch = <Track>[];
    for (final t in candidates.take(24)) {
      final key = '${t.source}:${t.id}';
      if (!_hydratedOrTriedKeys.add(key)) continue;
      try {
        String title = t.title;
        String artist = t.artist;
        String? artwork = (t.artwork != null && t.artwork!.isNotEmpty) ? t.artwork : null;
        double dur = t.durationSec;

        final isStub = isPlaceholderOfflineTrack(title, artist);

        // 1. Public oEmbed (fast, keyless, works for SoundCloud URLs and YouTube IDs)
        if (t.source == 'soundcloud' && t.id.startsWith('http')) {
          try {
            final uri = Uri.parse(
              'https://soundcloud.com/oembed?format=json&url=${Uri.encodeQueryComponent(t.id)}',
            );
            final resp = await http.get(uri).timeout(const Duration(seconds: 6));
            if (resp.statusCode == 200) {
              final j = jsonDecode(utf8.decode(resp.bodyBytes));
              if (j is Map) {
                final author = ((j['author_name'] as String?) ?? '').trim();
                var rawTitle = ((j['title'] as String?) ?? '').trim();
                if (author.isNotEmpty && rawTitle.toLowerCase().endsWith(' by ${author.toLowerCase()}')) {
                  rawTitle = rawTitle.substring(0, rawTitle.length - (' by $author').length).trim();
                }
                final thumb = ((j['thumbnail_url'] as String?) ?? '').trim();
                if (isStub && rawTitle.isNotEmpty) {
                  title = rawTitle;
                  if (author.isNotEmpty) artist = author;
                } else if (artist.isEmpty && author.isNotEmpty) {
                  artist = author;
                }
                if ((artwork == null || artwork.isEmpty) && thumb.isNotEmpty) {
                  artwork = thumb.replaceAll('-large.', '-t500x500.');
                }
              }
            }
          } catch (_) {}
        } else if (t.source == 'youtube' && t.id.isNotEmpty) {
          try {
            final videoUrl = t.id.startsWith('http')
                ? t.id
                : 'https://www.youtube.com/watch?v=${t.id}';
            final uri = Uri.parse(
              'https://www.youtube.com/oembed?format=json&url=${Uri.encodeQueryComponent(videoUrl)}',
            );
            final resp = await http.get(uri).timeout(const Duration(seconds: 6));
            if (resp.statusCode == 200) {
              final j = jsonDecode(utf8.decode(resp.bodyBytes));
              if (j is Map) {
                final author = ((j['author_name'] as String?) ?? '').trim();
                final rawTitle = ((j['title'] as String?) ?? '').trim();
                final thumb = ((j['thumbnail_url'] as String?) ?? '').trim();
                if (isStub && rawTitle.isNotEmpty) {
                  title = rawTitle;
                  if (author.isNotEmpty) artist = author;
                } else if (artist.isEmpty && author.isNotEmpty) {
                  artist = author;
                }
                if ((artwork == null || artwork.isEmpty) && thumb.isNotEmpty) {
                  artwork = thumb;
                }
              }
            }
          } catch (_) {}
          if ((artwork == null || artwork.isEmpty) && !t.id.contains('/')) {
            artwork = 'https://i.ytimg.com/vi/${t.id}/hqdefault.jpg';
          }
        }

        // 2. Provider search fallback when we know artist/title (e.g. from Music/Poly Music)
        //    but still lack artwork or exact metadata.
        if (!isPlaceholderOfflineTrack(title, artist) &&
            (artwork == null || artwork.isEmpty)) {
          try {
            final q = artist.isNotEmpty ? '$artist $title' : title;
            final results = await searchIn(query: q, source: t.source)
                .timeout(const Duration(seconds: 6));
            Track? best;
            for (final r in results) {
              if (r.id == t.id) {
                best = r;
                break;
              }
            }
            best ??= results.isNotEmpty ? results.first : null;
            if (best != null) {
              if (best.artwork != null && best.artwork!.isNotEmpty) {
                artwork = best.artwork;
              }
              if (dur <= 0 && best.durationSec > 0) dur = best.durationSec;
              if (isStub && best.title.isNotEmpty) {
                title = best.title;
                artist = best.artist;
              }
            }
          } catch (_) {}
        }

        final improved = (!isPlaceholderOfflineTrack(title, artist) &&
                (title != t.title || artist != t.artist)) ||
            (artwork != null && artwork.isNotEmpty && artwork != t.artwork);
        if (!improved) continue;

        final rebuilt = await trackFromLink(
          source: t.source,
          id: t.id,
          title: title,
          artist: artist,
          artwork: artwork,
        ).catchError(
          (_) => Track(
            source: t.source,
            id: t.id,
            title: title,
            artist: artist,
            artwork: artwork,
            durationSec: dur,
            url: t.url,
          ),
        );
        final fixed = (dur > 0 && rebuilt.durationSec <= 0)
            ? Track(
                source: rebuilt.source,
                id: rebuilt.id,
                title: rebuilt.title,
                artist: rebuilt.artist,
                artwork: rebuilt.artwork,
                durationSec: dur,
                url: rebuilt.url,
              )
            : rebuilt;
        fixedBatch.add(fixed);
        await rememberDownload(track: fixed).catchError((_) {});
        unawaited(mirrorTrackToMusicFolder(fixed, skipIfExists: true));
        updatedAny = true;
      } catch (_) {}
    }
    if (fixedBatch.isNotEmpty) {
      await saveOfflineIndexEntries(fixedBatch);
    }
    if (updatedAny) {
      downloadsVersion.value++;
    }
  }

  Future<Map<String, Track>> _buildLibraryTrackLookup() async {
    final map = <String, Track>{};
    try {
      final favs = await favorites();
      for (final t in favs) {
        map['${t.source}:${t.id}'] = t;
      }
    } catch (_) {}
    try {
      final pls = await playlists();
      for (final p in pls) {
        for (final t in p.tracks) {
          map.putIfAbsent('${t.source}:${t.id}', () => t);
        }
      }
    } catch (_) {}
    return map;
  }

  /// Re-downloads [track] cleanly without losing the existing working offline
  /// copy if the network request fails, then updates `Music/Poly Music`.
  Future<bool> redownloadTrack(BuildContext? context, Track track) async {
    if (kIsWeb || track.source == 'local') return false;
    final messenger = (context != null && context.mounted) ? ScaffoldMessenger.of(context) : null;
    messenger?.showSnackBar(
      SnackBar(content: Text(tr('Перекачиваю «{t}»…').replaceAll('{t}', track.title))),
    );
    final hadLocalFile = await isDownloaded(source: track.source, id: track.id);
    final backup = await backupOfflineTrackFile(track.source, track.id);
    if (hadLocalFile && backup == null) {
      messenger?.showSnackBar(
        SnackBar(content: Text(tr('Не удалось перекачать «{t}»').replaceAll('{t}', track.title))),
      );
      return false;
    }
    setTrackDownloadProgress(track.source, track.id, 0.0);
    try {
      await removeDownload(source: track.source, id: track.id);
      await download(source: track.source, id: track.id);
      await discardOfflineTrackBackup(backup);
      await rememberDownload(track: track);
      unawaited(saveOfflineIndexEntry(track));
      unawaited(mirrorTrackToMusicFolder(track));
      _manualDownloadProgress.remove(trackKey(track.source, track.id));
      recordDownloadChange(track.source, track.id, downloaded: true);
      messenger?.showSnackBar(
        SnackBar(content: Text(tr('Трек «{t}» перекачан').replaceAll('{t}', track.title))),
      );
      return true;
    } catch (_) {
      final restored = await restoreOfflineTrackBackup(backup);
      if (restored) {
        try {
          await rememberDownload(track: track);
        } catch (_) {}
      }
      _manualDownloadProgress.remove(trackKey(track.source, track.id));
      downloadsVersion.value++;
      messenger?.showSnackBar(
        SnackBar(content: Text(tr('Не удалось перекачать «{t}»').replaceAll('{t}', track.title))),
      );
      return false;
    } finally {
      setTrackDownloadProgress(track.source, track.id, null);
    }
  }

  /// Re-downloads all currently downloaded tracks fresh with live progress.
  Future<void> redownloadAll(BuildContext? context) async {
    if (kIsWeb) return;
    final messenger = (context != null && context.mounted) ? ScaffoldMessenger.of(context) : null;
    final existing = await getDownloadedTracks();
    final remote = [for (final t in existing) if (t.source != 'local') t];
    if (remote.isEmpty) {
      messenger?.showSnackBar(SnackBar(content: Text(tr('Нет скачанных треков'))));
      return;
    }
    final gen = ++_gen;
    var done = 0;
    var failed = 0;
    final total = remote.length;
    _batchDownloadProgress
      ..clear()
      ..addEntries([
        for (final t in remote) MapEntry(trackKey(t.source, t.id), 0.0),
      ]);
    _notifyTrackStatus();
    batch.value = BatchDownloadState(
      targetId: '__redownload_all__',
      label: tr('Скачанное'),
      total: total,
      done: 0,
      failed: 0,
    );
    messenger?.showSnackBar(
      SnackBar(content: Text(tr('Перекачиваю треки ({c})…').replaceAll('{c}', '$total'))),
    );
    var cursor = 0;
    Future<void> worker() async {
      while (gen == _gen) {
        final idx = cursor++;
        if (idx >= remote.length) break;
        final t = remote[idx];
        final key = trackKey(t.source, t.id);
        var ok = false;
        final hadLocalFile = await isDownloaded(source: t.source, id: t.id);
        final backup = await backupOfflineTrackFile(t.source, t.id);
        if (hadLocalFile && backup == null) {
          if (gen != _gen) break;
          _batchDownloadProgress.remove(key);
          failed++;
          _notifyTrackStatus();
          batch.value = BatchDownloadState(
            targetId: '__redownload_all__',
            label: tr('Скачанное'),
            total: total,
            done: done,
            failed: failed,
          );
          continue;
        }
        try {
          await removeDownload(source: t.source, id: t.id);
          await download(source: t.source, id: t.id);
          await discardOfflineTrackBackup(backup);
          await rememberDownload(track: t);
          await saveOfflineIndexEntry(t);
          await mirrorTrackToMusicFolder(t);
          ok = true;
        } catch (_) {
          final restored = await restoreOfflineTrackBackup(backup);
          if (restored) {
            try {
              await rememberDownload(track: t);
            } catch (_) {}
          }
        }
        if (gen != _gen) break;
        _batchDownloadProgress.remove(key);
        if (ok) {
          done++;
          recordDownloadChange(t.source, t.id, downloaded: true);
        } else {
          failed++;
          _notifyTrackStatus();
        }
        batch.value = BatchDownloadState(
          targetId: '__redownload_all__',
          label: tr('Скачанное'),
          total: total,
          done: done,
          failed: failed,
        );
      }
    }

    const workers = 2;
    await Future.wait([for (var w = 0; w < math.min(workers, remote.length); w++) worker()]);
    if (gen != _gen) return;
    _batchDownloadProgress.clear();
    batch.value = null;
    downloadsVersion.value++;
    final msg = failed == 0
        ? tr('Перекачано треков: {d}').replaceAll('{d}', '$done')
        : tr('Перекачано {d} из {t}').replaceAll('{d}', '$done').replaceAll('{t}', '$total');
    messenger?.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> init() async {
    if (_inited) return;
    _inited = true;
    unawaited(cleanupStaleOfflineBackups());
    try {
      autoOfflineFavs.value = (await getSetting(key: autoFavSettingKey)) == '1';
    } catch (_) {}
    try {
      autoOfflinePlaylists.value =
          (await getSetting(key: autoPlaylistsSettingKey)) == '1';
    } catch (_) {}
    try {
      autoOfflinePlaylistIds.value = _parseAutoPlaylistIds(
        await getSetting(key: autoPlaylistIdsSettingKey),
      );
    } catch (_) {}
    try {
      autoOfflineWifiOnly.value =
          (await getSetting(key: autoWifiOnlySettingKey)) == '1';
    } catch (_) {}
    favoritesVersion.addListener(_onFavoritesChanged);
    playlistsVersion.addListener(_onPlaylistsChanged);
    if (!kIsWeb && (autoOfflineFavs.value || hasAnyPlaylistAutoDownload)) {
      _startupTimer?.cancel();
      _startupTimer = Timer(startupSyncDelay, () {
        if (autoOfflineFavs.value) {
          unawaited(syncAutoOfflineFavorites());
        }
        if (hasAnyPlaylistAutoDownload) {
          unawaited(syncAutoOfflinePlaylists());
        }
      });
    }
  }

  void _onFavoritesChanged() {
    if (kIsWeb || !autoOfflineFavs.value) return;
    _favDebounce?.cancel();
    _favDebounce = Timer(autoDebounceDuration, () {
      unawaited(syncAutoOfflineFavorites());
    });
  }

  void _onPlaylistsChanged() {
    if (kIsWeb || !hasAnyPlaylistAutoDownload) return;
    _playlistDebounce?.cancel();
    _playlistDebounce = Timer(autoDebounceDuration, () {
      unawaited(syncAutoOfflinePlaylists());
    });
  }

  Future<bool> isUnmeteredWifi() async {
    if (kIsWeb) return false;
    final override = unmeteredWifiOverride;
    if (override != null) return override();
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

  /// Returns whether background auto-downloads are allowed under the current
  /// network policy ([autoOfflineWifiOnly]).
  Future<bool> canAutoDownloadNow() async {
    if (kIsWeb) return false;
    if (!autoOfflineWifiOnly.value) return true;
    return isUnmeteredWifi();
  }

  void _cancelPendingPlaylistAutoDownloads() {
    _playlistDebounce?.cancel();
    _playlistDebounce = null;
    _pendingAutoPlaylistSync = false;
    _removeAutoSingleQueueWhere((e) => e.scope == _AutoTrackScope.playlists);
    if (batch.value?.targetId == '__auto_playlists__') {
      cancelBatch();
    }
  }

  Future<void> setAutoOfflineFavs(bool on) async {
    autoOfflineFavs.value = on;
    _bumpAutoDownloadRevision();
    try {
      await setSetting(key: autoFavSettingKey, value: on ? '1' : '0');
    } catch (_) {}
    if (on && !kIsWeb) {
      unawaited(syncAutoOfflineFavorites());
    } else if (!on) {
      _favDebounce?.cancel();
      _favDebounce = null;
      _pendingAutoFavSync = false;
      _removeAutoSingleQueueWhere((e) => e.scope == _AutoTrackScope.favorites);
      if (batch.value?.targetId == '__auto_fav__') {
        cancelBatch();
      }
    }
  }

  /// Toggles global "All playlists" auto-download.
  /// Turning OFF also clears any per-playlist selection so the master switch
  /// cleanly disables all playlist auto-downloading.
  Future<void> setAutoOfflinePlaylists(bool on) async {
    autoOfflinePlaylists.value = on;
    if (!on && autoOfflinePlaylistIds.value.isNotEmpty) {
      autoOfflinePlaylistIds.value = const <String>{};
      await _persistAutoPlaylistIds(const <String>{});
    }
    _bumpAutoDownloadRevision();
    try {
      await setSetting(key: autoPlaylistsSettingKey, value: on ? '1' : '0');
    } catch (_) {}
    if (on && !kIsWeb) {
      unawaited(syncAutoOfflinePlaylists());
    } else if (!on) {
      _cancelPendingPlaylistAutoDownloads();
    }
  }

  /// Enables or disables auto-download for a single [playlistId].
  /// When disabling while global [autoOfflinePlaylists] is ON, smoothly converts
  /// global mode into explicit per-playlist selection for all other playlists
  /// in [allPlaylistIds] (or current library playlists if omitted).
  Future<void> setPlaylistAutoDownload(
    String playlistId,
    bool enabled, {
    Iterable<String>? allPlaylistIds,
  }) async {
    final cleanId = playlistId.trim();
    if (cleanId.isEmpty) return;

    if (enabled) {
      if (autoOfflinePlaylists.value) return;
      if (autoOfflinePlaylistIds.value.contains(cleanId)) return;
      final next = Set<String>.of(autoOfflinePlaylistIds.value)..add(cleanId);
      autoOfflinePlaylistIds.value = Set<String>.unmodifiable(next);
      _bumpAutoDownloadRevision();
      await _persistAutoPlaylistIds(next);
      if (!kIsWeb) {
        unawaited(syncAutoOfflinePlaylists());
      }
      return;
    }

    if (autoOfflinePlaylists.value) {
      Iterable<String> resolved = allPlaylistIds ?? const <String>[];
      if (allPlaylistIds == null) {
        try {
          final pls = await playlists();
          resolved = pls.map((p) => p.id);
        } catch (_) {
          resolved = const <String>[];
        }
      }
      final remaining = <String>{
        for (final id in resolved)
          if (id.trim().isNotEmpty && id.trim() != cleanId) id.trim(),
      };
      autoOfflinePlaylists.value = false;
      autoOfflinePlaylistIds.value = Set<String>.unmodifiable(remaining);
      _bumpAutoDownloadRevision();
      try {
        await setSetting(key: autoPlaylistsSettingKey, value: '0');
      } catch (_) {}
      await _persistAutoPlaylistIds(remaining);
      _removeAutoSingleQueueWhere(
        (e) => e.scope == _AutoTrackScope.playlists && e.playlistId == cleanId,
      );
      if (!hasAnyPlaylistAutoDownload) {
        _cancelPendingPlaylistAutoDownloads();
      }
      return;
    }

    if (!autoOfflinePlaylistIds.value.contains(cleanId)) return;
    final next = Set<String>.of(autoOfflinePlaylistIds.value)..remove(cleanId);
    autoOfflinePlaylistIds.value = Set<String>.unmodifiable(next);
    _bumpAutoDownloadRevision();
    await _persistAutoPlaylistIds(next);
    _removeAutoSingleQueueWhere(
      (e) => e.scope == _AutoTrackScope.playlists && e.playlistId == cleanId,
    );
    if (!hasAnyPlaylistAutoDownload) {
      _cancelPendingPlaylistAutoDownloads();
    }
  }

  /// Replaces the specific per-playlist selection (turning global mode OFF).
  Future<void> setAutoDownloadPlaylistIds(Set<String> ids) async {
    final clean = <String>{
      for (final id in ids)
        if (id.trim().isNotEmpty) id.trim(),
    };
    autoOfflinePlaylists.value = false;
    autoOfflinePlaylistIds.value = Set<String>.unmodifiable(clean);
    _bumpAutoDownloadRevision();
    try {
      await setSetting(key: autoPlaylistsSettingKey, value: '0');
    } catch (_) {}
    await _persistAutoPlaylistIds(clean);
    if (clean.isNotEmpty && !kIsWeb) {
      unawaited(syncAutoOfflinePlaylists());
    } else if (clean.isEmpty) {
      _cancelPendingPlaylistAutoDownloads();
    }
  }

  /// Prunes a deleted playlist ID from per-playlist auto-download selection.
  Future<void> removePlaylistAutoDownloadId(String playlistId) async {
    final cleanId = playlistId.trim();
    if (cleanId.isEmpty || !autoOfflinePlaylistIds.value.contains(cleanId)) {
      return;
    }
    final next = Set<String>.of(autoOfflinePlaylistIds.value)..remove(cleanId);
    autoOfflinePlaylistIds.value = Set<String>.unmodifiable(next);
    _bumpAutoDownloadRevision();
    await _persistAutoPlaylistIds(next);
    _removeAutoSingleQueueWhere(
      (e) => e.scope == _AutoTrackScope.playlists && e.playlistId == cleanId,
    );
    if (!hasAnyPlaylistAutoDownload) {
      _cancelPendingPlaylistAutoDownloads();
    }
  }

  Future<void> setAutoOfflineWifiOnly(bool on) async {
    autoOfflineWifiOnly.value = on;
    _bumpAutoDownloadRevision();
    try {
      await setSetting(key: autoWifiOnlySettingKey, value: on ? '1' : '0');
    } catch (_) {}
    if (kIsWeb) return;
    if (!on) {
      if (autoOfflineFavs.value) unawaited(syncAutoOfflineFavorites());
      if (hasAnyPlaylistAutoDownload) unawaited(syncAutoOfflinePlaylists());
    } else {
      final allowed = await isUnmeteredWifi();
      if (!allowed) {
        _autoSingleGen++;
        _autoSingleQueue.clear();
        final hadInFlight = _autoSingleInFlight.isNotEmpty;
        _autoSingleInFlight.clear();
        if (hadInFlight) _notifyTrackStatus();
        _pendingAutoFavSync = false;
        _pendingAutoPlaylistSync = false;
        final curTarget = batch.value?.targetId;
        if (curTarget == '__auto_fav__' || curTarget == '__auto_playlists__') {
          cancelBatch();
        }
      }
    }
  }

  /// Fast direct hook when a single track is added to «Любимое».
  /// Queues only [track] silently without rescanning the entire library.
  Future<void> onTrackAddedToFavorites(Track track) => _enqueueAutoTracks(
        [track],
        scope: _AutoTrackScope.favorites,
      );

  /// Fast direct hook when a single track is added to a user playlist.
  /// When [playlistId] is provided, checks [isPlaylistAutoDownloadEnabled];
  /// when omitted, falls back to global [autoOfflinePlaylists].
  Future<void> onTrackAddedToPlaylist(
    Track track, {
    String? playlistId,
    String? playlistName,
  }) =>
      _enqueueAutoTracks(
        [track],
        scope: _AutoTrackScope.playlists,
        playlistId: playlistId,
      );

  /// Alias matching per-playlist auto-download trigger naming.
  Future<void> maybeAutoDownloadPlaylistTrack(
    Track track, {
    String? playlistId,
    String? playlistName,
  }) =>
      onTrackAddedToPlaylist(
        track,
        playlistId: playlistId,
        playlistName: playlistName,
      );

  /// Fast direct hook when one or more tracks are added to a user playlist.
  Future<void> onTracksAddedToPlaylist(
    List<Track> tracks, {
    String? playlistId,
    String? playlistName,
  }) =>
      _enqueueAutoTracks(
        tracks,
        scope: _AutoTrackScope.playlists,
        playlistId: playlistId,
      );

  bool _isScopeEnabled(_AutoTrackScope scope, {String? playlistId}) => switch (scope) {
        _AutoTrackScope.favorites => autoOfflineFavs.value,
        _AutoTrackScope.playlists =>
          (playlistId != null && playlistId.trim().isNotEmpty)
              ? isPlaylistAutoDownloadEnabled(playlistId)
              : autoOfflinePlaylists.value,
      };

  Future<void> _enqueueAutoTracks(
    List<Track> tracks, {
    required _AutoTrackScope scope,
    String? playlistId,
  }) async {
    final cleanPlId = playlistId?.trim();
    if (kIsWeb ||
        tracks.isEmpty ||
        !_isScopeEnabled(scope, playlistId: cleanPlId)) {
      return;
    }
    final sessionGen = _autoSingleGen;
    if (!await canAutoDownloadNow()) return;
    if (sessionGen != _autoSingleGen ||
        !_isScopeEnabled(scope, playlistId: cleanPlId)) {
      return;
    }
    final downloaded = await getDownloadedKeys();
    if (sessionGen != _autoSingleGen ||
        !_isScopeEnabled(scope, playlistId: cleanPlId)) {
      return;
    }
    var addedAny = false;
    for (final t in tracks) {
      if (t.source == 'local') continue;
      final key = '${t.source}:${t.id}';
      if (downloaded.contains(key)) continue;
      if (!_autoSingleInFlight.add(key)) continue;
      _autoSingleQueue.add((scope: scope, playlistId: cleanPlId, track: t));
      addedAny = true;
    }
    if (addedAny) {
      _notifyTrackStatus();
      await _drainAutoSingleQueue();
    }
  }

  Future<void> _drainAutoSingleQueue() async {
    if (_drainingAutoSingles) return;
    _drainingAutoSingles = true;
    final gen = _autoSingleGen;
    try {
      while (_autoSingleQueue.isNotEmpty && gen == _autoSingleGen) {
        final item = _autoSingleQueue.removeAt(0);
        final t = item.track;
        final key = '${t.source}:${t.id}';
        try {
          if (kIsWeb ||
              !_isScopeEnabled(item.scope, playlistId: item.playlistId)) {
            continue;
          }
          if (!await canAutoDownloadNow()) continue;
          if (gen != _autoSingleGen ||
              !_isScopeEnabled(item.scope, playlistId: item.playlistId)) {
            continue;
          }
          final downloaded = await getDownloadedKeys();
          if (downloaded.contains(key)) continue;
          await download(source: t.source, id: t.id);
          if (gen != _autoSingleGen) continue;
          await rememberDownload(track: t);
          unawaited(saveOfflineIndexEntry(t));
          unawaited(mirrorTrackToMusicFolder(t));
          _autoSingleInFlight.remove(key);
          recordDownloadChange(t.source, t.id, downloaded: true);
        } catch (_) {
        } finally {
          if (_autoSingleInFlight.remove(key)) {
            _notifyTrackStatus();
          }
        }
      }
    } finally {
      _drainingAutoSingles = false;
    }
  }

  void cancelBatch() {
    _gen++;
    batch.value = null;
    if (_batchDownloadProgress.isNotEmpty) {
      _batchDownloadProgress.clear();
      _notifyTrackStatus();
    }
  }

  /// Stops pending auto-download timers/batches on sign-out or account switch.
  void resetForAccountSwitch() {
    _startupTimer?.cancel();
    _startupTimer = null;
    _favDebounce?.cancel();
    _favDebounce = null;
    _playlistDebounce?.cancel();
    _playlistDebounce = null;
    _autoSingleGen++;
    _autoSingleQueue.clear();
    final hadStatus = _autoSingleInFlight.isNotEmpty ||
        _manualDownloadProgress.isNotEmpty ||
        _batchDownloadProgress.isNotEmpty ||
        _dlCacheKeys != null ||
        _dlCacheInflight != null;
    _autoSingleInFlight.clear();
    _manualDownloadProgress.clear();
    _batchDownloadProgress.clear();
    _pendingAutoFavSync = false;
    _pendingAutoPlaylistSync = false;
    _dlCacheGen++;
    _dlCacheVer = -1;
    _dlCacheKeys = null;
    _dlInflightVer = -1;
    _dlCacheInflight = null;
    autoOfflinePlaylistIds.value = const <String>{};
    cancelBatch();
    if (hadStatus) {
      _notifyTrackStatus();
    }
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
    final preGen = _gen;
    final missing = await filterMissing(tracks);
    if (preGen != _gen) return;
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
    _batchDownloadProgress
      ..clear()
      ..addEntries([
        for (final t in missing) MapEntry(trackKey(t.source, t.id), 0.0),
      ]);
    _notifyTrackStatus();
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
        final key = trackKey(t.source, t.id);
        var ok = false;
        try {
          await download(source: t.source, id: t.id);
          await rememberDownload(track: t);
          unawaited(saveOfflineIndexEntry(t));
          unawaited(mirrorTrackToMusicFolder(t));
          ok = true;
        } catch (_) {}
        if (gen != _gen) break;
        _batchDownloadProgress.remove(key);
        if (ok) {
          done++;
          recordDownloadChange(t.source, t.id, downloaded: true);
        } else {
          failed++;
          _notifyTrackStatus();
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
    _batchDownloadProgress.clear();
    batch.value = null;
    if (_dlCacheKeys != null && _dlCacheVer == downloadsVersion.value) {
      _dlCacheVer = downloadsVersion.value + 1;
    }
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
    final removedKeys = <String>[];
    const chunkSize = 10;
    for (var i = 0; i < remote.length; i += chunkSize) {
      final slice = remote.sublist(i, math.min(i + chunkSize, remote.length));
      await Future.wait([
        for (final t in slice)
          () async {
            try {
              await removeDownload(source: t.source, id: t.id);
              await forgetDownload(source: t.source, id: t.id);
              unawaited(removeOfflineIndexEntry(t.source, t.id));
              unawaited(removeTrackFromMusicFolder(t));
              removedKeys.add('${t.source}:${t.id}');
            } catch (_) {}
          }(),
      ]);
    }
    final curVer = downloadsVersion.value;
    final nextVer = curVer + 1;
    if (_dlCacheKeys != null && _dlCacheVer == curVer) {
      _dlCacheKeys!.removeAll(removedKeys);
      _dlCacheVer = nextVer;
    }
    downloadsVersion.value = nextVer;
  }

  Future<void> syncAutoOfflineFavorites() async {
    if (kIsWeb || !autoOfflineFavs.value) return;
    final sessionGen = _autoSingleGen;
    final active = batch.value;
    if (active != null) {
      if (active.silent && active.targetId != '__auto_fav__') {
        _pendingAutoFavSync = true;
      }
      return;
    }
    if (!await canAutoDownloadNow()) return;
    if (sessionGen != _autoSingleGen || !autoOfflineFavs.value) return;
    try {
      final favs = await favorites();
      if (sessionGen != _autoSingleGen || favs.isEmpty || !autoOfflineFavs.value) return;
      final candidates = [
        for (final t in favs)
          if (t.source != 'local' &&
              !_autoSingleInFlight.contains('${t.source}:${t.id}'))
            t,
      ];
      if (candidates.isEmpty) return;
      await downloadBatch(
        null,
        targetId: '__auto_fav__',
        label: tr('Любимое'),
        tracks: candidates,
        silent: true,
      );
      if (sessionGen == _autoSingleGen &&
          _pendingAutoPlaylistSync &&
          hasAnyPlaylistAutoDownload) {
        _pendingAutoPlaylistSync = false;
        unawaited(syncAutoOfflinePlaylists());
      }
    } catch (_) {}
  }

  Future<void> syncAutoOfflinePlaylists() async {
    if (kIsWeb || !hasAnyPlaylistAutoDownload) return;
    final sessionGen = _autoSingleGen;
    final active = batch.value;
    if (active != null) {
      if (active.silent && active.targetId != '__auto_playlists__') {
        _pendingAutoPlaylistSync = true;
      }
      return;
    }
    if (!await canAutoDownloadNow()) return;
    if (sessionGen != _autoSingleGen || !hasAnyPlaylistAutoDownload) return;
    try {
      final pls = await playlists();
      if (sessionGen != _autoSingleGen ||
          pls.isEmpty ||
          !hasAnyPlaylistAutoDownload) {
        return;
      }
      final seen = <String>{};
      final candidates = <Track>[];
      for (final p in pls) {
        if (!isPlaylistAutoDownloadEnabled(p.id)) continue;
        for (final t in p.tracks) {
          if (t.source == 'local') continue;
          final k = '${t.source}:${t.id}';
          if (_autoSingleInFlight.contains(k) || !seen.add(k)) continue;
          candidates.add(t);
        }
      }
      if (candidates.isEmpty) return;
      await downloadBatch(
        null,
        targetId: '__auto_playlists__',
        label: tr('Плейлисты'),
        tracks: candidates,
        silent: true,
      );
      if (sessionGen == _autoSingleGen &&
          _pendingAutoFavSync &&
          autoOfflineFavs.value) {
        _pendingAutoFavSync = false;
        unawaited(syncAutoOfflineFavorites());
      }
    } catch (_) {}
  }
}

/// Compact inline Flow monochrome download status badge for playlist & Favorites
/// track rows across Mobile and Desktop. Listens reactively to
/// [OfflineManager.trackStatusListenable] using O(1) synchronous lookups.
class TrackDownloadBadge extends StatelessWidget {
  const TrackDownloadBadge({
    super.key,
    required this.track,
    required this.color,
    required this.progressColor,
    this.size = 13.5,
    this.progressSize = 13.0,
    this.rightGap = 5.0,
  });

  final Track track;
  final Color color;
  final Color progressColor;
  final double size;
  final double progressSize;
  final double rightGap;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || track.source == 'local') {
      return const SizedBox.shrink();
    }
    final mgr = OfflineManager.instance;
    return ListenableBuilder(
      listenable: mgr.trackStatusListenable,
      builder: (context, _) {
        mgr.ensureDownloadedKeysLoaded();
        final key = OfflineManager.trackKey(track.source, track.id);
        final progress = mgr.progressFor(track);
        if (progress != null) {
          return Padding(
            padding: EdgeInsets.only(right: rightGap),
            child: Tooltip(
              message: tr('Скачиваю…'),
              child: SizedBox.square(
                key: ValueKey<String>('track_downloading_badge_$key'),
                dimension: progressSize,
                child: CircularProgressIndicator(
                  value: progress > 0 ? progress : null,
                  strokeWidth: 1.6,
                  strokeCap: StrokeCap.round,
                  color: progressColor,
                  backgroundColor: progressColor.withValues(alpha: 0.22),
                ),
              ),
            ),
          );
        }
        if (mgr.isDownloadedSync(track)) {
          return Padding(
            padding: EdgeInsets.only(right: rightGap),
            child: Tooltip(
              message: tr('Скачано'),
              child: Icon(
                Icons.download_for_offline_rounded,
                key: ValueKey<String>('track_offline_badge_$key'),
                size: size,
                color: color,
              ),
            ),
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}
