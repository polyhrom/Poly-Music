// Desktop Home view: greeting, borderless «Моя волна» silk-wave stage,
// Quick Access, editorial Personal Mixes, Artists for You, Shared Wave (Blend),
// Favorites, Trending, and For You shelves.
import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';

import '../anim_settings.dart' show animQuality;
import '../api.dart';
import '../art.dart';
import '../artist_page.dart';
import '../blend.dart' show startBlend;
import '../history.dart' show historyVersion;
import '../i18n.dart';
import '../library_page.dart'
    show addToPlaylistSheet, favTileCoverWidget, playlistsVersion;
import '../main.dart' show audio, friendlyError, greeting;
import '../player_extras.dart' show favoritesVersion;
import '../profile_model.dart' show ProfileUser;
import '../settings_page.dart' show tick;
import '../silk_wave.dart'
    show
        DesktopWaveBridge,
        DesktopWaveBridgeMetrics,
        PolySilkWave,
        calmHomeWavePalette;
import '../smart_wave.dart';
import '../social.dart' show loadFriends;
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../sync.dart' show syncVersion;
import '../tile_order.dart' show TileOrder;
import '../wave_collection_page.dart' show WaveCollectionArtwork;
import '../wave_collections.dart'
    show
        WaveArtistPick,
        WaveCollection,
        WaveHubData,
        buildPersonalMixes,
        buildRecommendedArtists,
        fetchWaveHub,
        loadQuickAccessPlaylists,
        openWaveCollection,
        playArtistWave,
        playWaveCollection,
        safeLookupArtistAvatar,
        schedulePrewarmPersonalMixes,
        waveMixesCacheVersion;
import '../wave_sheet.dart';
import 'desktop_dialogs.dart' show showDesktopWaveDialog;
import 'desktop_motion.dart'
    show DesktopCascadeItem, DesktopSmoothScrollWrapper, DesktopTapScale;
import 'desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavTab, DesktopTokens;

bool _isWidgetTest() {
  try {
    return WidgetsBinding.instance.runtimeType.toString().contains('Test');
  } catch (_) {
    return false;
  }
}

bool _canLoadArtUrl(String? url) {
  if (url == null || url.isEmpty || _isWidgetTest()) return false;
  return url.startsWith('https://') ||
      url.startsWith('http://') ||
      url.startsWith('file://') ||
      url.startsWith('/avatars/');
}

/// Clears static home screen caches on sign-out or account switch.
void resetDesktopHomeMemoryCache() {
  _DesktopHomeViewState._cachedWave = const [];
  _DesktopHomeViewState._cachedFavorites = const [];
  _DesktopHomeViewState._cachedQuickPlaylists = const [];
  _DesktopHomeViewState._cachedPersonalMixes = const [];
  _DesktopHomeViewState._cachedHub = null;
  _DesktopHomeViewState._cachedArtists = const [];
  _DesktopHomeViewState._cachedBlendFriends = const [];
  _DesktopHomeViewState._cachedTrending = const [];
}

class DesktopHomeView extends StatefulWidget {
  const DesktopHomeView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopHomeView> createState() => _DesktopHomeViewState();
}

class _DesktopHomeViewState extends State<DesktopHomeView> {
  static List<Track> _cachedWave = const [];
  static List<Track> _cachedFavorites = const [];
  static List<PlaylistInfo> _cachedQuickPlaylists = const [];
  static List<WaveCollection> _cachedPersonalMixes = const [];
  static WaveHubData? _cachedHub;
  static List<WaveArtistPick> _cachedArtists = const [];
  static List<ProfileUser> _cachedBlendFriends = const [];
  static List<Track> _cachedTrending = const [];

  late List<Track> _waveTracks;
  late List<Track> _favoriteTracks;
  late List<PlaylistInfo> _quickPlaylists;
  late List<WaveCollection> _personalMixes;
  WaveHubData? _hub;
  late List<WaveArtistPick> _artists;
  late List<ProfileUser> _blendFriends;
  late List<Track> _trendingTracks;

  bool _loadingWave = false;
  bool _startingWave = false;
  String? _waveError;

  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<bool> _waveVisible = ValueNotifier<bool>(true);
  final ValueNotifier<double> _scrollTick = ValueNotifier<double>(0.0);

  StreamSubscription<bool>? _playingSub;
  StreamSubscription<MediaItem?>? _mediaSub;
  bool _isPlaying = false;
  String? _playingUrl;

  void _onHomeScroll() {
    if (!_scrollCtrl.hasClients) return;
    final off = _scrollCtrl.offset;
    final visible = off < 220.0;
    if (_waveVisible.value != visible) {
      _waveVisible.value = visible;
    }
    _scrollTick.value = off;
  }

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onHomeScroll);
    final inTest = _isWidgetTest();
    _waveTracks = inTest ? const [] : _cachedWave;
    _favoriteTracks = inTest ? const [] : _cachedFavorites;
    _quickPlaylists = inTest ? const [] : _cachedQuickPlaylists;
    _personalMixes = inTest ? const [] : _cachedPersonalMixes;
    _hub = inTest ? null : _cachedHub;
    _artists = inTest ? const [] : _cachedArtists;
    _blendFriends = inTest ? const [] : _cachedBlendFriends;
    _trendingTracks = inTest ? const [] : _cachedTrending;

    favoritesVersion.addListener(_onLibraryDataChanged);
    playlistsVersion.addListener(_onPlaylistsChanged);
    historyVersion.addListener(_onHistoryChanged);
    waveMood.addListener(_onWavePrefsChanged);
    waveCharacter.addListener(_onWavePrefsChanged);
    syncVersion.addListener(_onRemoteWaveFilterChanged);
    waveBans.addListener(_onRemoteWaveFilterChanged);
    waveMixesCacheVersion.addListener(_onMixCacheUpdated);

    _syncPlaybackState();
    _hookPlaybackStreams();
    unawaited(_loadWave());
    unawaited(_loadFavorites());
    unawaited(_loadLocalDiscovery());
    if (!inTest) {
      unawaited(_loadRemoteDiscovery());
    }
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_onHomeScroll);
    _scrollCtrl.dispose();
    _waveVisible.dispose();
    _scrollTick.dispose();
    DesktopWaveBridge.clear();
    favoritesVersion.removeListener(_onLibraryDataChanged);
    playlistsVersion.removeListener(_onPlaylistsChanged);
    historyVersion.removeListener(_onHistoryChanged);
    waveMood.removeListener(_onWavePrefsChanged);
    waveCharacter.removeListener(_onWavePrefsChanged);
    syncVersion.removeListener(_onRemoteWaveFilterChanged);
    waveBans.removeListener(_onRemoteWaveFilterChanged);
    waveMixesCacheVersion.removeListener(_onMixCacheUpdated);
    _playingSub?.cancel();
    _mediaSub?.cancel();
    super.dispose();
  }

  Track? _safeAudioCurrent() {
    try {
      return audio.current;
    } catch (_) {
      return null;
    }
  }

  bool _safeAudioIsWave() {
    try {
      return audio.isWave;
    } catch (_) {
      return false;
    }
  }

  bool _safeAudioIsPlaying() {
    try {
      return audio.player.playing;
    } catch (_) {
      return false;
    }
  }

  void _syncPlaybackState() {
    final playing = _safeAudioIsPlaying();
    final cur = _safeAudioCurrent();
    _isPlaying = playing;
    _playingUrl = cur?.url;
  }

  void _hookPlaybackStreams() {
    try {
      _playingSub = audio.player.playingStream.listen((_) {
        if (!mounted) return;
        setState(_syncPlaybackState);
      });
      _mediaSub = audio.mediaItem.listen((_) {
        if (!mounted) return;
        setState(_syncPlaybackState);
      });
    } catch (_) {
      // Uninitialized audio handler in headless widget tests.
    }
  }

  void _onWavePrefsChanged() {
    if (mounted) setState(() {});
  }

  void _onLibraryDataChanged() {
    unawaited(_loadFavorites());
    unawaited(_loadPersonalMixes());
  }

  void _onPlaylistsChanged() {
    unawaited(_loadQuickPlaylists());
  }

  void _onHistoryChanged() {
    unawaited(_loadPersonalMixes());
    unawaited(_loadArtists());
  }

  void _onRemoteWaveFilterChanged() {
    if (!mounted) return;
    unawaited(_filterLiveWaveTracks());
  }

  Future<void> _filterLiveWaveTracks() async {
    if (_waveTracks.isEmpty && _trendingTracks.isEmpty) return;
    final filteredWave = _waveTracks.isEmpty
        ? _waveTracks
        : await filterWaveTracks(_waveTracks);
    final filteredTrending = _trendingTracks.isEmpty
        ? _trendingTracks
        : await filterWaveTracks(_trendingTracks);
    if (!mounted) return;
    final changed = filteredWave.length != _waveTracks.length ||
        filteredTrending.length != _trendingTracks.length;
    if (!changed) return;
    if (!_isWidgetTest()) {
      _cachedWave = filteredWave;
      _cachedTrending = filteredTrending;
    }
    setState(() {
      _waveTracks = filteredWave;
      _trendingTracks = filteredTrending;
    });
  }

  Future<void> _loadLocalDiscovery() async {
    await Future.wait([
      _loadQuickPlaylists(),
      _loadPersonalMixes(),
      _loadArtists(),
    ]);
  }

  Future<void> _loadRemoteDiscovery({bool forceRefresh = false}) async {
    if (_isWidgetTest()) return;
    await Future.wait([
      _loadWaveHub(forceRefresh: forceRefresh),
      _loadBlendFriends(),
      _loadTrending(forceRefresh: forceRefresh),
    ]);
  }

  Future<void> _loadQuickPlaylists() async {
    try {
      final list = await loadQuickAccessPlaylists(minTracks: 2, limit: 3);
      if (!_isWidgetTest()) _cachedQuickPlaylists = list;
      if (mounted) setState(() => _quickPlaylists = list);
    } catch (_) {}
  }

  void _onMixCacheUpdated() {
    if (!mounted) return;
    unawaited(_loadPersonalMixes(prewarm: false));
  }

  Future<void> _loadPersonalMixes({bool prewarm = true}) async {
    try {
      final mixes = await buildPersonalMixes(hub: _hub);
      if (!_isWidgetTest()) _cachedPersonalMixes = mixes;
      if (mounted) setState(() => _personalMixes = mixes);
      if (prewarm) {
        schedulePrewarmPersonalMixes(mixes);
      }
    } catch (_) {}
  }

  Future<void> _loadArtists() async {
    try {
      final picks = await buildRecommendedArtists(
        hub: _hub,
        fallbackTracks: [
          ..._favoriteTracks.take(12),
          ..._waveTracks.take(12),
        ],
      );
      if (!_isWidgetTest()) _cachedArtists = picks;
      if (mounted) setState(() => _artists = picks);
    } catch (_) {}
  }

  Future<void> _loadWaveHub({bool forceRefresh = false}) async {
    if (_isWidgetTest() || !Api.instance.signedIn) return;
    try {
      final hub = await fetchWaveHub(forceRefresh: forceRefresh);
      if (!mounted || hub == null) return;
      _cachedHub = hub;
      setState(() => _hub = hub);
      unawaited(_loadArtists());
    } catch (_) {}
  }

  Future<void> _loadBlendFriends() async {
    if (_isWidgetTest() || !Api.instance.signedIn) return;
    try {
      final f = await loadFriends();
      final list = [
        for (final u in f.friends)
          if (u.handle.isNotEmpty) u,
      ];
      _cachedBlendFriends = list;
      if (mounted) setState(() => _blendFriends = list);
    } catch (_) {}
  }

  Future<void> _loadTrending({bool forceRefresh = false}) async {
    if (_isWidgetTest()) return;
    if (!forceRefresh && _cachedTrending.isNotEmpty && _trendingTracks.isEmpty) {
      if (mounted) setState(() => _trendingTracks = _cachedTrending);
      return;
    }
    try {
      final raw = await trending()
          .timeout(const Duration(seconds: 8))
          .catchError((_) => const <Track>[]);
      final filtered = await filterWaveTracks(raw);
      if (!mounted || filtered.isEmpty) return;
      _cachedTrending = filtered;
      setState(() => _trendingTracks = filtered);
    } catch (_) {}
  }

  Future<void> _loadWave({bool forceFresh = false}) async {
    if (_loadingWave) return;
    if (mounted) {
      setState(() {
        _loadingWave = true;
        _waveError = null;
      });
    }
    try {
      if (!forceFresh) {
        final saved = await readSavedSmartWaveCache().catchError((_) => <Track>[]);
        final cached = saved.isNotEmpty
            ? saved
            : await cachedWave().catchError((_) => <Track>[]);
        if (mounted && cached.isNotEmpty && _waveTracks.isEmpty) {
          if (!_isWidgetTest()) _cachedWave = cached;
          setState(() => _waveTracks = cached);
        }
      }
      final fresh = await smartWave();
      if (!mounted) return;
      if (fresh.isNotEmpty && !_isWidgetTest()) {
        _cachedWave = fresh;
      }
      setState(() {
        if (fresh.isNotEmpty) {
          _waveTracks = fresh;
          _waveError = null;
        } else if (_waveTracks.isEmpty) {
          _waveError = tr('Не удалось собрать волну — проверь интернет');
        }
      });
      if (_artists.length < 4 && fresh.isNotEmpty) {
        unawaited(_loadArtists());
      }
    } catch (e) {
      if (!mounted) return;
      if (_waveTracks.isEmpty) {
        setState(() => _waveError = friendlyError(e));
      }
    } finally {
      if (mounted) setState(() => _loadingWave = false);
    }
  }

  Future<void> _loadFavorites() async {
    try {
      final list = await favorites();
      if (!_isWidgetTest()) _cachedFavorites = list;
      if (mounted) setState(() => _favoriteTracks = list);
    } catch (_) {}
  }

  Future<List<Track>> _waveRefill() async {
    final list = await smartWave();
    if (list.isNotEmpty && !_isWidgetTest()) _cachedWave = list;
    if (waveDirectionChanged.value) {
      waveDirectionChanged.value = false;
      if (mounted && _safeAudioIsWave()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Меняю направление волны'))),
        );
      }
    }
    return list;
  }

  Future<void> _toggleWavePlayback() async {
    tick();
    final cur = _safeAudioCurrent();
    final isWave = _safeAudioIsWave();
    if (isWave && cur != null) {
      if (_isPlaying) {
        await audio.pause();
      } else {
        await audio.play();
      }
      return;
    }
    if (_waveTracks.isNotEmpty) {
      await audio.playList(_waveTracks, 0, more: _waveRefill, wave: true);
      return;
    }
    if (_startingWave) return;
    setState(() => _startingWave = true);
    try {
      // Fast-path race: if smartWave takes >1.4s, start immediately from local related pool
      // while smartWave still warms the cache & fills upcoming queue via _waveRefill.
      final serverFut = smartWave().catchError((_) => const <Track>[]);
      var serverDone = false;
      List<Track> serverList = const [];
      final trackedServer = serverFut.then((v) {
        serverDone = true;
        serverList = v;
        if (v.isNotEmpty && !_isWidgetTest()) _cachedWave = v;
        return v;
      });
      final fastLocalFut = fastLocalRelatedPool(
        target: 20,
        maxWait: const Duration(milliseconds: 1100),
      ).catchError((_) => const <Track>[]);

      await Future.any<void>([
        trackedServer.then((_) {}),
        Future<void>.delayed(const Duration(milliseconds: 1400)),
      ]);

      List<Track> list;
      if (serverDone && serverList.isNotEmpty) {
        list = serverList;
      } else {
        final local = await fastLocalFut;
        list = local.isNotEmpty ? local : await trackedServer;
      }
      if (!mounted) return;
      if (list.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не удалось собрать волну — проверь интернет'))),
        );
        return;
      }
      if (!_isWidgetTest()) _cachedWave = list;
      setState(() {
        _waveTracks = list;
        _waveError = null;
      });
      await audio.playList(list, 0, more: _waveRefill, wave: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyError(e))),
      );
    } finally {
      if (mounted) setState(() => _startingWave = false);
    }
  }

  Future<void> _shuffleWave() async {
    tick();
    if (_waveTracks.isNotEmpty) {
      final copy = List<Track>.of(_waveTracks)..shuffle(math.Random());
      await audio.playList(copy, 0, more: _waveRefill, wave: true);
      return;
    }
    await _toggleWavePlayback();
  }

  void _openWaveSettings() {
    tick();
    showDesktopWaveDialog(
      context,
      onChanged: () => _loadWave(forceFresh: true),
    );
  }

  Future<void> _clearMoodFilter() async {
    tick();
    await setWaveMood(0);
    if (_safeAudioIsWave()) {
      try {
        unawaited(audio.rebuildWaveQueue(smartWave).catchError((_) {}));
      } catch (_) {}
    }
    unawaited(_loadWave(forceFresh: true));
  }

  Future<void> _clearCharFilter() async {
    tick();
    await setWaveCharacter(0);
    if (_safeAudioIsWave()) {
      try {
        unawaited(audio.rebuildWaveQueue(smartWave).catchError((_) {}));
      } catch (_) {}
    }
    unawaited(_loadWave(forceFresh: true));
  }

  List<_QuickAccessEntry> _buildQuickAccessEntries(
    BuildContext context, {
    required int maxSlots,
  }) {
    final entries = <_QuickAccessEntry>[];
    final byId = <String, WaveCollection>{
      for (final c in _personalMixes) c.id: c,
    };

    if (_favoriteTracks.isNotEmpty) {
      entries.add(
        _QuickAccessEntry(
          keyId: 'qa_favorites',
          title: tr('Любимое'),
          leading: favTileCoverWidget(context, iconSize: 22),
          onOpen: () {
            tick();
            widget.nav.selectTab(DesktopNavTab.favorites);
          },
          onPlay: () {
            tick();
            audio.playList(_favoriteTracks, 0);
          },
        ),
      );
    }

    final daily = byId['daily'];
    if (daily != null) {
      entries.add(
        _QuickAccessEntry(
          keyId: 'qa_daily',
          title: daily.title,
          leading: WaveCollectionArtwork(
            collection: daily,
            size: 58,
            borderRadius: 0,
            showCornerEmblem: false,
          ),
          onOpen: () {
            tick();
            openWaveCollection(context, daily);
          },
          onPlay: () {
            tick();
            unawaited(playWaveCollection(context, daily));
          },
        ),
      );
    }

    final onRepeat = byId['on_repeat'];
    if (onRepeat != null && onRepeat.seedTracks.isNotEmpty) {
      entries.add(
        _QuickAccessEntry(
          keyId: 'qa_on_repeat',
          title: onRepeat.title,
          leading: WaveCollectionArtwork(
            collection: onRepeat,
            size: 58,
            borderRadius: 0,
            showCornerEmblem: false,
          ),
          onOpen: () {
            tick();
            openWaveCollection(context, onRepeat);
          },
          onPlay: () {
            tick();
            unawaited(playWaveCollection(context, onRepeat));
          },
        ),
      );
    }

    for (final p in _quickPlaylists) {
      if (entries.length >= maxSlots) break;
      final customCover = TileOrder.instance.playlistCover(p.id);
      final firstTrackArt = p.tracks.isNotEmpty ? p.tracks.first.artwork : null;
      final artUrl = _canLoadArtUrl(customCover)
          ? customCover
          : (_canLoadArtUrl(firstTrackArt) ? firstTrackArt : null);
      final cs = Theme.of(context).colorScheme;
      entries.add(
        _QuickAccessEntry(
          keyId: 'qa_pl_${p.id}',
          title: p.name,
          leading: artUrl != null
              ? artImage(artUrl, size: 58)
              : DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        cs.surfaceContainerHighest,
                        Color.alphaBlend(
                          cs.primary.withValues(alpha: 0.24),
                          cs.surfaceContainerHigh,
                        ),
                      ],
                    ),
                  ),
                  child: Center(
                    child: Icon(
                      Icons.queue_music_rounded,
                      size: 24,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
          onOpen: () {
            tick();
            widget.nav.openPlaylist(p.id);
          },
          onPlay: () {
            tick();
            if (p.tracks.isNotEmpty) {
              audio.playList(p.tracks, 0);
            } else {
              widget.nav.openPlaylist(p.id);
            }
          },
        ),
      );
    }

    // Pad symmetrically to 2×2 or 2×3 with additional flagship mixes if user has local data.
    if (entries.isNotEmpty) {
      final extras = <WaveCollection>[
        for (final c in _personalMixes)
          if (c.id != 'daily' &&
              !(c.id == 'on_repeat' && onRepeat != null && onRepeat.seedTracks.isNotEmpty))
            c,
      ];
      for (final col in extras) {
        if (entries.length >= maxSlots) break;
        entries.add(
          _QuickAccessEntry(
            keyId: 'qa_${col.id}',
            title: col.title,
            leading: WaveCollectionArtwork(
              collection: col,
              size: 58,
              borderRadius: 0,
              showCornerEmblem: false,
            ),
            onOpen: () {
              tick();
              openWaveCollection(context, col);
            },
            onPlay: () {
              tick();
              unawaited(playWaveCollection(context, col));
            },
          ),
        );
      }
    }

    return entries.take(maxSlots).toList();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final cur = _safeAudioCurrent();
    final isWaveActive = _safeAudioIsWave() && cur != null;
    final isWavePlaying = _isPlaying && isWaveActive;
    final hasQuickAccessData = _favoriteTracks.isNotEmpty ||
        _quickPlaylists.isNotEmpty ||
        _personalMixes.any((c) => c.id == 'on_repeat' && c.seedTracks.isNotEmpty);

    var cascadeIdx = 0;

    return RefreshIndicator(
      onRefresh: () async {
        await Future.wait([
          _loadWave(forceFresh: true),
          _loadFavorites(),
          _loadLocalDiscovery(),
          if (!_isWidgetTest()) _loadRemoteDiscovery(forceRefresh: true),
        ]);
      },
      child: ListView(
        controller: _scrollCtrl,
        scrollCacheExtent: const ScrollCacheExtent.pixels(1200.0),
        padding: const EdgeInsets.fromLTRB(22, 6, 22, 32),
        children: [
          DesktopCascadeItem(
            index: cascadeIdx++,
            child: ValueListenableBuilder<Account?>(
              valueListenable: Api.instance.account,
              builder: (context, acc, _) {
                final name = acc?.displayName?.trim().isNotEmpty == true
                    ? acc!.displayName!.trim()
                    : (acc?.username?.trim().isNotEmpty == true
                        ? acc!.username!.trim()
                        : null);
                final title = name != null ? '${greeting()}, $name' : greeting();
                return Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                );
              },
            ),
          ),
          DesktopCascadeItem(
            index: cascadeIdx++,
            child: _WaveSilkStage(
              anyPlaying: _isPlaying && cur != null,
              wavePlaying: isWavePlaying,
              starting: _startingWave || (_loadingWave && _waveTracks.isEmpty),
              hasTracks: _waveTracks.isNotEmpty || isWaveActive,
              errorText: _waveError,
              visibleListenable: _waveVisible,
              scrollListenable: _scrollTick,
              onPlayPause: _toggleWavePlayback,
              onShuffle: _shuffleWave,
              onTune: _openWaveSettings,
              onClearMood: _clearMoodFilter,
              onClearChar: _clearCharFilter,
            ),
          ),
          // 1. Quick Access Grid (Spotify-style compact 2x3 / 2x2)
          if (hasQuickAccessData) ...[
            const SizedBox(height: 16),
            DesktopCascadeItem(
              index: cascadeIdx++,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final cols = constraints.maxWidth >= 760 ? 3 : 2;
                  final maxSlots = cols == 3 ? 6 : 4;
                  final items = _buildQuickAccessEntries(
                    context,
                    maxSlots: maxSlots,
                  );
                  if (items.isEmpty) return const SizedBox.shrink();
                  return _QuickAccessGrid(
                    columns: cols,
                    items: items,
                  );
                },
              ),
            ),
          ],
          // 2. Made for You («Собрано для тебя»)
          if (_personalMixes.isNotEmpty) ...[
            const SizedBox(height: 22),
            DesktopCascadeItem(
              index: cascadeIdx++,
              child: _DesktopHorizontalShelf(
                title: tr('Собрано для тебя'),
                height: 256.0,
                itemCount: _personalMixes.length,
                itemBuilder: (context, i) {
                  final col = _personalMixes[i];
                  return _EditorialMixCard(
                    collection: col,
                    onOpen: () {
                      tick();
                      openWaveCollection(context, col);
                    },
                    onPlay: () {
                      tick();
                      unawaited(playWaveCollection(context, col));
                    },
                  );
                },
              ),
            ),
          ],
          // 3. Recommended Artists («Артисты для тебя»)
          if (_artists.isNotEmpty) ...[
            const SizedBox(height: 22),
            DesktopCascadeItem(
              index: cascadeIdx++,
              child: _DesktopHorizontalShelf(
                title: tr('Артисты для тебя'),
                height: 196.0,
                spacing: 16.0,
                itemCount: _artists.length,
                itemBuilder: (context, i) {
                  final pick = _artists[i];
                  return _RecommendedArtistCard(
                    pick: pick,
                    onOpen: () {
                      tick();
                      widget.nav.openArtistView(
                        pick.name,
                        source: pick.source,
                      );
                    },
                    onPlayWave: () {
                      tick();
                      unawaited(
                        playArtistWave(
                          context,
                          pick.name,
                          source: pick.source,
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
          // 7. Shared Wave with Friends («Общая волна»)
          if (_blendFriends.isNotEmpty) ...[
            const SizedBox(height: 22),
            DesktopCascadeItem(
              index: cascadeIdx++,
              child: _DesktopHorizontalShelf(
                title: tr('Общая волна'),
                subtitle: tr('Музыка из ваших с другом вкусов'),
                height: 146.0,
                spacing: 14.0,
                itemCount: _blendFriends.length,
                itemBuilder: (context, i) {
                  final u = _blendFriends[i];
                  return _DesktopBlendFriendCard(
                    user: u,
                    onTap: () {
                      tick();
                      unawaited(startBlend(context, u.handle, u.name));
                    },
                  );
                },
              ),
            ),
          ],
          // 8. Favorites («Любимое»)
          const SizedBox(height: 22),
          DesktopCascadeItem(
            index: cascadeIdx++,
            child: _favoriteTracks.isEmpty
                ? _EmptyShelfBanner(
                    title: tr('Любимое'),
                    subtitle: tr('Жми ♥ в плеере — трек появится здесь.'),
                    actionLabel: tr('Все'),
                    onAction: () => widget.nav.selectTab(DesktopNavTab.favorites),
                  )
                : _DesktopTrackShelf(
                    title: tr('Любимое'),
                    tracks: _favoriteTracks.take(12).toList(),
                    playingUrl: _playingUrl,
                    isPlaying: _isPlaying,
                    moreLabel: tr('Все'),
                    onMore: () {
                      tick();
                      widget.nav.selectTab(DesktopNavTab.favorites);
                    },
                    onPlay: (i) {
                      tick();
                      audio.playList(_favoriteTracks, i);
                    },
                  ),
          ),
          // 9. Trending Now («Сейчас в тренде»)
          if (_trendingTracks.isNotEmpty) ...[
            const SizedBox(height: 22),
            DesktopCascadeItem(
              index: cascadeIdx++,
              child: _DesktopTrackShelf(
                title: tr('Сейчас в тренде'),
                tracks: _trendingTracks.take(12).toList(),
                playingUrl: _playingUrl,
                isPlaying: _isPlaying,
                onPlay: (i) {
                  tick();
                  audio.playList(_trendingTracks, i);
                },
              ),
            ),
          ],
          // 10. For You («Для тебя»)
          if (_waveTracks.isNotEmpty) ...[
            const SizedBox(height: 22),
            DesktopCascadeItem(
              index: cascadeIdx++,
              child: _DesktopTrackShelf(
                title: tr('Для тебя'),
                tracks: _waveTracks.take(12).toList(),
                playingUrl: _playingUrl,
                isPlaying: _isPlaying,
                onPlay: (i) {
                  tick();
                  audio.playList(_waveTracks, i, more: _waveRefill, wave: true);
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Borderless ambient «Моя волна» stage matching `.wv-stage` + `#home-wave-canvas`
/// in `server/src/desktop/index.html:1071-1162` & `views.js:3655-3820`.
class _WaveSilkStage extends StatelessWidget {
  const _WaveSilkStage({
    required this.anyPlaying,
    required this.wavePlaying,
    required this.starting,
    required this.hasTracks,
    required this.errorText,
    required this.visibleListenable,
    required this.scrollListenable,
    required this.onPlayPause,
    required this.onShuffle,
    required this.onTune,
    required this.onClearMood,
    required this.onClearChar,
  });

  final bool anyPlaying;
  final bool wavePlaying;
  final bool starting;
  final bool hasTracks;
  final String? errorText;
  final ValueListenable<bool> visibleListenable;
  final ValueListenable<double> scrollListenable;
  final VoidCallback onPlayPause;
  final VoidCallback onShuffle;
  final VoidCallback onTune;
  final VoidCallback onClearMood;
  final VoidCallback onClearChar;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mood = waveMood.value;
    final char = waveCharacter.value;
    final hasFilters = mood != 0 || char != 0;

    final stageColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        // .wv-stage-hd
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        tr('Моя волна'),
                        style: TextStyle(
                          fontSize: 34,
                          height: 1.08,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -1.0,
                          color: cs.onSurface,
                        ),
                      ),
                      const _HomeWaveStreakPill(),
                    ],
                  ),
                  if (hasFilters) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        if (mood != 0)
                          _ActiveWaveFilterChip(
                            icon: Icons.mood_rounded,
                            label: tr(waveMoodLabel(mood)),
                            onTap: onTune,
                            onClear: onClearMood,
                          ),
                        if (char != 0)
                          _ActiveWaveFilterChip(
                            icon: Icons.auto_awesome_rounded,
                            label: tr(waveCharLabel(char)),
                            onTap: onTune,
                            onClear: onClearChar,
                          ),
                      ],
                    ),
                  ],
                  if (errorText != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      errorText!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            // .wv-stage-acts
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: tr('Вперемешку'),
                  child: Material(
                    color: cs.surfaceContainerHigh,
                    shape: CircleBorder(
                      side: BorderSide(
                        color: cs.outlineVariant.withValues(alpha: 0.28),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: (starting || !hasTracks) ? null : onShuffle,
                      child: SizedBox.square(
                        dimension: 46,
                        child: Icon(
                          Icons.shuffle_rounded,
                          size: 20,
                          color: cs.onSurface.withValues(
                            alpha: (starting || !hasTracks) ? 0.38 : 0.92,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Tooltip(
                  message: wavePlaying
                      ? tr('Пауза')
                      : tr('Слушать Мою волну'),
                  child: DesktopTapScale(
                    pressedScale: 0.94,
                    hoverScale: 1.04,
                    enabled: !starting,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween<double>(
                        begin: wavePlaying ? 18.0 : 26.0,
                        end: wavePlaying ? 18.0 : 26.0,
                      ),
                      duration: const Duration(milliseconds: 240),
                      curve: Curves.easeOutBack,
                      builder: (context, animRadius, child) => Material(
                        color: cs.onPrimaryContainer,
                        borderRadius: BorderRadius.circular(
                          animRadius.clamp(12.0, 26.0),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: child,
                      ),
                      child: InkWell(
                        onTap: starting ? null : onPlayPause,
                        child: SizedBox.square(
                          dimension: 52,
                          child: Center(
                            child: starting
                                ? SizedBox.square(
                                    dimension: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.4,
                                      color: cs.primaryContainer,
                                    ),
                                  )
                                : Icon(
                                    wavePlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    size: 28,
                                    color: cs.primaryContainer,
                                  ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 6),
        // .wv-canvas (#home-wave-canvas, luminous 80px reactive silk wave with
        // satin accent and gentle side-pane continuation)
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: starting ? null : onPlayPause,
          child: SizedBox(
            height: 80,
            child: _HomeSilkWaveCanvas(
              anyPlaying: anyPlaying,
              wavePlaying: wavePlaying,
              visibleListenable: visibleListenable,
              scrollListenable: scrollListenable,
            ),
          ),
        ),
      ],
    );

    return stageColumn;
  }
}

class _HomeSilkWaveCanvas extends StatefulWidget {
  const _HomeSilkWaveCanvas({
    required this.anyPlaying,
    required this.wavePlaying,
    required this.visibleListenable,
    required this.scrollListenable,
  });

  final bool anyPlaying;
  final bool wavePlaying;
  final ValueListenable<bool> visibleListenable;
  final ValueListenable<double> scrollListenable;

  @override
  State<_HomeSilkWaveCanvas> createState() => _HomeSilkWaveCanvasState();
}

class _HomeSilkWaveCanvasState extends State<_HomeSilkWaveCanvas> {
  final GlobalKey _slotKey = GlobalKey();
  bool _bridgeActive = false;
  bool _postFrameScheduled = false;
  double? _restTopY;
  double? _lastHeight;
  double? _lastCenterLeft;
  double? _lastCenterRight;

  @override
  void initState() {
    super.initState();
    widget.visibleListenable.addListener(_onScrollOrVisibility);
    widget.scrollListenable.addListener(_onScrollOrVisibility);
    animQuality.addListener(_scheduleBridgeSync);
    _scheduleBridgeSync();
  }

  @override
  void didUpdateWidget(covariant _HomeSilkWaveCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visibleListenable != widget.visibleListenable) {
      oldWidget.visibleListenable.removeListener(_onScrollOrVisibility);
      widget.visibleListenable.addListener(_onScrollOrVisibility);
    }
    if (oldWidget.scrollListenable != widget.scrollListenable) {
      oldWidget.scrollListenable.removeListener(_onScrollOrVisibility);
      widget.scrollListenable.addListener(_onScrollOrVisibility);
    }
    _scheduleBridgeSync();
  }

  @override
  void deactivate() {
    DesktopWaveBridge.clear();
    super.deactivate();
  }

  @override
  void dispose() {
    widget.visibleListenable.removeListener(_onScrollOrVisibility);
    widget.scrollListenable.removeListener(_onScrollOrVisibility);
    animQuality.removeListener(_scheduleBridgeSync);
    DesktopWaveBridge.clear();
    super.dispose();
  }

  void _onScrollOrVisibility() {
    if (!mounted) return;
    // Publish exact 0-frame-lag Y immediately from the verified un-scrolled
    // rest anchor (`_restTopY - scrollOffset`), then re-verify after layout
    // settles so scrolling back to offset==0 can never freeze on a stale frame.
    final restY = _restTopY;
    final h = _lastHeight;
    final cL = _lastCenterLeft;
    final cR = _lastCenterRight;
    if (restY != null && h != null && cL != null && cR != null && _bridgeActive) {
      final off = widget.scrollListenable.value;
      final scrollFade = (1.0 - (off / 90.0)).clamp(0.0, 1.0);
      final visAlpha = widget.visibleListenable.value ? scrollFade : 0.0;
      DesktopWaveBridge.publish(
        DesktopWaveBridgeMetrics(
          top: restY - off,
          height: h,
          centerLeft: cL,
          centerRight: cR,
          visibilityAlpha: visAlpha,
          boosted: widget.wavePlaying,
        ),
      );
    }
    _scheduleBridgeSync();
  }

  void _scheduleBridgeSync() {
    if (_postFrameScheduled) return;
    _postFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _postFrameScheduled = false;
      if (mounted) _syncBridgePostFrame();
    });
  }

  void _syncBridgePostFrame() {
    if (!mounted) return;
    final shellCtx = DesktopWaveBridge.shellPanesKey?.currentContext;
    final slotCtx = _slotKey.currentContext;
    if (shellCtx == null || slotCtx == null) {
      if (_bridgeActive) {
        setState(() => _bridgeActive = false);
      }
      DesktopWaveBridge.clear();
      return;
    }

    final shellBox = shellCtx.findRenderObject();
    final slotBox = slotCtx.findRenderObject();
    if (shellBox is! RenderBox ||
        slotBox is! RenderBox ||
        !shellBox.hasSize ||
        !slotBox.hasSize) {
      return;
    }

    final topLeft = slotBox.localToGlobal(Offset.zero, ancestor: shellBox);
    final size = slotBox.size;
    final off = widget.scrollListenable.value;
    final centerLeft = math.max(0.0, topLeft.dx - 22.0);
    final centerRight =
        math.min(shellBox.size.width, topLeft.dx + size.width + 22.0);
    final scrollFade = (1.0 - (off / 90.0)).clamp(0.0, 1.0);
    final visAlpha = widget.visibleListenable.value ? scrollFade : 0.0;

    _restTopY = topLeft.dy + off;
    _lastHeight = size.height;
    _lastCenterLeft = centerLeft;
    _lastCenterRight = centerRight;

    DesktopWaveBridge.publish(
      DesktopWaveBridgeMetrics(
        top: topLeft.dy,
        height: size.height,
        centerLeft: centerLeft,
        centerRight: centerRight,
        visibilityAlpha: visAlpha,
        boosted: widget.wavePlaying,
      ),
    );
    if (!_bridgeActive) {
      setState(() => _bridgeActive = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    _scheduleBridgeSync();
    final vivid = DesktopTokens.isVividGlass();
    final palette = calmHomeWavePalette(
      Theme.of(context).colorScheme,
      vivid: vivid,
    );
    return SizedBox.expand(
      key: _slotKey,
      child: NotificationListener<SizeChangedLayoutNotification>(
        onNotification: (_) {
          _scheduleBridgeSync();
          return false;
        },
        child: SizeChangedLayoutNotifier(
          child: _bridgeActive
              ? const SizedBox.expand()
              : PolySilkWave(
                  showGlow: false,
                  showStrands: true,
                  boosted: widget.wavePlaying,
                  intensity: vivid ? 1.26 : 1.0,
                  amplitudeScale: 1.02,
                  verticalCenter: 0.50,
                  layerSpread: 0.12,
                  accentOverride: palette.primary,
                  secondaryOverride: palette.secondary,
                  deepGlowOverride: palette.deepGlow,
                  isPlayingOverride: widget.anyPlaying,
                  visibleListenable: widget.visibleListenable,
                  pauseOnDesktopScroll: true,
                ),
        ),
      ),
    );
  }
}

class _HomeWaveStreakPill extends StatelessWidget {
  const _HomeWaveStreakPill();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: Listenable.merge([waveStreak, waveShowStreak]),
      builder: (context, _) {
        final st = waveStreak.value;
        if (!waveShowStreak.value || st.streak <= 0) {
          return const SizedBox.shrink();
        }
        return Tooltip(
          message: st.best > 0
              ? '${tr('Серия треков подряд')}: ${st.streak} · ${tr('Рекорд: {n}').replaceAll('{n}', '${st.best}')}'
              : '${tr('Серия треков подряд')}: ${st.streak}',
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: Color.alphaBlend(
                const Color(0xFFFF6D2E).withValues(alpha: 0.22),
                cs.surfaceContainerHighest.withValues(alpha: 0.72),
              ),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: const Color(0xFFFF8A3D).withValues(alpha: 0.40),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const StreakFireIcon(size: 15),
                const SizedBox(width: 5),
                Text(
                  '${st.streak}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: cs.onSurface,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ActiveWaveFilterChip extends StatelessWidget {
  const _ActiveWaveFilterChip({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.onClear,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHigh.withValues(alpha: 0.75),
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: cs.primary),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(width: 4),
              InkWell(
                customBorder: const CircleBorder(),
                onTap: onClear,
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyShelfBanner extends StatelessWidget {
  const _EmptyShelfBanner({
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onAction,
  });

  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              title,
              style: t.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: onAction,
              icon: const Icon(Icons.chevron_right_rounded, size: 18),
              label: Text(actionLabel),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
          decoration: BoxDecoration(
            color: cs.surfaceContainer,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(
            children: [
              Icon(Icons.favorite_border_rounded, color: cs.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  subtitle,
                  style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13.5),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DesktopHorizontalShelf extends StatefulWidget {
  const _DesktopHorizontalShelf({
    required this.title,
    required this.itemCount,
    required this.itemBuilder,
    this.subtitle,
    this.height = 226.0,
    this.spacing = 16.0,
    this.moreLabel,
    this.onMore,
  });

  final String title;
  final String? subtitle;
  final double height;
  final double spacing;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final String? moreLabel;
  final VoidCallback? onMore;

  @override
  State<_DesktopHorizontalShelf> createState() => _DesktopHorizontalShelfState();
}

class _DesktopHorizontalShelfState extends State<_DesktopHorizontalShelf> {
  final ScrollController _ctrl = ScrollController();
  final ValueNotifier<(bool, bool)> _arrows =
      ValueNotifier<(bool, bool)>((false, false));
  double? _arrowTarget;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_updateArrows);
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateArrows());
  }

  @override
  void didUpdateWidget(covariant _DesktopHorizontalShelf oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.itemCount != widget.itemCount) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateArrows());
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_updateArrows);
    _ctrl.dispose();
    _arrows.dispose();
    super.dispose();
  }

  void _updateArrows() {
    if (!mounted || !_ctrl.hasClients) return;
    final pos = _ctrl.position;
    final left = pos.pixels > 4.0;
    final right = pos.pixels < pos.maxScrollExtent - 4.0;
    final cur = _arrows.value;
    if (left != cur.$1 || right != cur.$2) {
      _arrows.value = (left, right);
    }
  }

  void _scrollBy(double delta) {
    if (!_ctrl.hasClients) return;
    final pos = _ctrl.position;
    final base = _arrowTarget ?? pos.pixels;
    final target = (base + delta).clamp(0.0, pos.maxScrollExtent);
    _arrowTarget = target;
    _ctrl
        .animateTo(
          target,
          duration: const Duration(milliseconds: 300),
          curve: const Cubic(0.22, 1.0, 0.36, 1.0),
        )
        .whenComplete(() {
          if (_arrowTarget == target) _arrowTarget = null;
        });
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final scaleFactor =
        (MediaQuery.textScalerOf(context).scale(14.0) / 14.0).clamp(1.0, 1.35);
    // Reserve +6px vertical headroom (5px top padding inside the ListView) so
    // hovered cards with `hoverLiftY: -2.0` never clip their top border stroke.
    final effectiveHeight = widget.height + 6.0 + (scaleFactor - 1.0) * 32.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.3,
                    ),
                  ),
                  if (widget.subtitle != null && widget.subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      widget.subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (widget.onMore != null && widget.moreLabel != null)
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  shape: const StadiumBorder(),
                ),
                onPressed: widget.onMore,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.moreLabel!,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(width: 2),
                    const Icon(Icons.chevron_right_rounded, size: 17),
                  ],
                ),
              ),
            ValueListenableBuilder<(bool, bool)>(
              valueListenable: _arrows,
              builder: (context, arrows, _) {
                final (canLeft, canRight) = arrows;
                if (!canLeft && !canRight) return const SizedBox.shrink();
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(width: 4),
                    IconButton(
                      style: IconButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        fixedSize: const Size.square(30),
                        minimumSize: const Size.square(30),
                        padding: EdgeInsets.zero,
                      ),
                      tooltip: tr('Предыдущий'),
                      onPressed: canLeft ? () => _scrollBy(-360) : null,
                      icon: Icon(
                        Icons.chevron_left_rounded,
                        size: 20,
                        color: canLeft ? cs.onSurface : cs.outlineVariant,
                      ),
                    ),
                    IconButton(
                      style: IconButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        fixedSize: const Size.square(30),
                        minimumSize: const Size.square(30),
                        padding: EdgeInsets.zero,
                      ),
                      tooltip: tr('Следующий'),
                      onPressed: canRight ? () => _scrollBy(360) : null,
                      icon: Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                        color: canRight ? cs.onSurface : cs.outlineVariant,
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ),
        const SizedBox(height: 5),
        RepaintBoundary(
          child: SizedBox(
            height: effectiveHeight,
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(context).copyWith(
                dragDevices: const {
                  PointerDeviceKind.touch,
                  PointerDeviceKind.mouse,
                  PointerDeviceKind.trackpad,
                  PointerDeviceKind.stylus,
                },
              ),
              child: NotificationListener<ScrollMetricsNotification>(
                onNotification: (_) {
                  _updateArrows();
                  return false;
                },
                child: ListView.separated(
                  controller: _ctrl,
                  scrollCacheExtent: const ScrollCacheExtent.pixels(720.0),
                  padding: const EdgeInsets.fromLTRB(3, 5, 3, 8),
                  scrollDirection: Axis.horizontal,
                  itemCount: widget.itemCount,
                  separatorBuilder: (_, _) => SizedBox(width: widget.spacing),
                  itemBuilder: widget.itemBuilder,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _DesktopTrackShelf extends StatelessWidget {
  const _DesktopTrackShelf({
    required this.title,
    required this.tracks,
    required this.playingUrl,
    required this.isPlaying,
    required this.onPlay,
    this.moreLabel,
    this.onMore,
  });

  final String title;
  final List<Track> tracks;
  final String? playingUrl;
  final bool isPlaying;
  final void Function(int index) onPlay;
  final String? moreLabel;
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext context) {
    return _DesktopHorizontalShelf(
      title: title,
      itemCount: tracks.length,
      moreLabel: moreLabel,
      onMore: onMore,
      itemBuilder: (context, i) {
        final t = tracks[i];
        final isCurrent = playingUrl != null && playingUrl == t.url;
        return _DesktopTrackCard(
          track: t,
          isCurrent: isCurrent,
          isPlaying: isCurrent && isPlaying,
          onTap: () => onPlay(i),
          onPlayToggle: () {
            if (isCurrent) {
              if (isPlaying) {
                audio.pause();
              } else {
                audio.play();
              }
            } else {
              onPlay(i);
            }
          },
        );
      },
    );
  }
}

class _DesktopTrackCard extends StatefulWidget {
  const _DesktopTrackCard({
    required this.track,
    required this.isCurrent,
    required this.isPlaying,
    required this.onTap,
    required this.onPlayToggle,
  });

  final Track track;
  final bool isCurrent;
  final bool isPlaying;
  final VoidCallback onTap;
  final VoidCallback onPlayToggle;

  @override
  State<_DesktopTrackCard> createState() => _DesktopTrackCardState();
}

class _DesktopTrackCardState extends State<_DesktopTrackCard> {
  bool _hovered = false;

  Future<void> _showTrackContextMenu(
    BuildContext context,
    Offset globalPos,
  ) async {
    tick();
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final size = overlay?.size ?? MediaQuery.sizeOf(context);
    final t = widget.track;
    final liked =
        await isFavorite(source: t.source, id: t.id).catchError((_) => false);
    if (!context.mounted) return;

    final pos = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & size,
    );

    final action = await showMenu<String>(
      context: context,
      position: pos,
      color: DesktopTokens.menuSurface(context),
      shape: DesktopTokens.menuShape(context),
      items: [
        PopupMenuItem(
          value: 'play',
          child: Row(
            children: [
              const Icon(Icons.play_arrow_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Слушать')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'next',
          child: Row(
            children: [
              const Icon(Icons.queue_play_next_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Включить следующим')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'queue',
          child: Row(
            children: [
              const Icon(Icons.add_to_queue_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Добавить в очередь')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'like',
          child: Row(
            children: [
              Icon(
                liked ? Icons.heart_broken_rounded : Icons.favorite_rounded,
                size: 20,
              ),
              const SizedBox(width: 12),
              Text(liked ? tr('Убрать из любимого') : tr('В любимые')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'playlist',
          child: Row(
            children: [
              const Icon(Icons.playlist_add_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('В плейлист…')),
            ],
          ),
        ),
        if (t.artist.trim().isNotEmpty)
          PopupMenuItem(
            value: 'artist',
            child: Row(
              children: [
                const Icon(Icons.person_rounded, size: 20),
                const SizedBox(width: 12),
                Text(tr('Исполнитель')),
              ],
            ),
          ),
        if (trackLink(t) != null)
          PopupMenuItem(
            value: 'copy',
            child: Row(
              children: [
                const Icon(Icons.link_rounded, size: 20),
                const SizedBox(width: 12),
                Text(tr('Скопировать ссылку')),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'more',
          child: Row(
            children: [
              const Icon(Icons.more_horiz_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Ещё')),
            ],
          ),
        ),
      ],
    );
    if (!context.mounted || action == null) return;
    final messenger = ScaffoldMessenger.of(context);
    switch (action) {
      case 'play':
        widget.onTap();
      case 'next':
        await audio.playNext([t]);
        messenger.showSnackBar(
          SnackBar(
            content:
                Text(tr('Включится следующим: «{t}»').replaceAll('{t}', t.title)),
          ),
        );
      case 'queue':
        await audio.addToQueue([t]);
        messenger.showSnackBar(
          SnackBar(
            content:
                Text(tr('Добавлено в очередь: «{t}»').replaceAll('{t}', t.title)),
          ),
        );
      case 'like':
        await toggleTrackFavoriteWithWave(t);
        favoritesVersion.value++;
      case 'playlist':
        await addToPlaylistSheet(context, t);
      case 'artist':
        openArtist(context, t);
      case 'copy':
        final link = await shareLink(t);
        if (link != null) {
          await Clipboard.setData(ClipboardData(text: link));
          messenger
              .showSnackBar(SnackBar(content: Text(tr('Ссылка скопирована'))));
        }
      case 'more':
        showTrackMenu(context, t);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.track;
    final hasArt = t.artwork != null && t.artwork!.isNotEmpty;
    final coverRadius = BorderRadius.circular(20);
    final showGo = _hovered || widget.isCurrent;
    return DesktopTapScale(
      pressedScale: 0.97,
      hoverLiftY: -2.0,
      child: RepaintBoundary(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
              setState(() => _hovered = true);
            }
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: GestureDetector(
            onSecondaryTapDown: (d) =>
                _showTrackContextMenu(context, d.globalPosition),
            child: SizedBox(
              width: 158,
              child: Stack(
                children: [
                  InkWell(
                    borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(20),
                      bottom: Radius.circular(14),
                    ),
                    onTap: widget.onTap,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox.square(
                          dimension: 158,
                          child: Container(
                            decoration: BoxDecoration(
                              color: hasArt
                                  ? DesktopTokens.s3
                                  : cs.surfaceContainerHighest,
                              borderRadius: coverRadius,
                            ),
                            foregroundDecoration: BoxDecoration(
                              borderRadius: coverRadius,
                              border: Border.all(
                                color: widget.isCurrent
                                    ? cs.primary
                                    : (_hovered
                                        ? cs.primary.withValues(alpha: 0.45)
                                        : Colors.white.withValues(alpha: 0.08)),
                                width: widget.isCurrent ? 2.0 : 1.0,
                              ),
                            ),
                            child: ClipRRect(
                              borderRadius: coverRadius,
                              child: hasArt
                                  ? SizedBox.expand(
                                      child: artImage(t.artwork!, size: 158),
                                    )
                                  : Center(
                                      child: Icon(
                                        Icons.music_note_rounded,
                                        size: 40,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                  color: widget.isCurrent
                                      ? cs.primary
                                      : cs.onSurface,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                t.artist.isNotEmpty ? t.artist : tr('Неизвестный'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Top-right card-more button (mounted only on hover).
                  if (_hovered)
                    Positioned(
                      top: 8,
                      right: 8,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => showTrackMenu(context, t),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.70),
                              shape: BoxShape.circle,
                            ),
                            child: const SizedBox.square(
                              dimension: 32,
                              child: Center(
                                child: Icon(
                                  Icons.more_horiz_rounded,
                                  size: 18,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  // Bottom-right .go hover play circle button (158 - 8 - 44 = top 106).
                  if (showGo)
                    Positioned(
                      right: 8,
                      top: 106,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: widget.onPlayToggle,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: cs.primary,
                              shape: BoxShape.circle,
                            ),
                            child: SizedBox.square(
                              dimension: 44,
                              child: Center(
                                child: Icon(
                                  widget.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  size: 24,
                                  color: cs.onPrimary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 1. Quick Access Grid («Быстрый доступ» — Spotify-style compact 2x3 / 2x2)
// ═══════════════════════════════════════════════════════════════════════════

class _QuickAccessEntry {
  const _QuickAccessEntry({
    required this.keyId,
    required this.title,
    required this.leading,
    required this.onOpen,
    required this.onPlay,
  });

  final String keyId;
  final String title;
  final Widget leading;
  final VoidCallback onOpen;
  final VoidCallback onPlay;
}

class _QuickAccessGrid extends StatelessWidget {
  const _QuickAccessGrid({
    required this.columns,
    required this.items,
  });

  final int columns;
  final List<_QuickAccessEntry> items;

  @override
  Widget build(BuildContext context) {
    const gap = 10.0;
    final rows = <List<_QuickAccessEntry>>[];
    for (var i = 0; i < items.length; i += columns) {
      rows.add(items.sublist(i, math.min(i + columns, items.length)));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var r = 0; r < rows.length; r++) ...[
          if (r > 0) const SizedBox(height: gap),
          Row(
            children: [
              for (var c = 0; c < columns; c++) ...[
                if (c > 0) const SizedBox(width: gap),
                Expanded(
                  child: c < rows[r].length
                      ? _QuickAccessTile(entry: rows[r][c])
                      : const SizedBox(height: 58),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

class _QuickAccessTile extends StatefulWidget {
  const _QuickAccessTile({required this.entry});

  final _QuickAccessEntry entry;

  @override
  State<_QuickAccessTile> createState() => _QuickAccessTileState();
}

class _QuickAccessTileState extends State<_QuickAccessTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final glass = DesktopTokens.isGlass();
    final bg = _hovered
        ? DesktopTokens.elevatedSurface(context, glass: glass)
        : DesktopTokens.cardSurface(context, glass: glass);

    return RepaintBoundary(
      child: DesktopTapScale(
        pressedScale: 0.985,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
              setState(() => _hovered = true);
            }
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: Material(
            color: bg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(
                color: _hovered
                    ? cs.primary.withValues(alpha: 0.28)
                    : (glass
                        ? Colors.white.withValues(alpha: 0.08)
                        : cs.outlineVariant.withValues(alpha: 0.22)),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              height: 58,
              child: Stack(
                children: [
                  InkWell(
                    onTap: widget.entry.onOpen,
                    child: Row(
                      children: [
                        SizedBox.square(
                          dimension: 58,
                          child: widget.entry.leading,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(right: _hovered ? 48 : 12),
                            child: Text(
                              widget.entry.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                height: 1.18,
                                fontWeight: FontWeight.w700,
                                color: cs.onSurface,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_hovered)
                    Positioned(
                      right: 10,
                      top: 11,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: widget.entry.onPlay,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: cs.primary,
                              shape: BoxShape.circle,
                            ),
                            child: SizedBox.square(
                              dimension: 36,
                              child: Center(
                                child: Icon(
                                  Icons.play_arrow_rounded,
                                  size: 21,
                                  color: cs.onPrimary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 2. Editorial Mix Card («Собрано для тебя» — clean 180px rounded-square card)
// ═══════════════════════════════════════════════════════════════════════════

class _EditorialMixCard extends StatefulWidget {
  const _EditorialMixCard({
    required this.collection,
    required this.onOpen,
    required this.onPlay,
  });

  final WaveCollection collection;
  final VoidCallback onOpen;
  final VoidCallback onPlay;

  @override
  State<_EditorialMixCard> createState() => _EditorialMixCardState();
}

class _EditorialMixCardState extends State<_EditorialMixCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final col = widget.collection;
    final coverRadius = BorderRadius.circular(20);

    return DesktopTapScale(
      pressedScale: 0.97,
      hoverLiftY: -2.0,
      child: RepaintBoundary(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
              setState(() => _hovered = true);
            }
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: SizedBox(
            width: 180,
            child: Stack(
              children: [
                InkWell(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(20),
                    bottom: Radius.circular(14),
                  ),
                  onTap: widget.onOpen,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox.square(
                        dimension: 180,
                        child: Container(
                          foregroundDecoration: BoxDecoration(
                            borderRadius: coverRadius,
                            border: Border.all(
                              color: _hovered
                                  ? cs.primary.withValues(alpha: 0.45)
                                  : Colors.white.withValues(alpha: 0.08),
                              width: 1.0,
                            ),
                          ),
                          child: WaveCollectionArtwork(
                            collection: col,
                            size: 180,
                            borderRadius: 20,
                            showCornerEmblem: false,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              col.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.8,
                                fontWeight: FontWeight.w700,
                                color: cs.onSurface,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              col.subtitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.8,
                                height: 1.22,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                // Bottom-right hover-only play circle (180 - 8 - 44 = top 128).
                if (_hovered)
                  Positioned(
                    right: 8,
                    top: 128,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onPlay,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: cs.primary,
                            shape: BoxShape.circle,
                          ),
                          child: SizedBox.square(
                            dimension: 44,
                            child: Center(
                              child: Icon(
                                Icons.play_arrow_rounded,
                                size: 24,
                                color: cs.onPrimary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 3. Recommended Artist Card («Артисты для тебя» — 124px circular avatar)
// ═══════════════════════════════════════════════════════════════════════════

class _RecommendedArtistCard extends StatefulWidget {
  const _RecommendedArtistCard({
    required this.pick,
    required this.onOpen,
    required this.onPlayWave,
  });

  final WaveArtistPick pick;
  final VoidCallback onOpen;
  final VoidCallback onPlayWave;

  @override
  State<_RecommendedArtistCard> createState() => _RecommendedArtistCardState();
}

class _RecommendedArtistCardState extends State<_RecommendedArtistCard> {
  bool _hovered = false;
  String? _avatarUrl;

  @override
  void initState() {
    super.initState();
    _avatarUrl = widget.pick.avatarUrl;
    if (_avatarUrl == null) {
      unawaited(_resolveAvatar());
    }
  }

  @override
  void didUpdateWidget(covariant _RecommendedArtistCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pick.name != widget.pick.name ||
        oldWidget.pick.avatarUrl != widget.pick.avatarUrl) {
      _avatarUrl = widget.pick.avatarUrl;
      if (_avatarUrl == null) {
        unawaited(_resolveAvatar());
      }
    }
  }

  Future<void> _resolveAvatar() async {
    final name = widget.pick.name;
    final url = await safeLookupArtistAvatar(name);
    if (mounted && widget.pick.name == name && url != null && url.isNotEmpty) {
      setState(() => _avatarUrl = url);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pick = widget.pick;
    final canAv = _canLoadArtUrl(_avatarUrl);
    final fallbackEnd = Color.alphaBlend(
      cs.primary.withValues(alpha: 0.22),
      cs.surfaceContainerHigh,
    );

    return DesktopTapScale(
      pressedScale: 0.97,
      hoverLiftY: -2.0,
      child: RepaintBoundary(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
              setState(() => _hovered = true);
            }
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: SizedBox(
            width: 132,
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: widget.onOpen,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 124,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Container(
                            width: 124,
                            height: 124,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: canAv
                                  ? null
                                  : LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: [
                                        cs.surfaceContainerHighest,
                                        fallbackEnd,
                                      ],
                                    ),
                              color: canAv ? DesktopTokens.s3 : null,
                            ),
                            foregroundDecoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: _hovered
                                    ? cs.primary.withValues(alpha: 0.65)
                                    : Colors.white.withValues(alpha: 0.10),
                                width: _hovered ? 2.0 : 1.0,
                              ),
                            ),
                            child: canAv
                                ? ClipOval(
                                    child: SizedBox.expand(
                                      child: artImage(_avatarUrl!, size: 124),
                                    ),
                                  )
                                : Center(
                                    child: Text(
                                      pick.name.isNotEmpty
                                          ? pick.name.characters.first
                                              .toUpperCase()
                                          : '?',
                                      style: TextStyle(
                                        fontSize: 38,
                                        fontWeight: FontWeight.w800,
                                        color: cs.onSurface,
                                      ),
                                    ),
                                  ),
                          ),
                          if (_hovered)
                            Positioned(
                              right: 2,
                              bottom: 2,
                              child: Tooltip(
                                message: tr('Волна артиста'),
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: widget.onPlayWave,
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: cs.primary,
                                        shape: BoxShape.circle,
                                      ),
                                      child: SizedBox.square(
                                        dimension: 40,
                                        child: Center(
                                          child: Icon(
                                            Icons.play_arrow_rounded,
                                            size: 22,
                                            color: cs.onPrimary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 9),
                    Text(
                      pick.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      pick.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 7. Desktop Shared Wave Card («Общая волна» with friends)
// ═══════════════════════════════════════════════════════════════════════════

class _DesktopBlendFriendCard extends StatefulWidget {
  const _DesktopBlendFriendCard({
    required this.user,
    required this.onTap,
  });

  final ProfileUser user;
  final VoidCallback onTap;

  @override
  State<_DesktopBlendFriendCard> createState() =>
      _DesktopBlendFriendCardState();
}

class _DesktopBlendFriendCardState extends State<_DesktopBlendFriendCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final glass = DesktopTokens.isGlass();
    final u = widget.user;
    final canAv = _canLoadArtUrl(u.avatarUrl);

    return DesktopTapScale(
      pressedScale: 0.97,
      hoverLiftY: -1.5,
      child: RepaintBoundary(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
              setState(() => _hovered = true);
            }
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: SizedBox(
            width: 124,
            child: Material(
              color: _hovered
                  ? DesktopTokens.elevatedSurface(context, glass: glass)
                  : DesktopTokens.cardSurface(context, glass: glass),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(
                  color: _hovered
                      ? cs.primary.withValues(alpha: 0.42)
                      : (glass
                          ? Colors.white.withValues(alpha: 0.08)
                          : cs.outlineVariant.withValues(alpha: 0.22)),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: widget.onTap,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox.square(
                        dimension: 74,
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Container(
                              width: 74,
                              height: 74,
                              padding: const EdgeInsets.all(2.5),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [cs.primary, cs.tertiary],
                                ),
                              ),
                              child: Container(
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: cs.primaryContainer,
                                ),
                                child: canAv
                                    ? ClipOval(
                                        child: SizedBox.expand(
                                          child: artImage(u.avatarUrl!, size: 74),
                                        ),
                                      )
                                    : Center(
                                        child: Text(
                                          u.name.isNotEmpty
                                              ? u.name.characters.first
                                                  .toUpperCase()
                                              : '?',
                                          style: TextStyle(
                                            fontSize: 24,
                                            fontWeight: FontWeight.w800,
                                            color: cs.onPrimaryContainer,
                                          ),
                                        ),
                                      ),
                              ),
                            ),
                            Positioned(
                              right: -2,
                              bottom: -2,
                              child: Container(
                                width: 26,
                                height: 26,
                                decoration: BoxDecoration(
                                  color: cs.primary,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: DesktopTokens.solidSurface(context),
                                    width: 2,
                                  ),
                                ),
                                child: Icon(
                                  _hovered
                                      ? Icons.play_arrow_rounded
                                      : Icons.waves_rounded,
                                  size: 15,
                                  color: cs.onPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        u.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurface,
                        ),
                      ),
                      if (u.username != null && u.username!.isNotEmpty)
                        Text(
                          '@${u.username}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 11,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
